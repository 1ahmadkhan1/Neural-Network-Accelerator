// --------------------------------------------------- //
//                      Scoreboard                     //
// --------------------------------------------------- //

// Rebuilds the register settings from the CSR traffic alone, so it never
// relies on the DUT's own view of them. When start goes high it runs a
// golden model of the Q8.8 datapath to queue every read address and output
// write the job must produce, then compares each accepted bus command in
// order.
//
// The sequential designs have one port and a fully serial access pattern,
// so all their reads form one ordered stream. The concurrent design's data
// and weight ports are each in order but run independently of each other,
// so they are checked as two separate streams.

`uvm_analysis_imp_decl(_csr)
`uvm_analysis_imp_decl(_mem)
`uvm_analysis_imp_decl(_data)
`uvm_analysis_imp_decl(_weight)

class acc_scoreboard extends uvm_scoreboard;
    `uvm_component_utils(acc_scoreboard)

    uvm_analysis_imp_csr    #(acc_csr_item, acc_scoreboard) csr_export;
    uvm_analysis_imp_mem    #(acc_mem_item, acc_scoreboard) mem_export;    // sequential: the single 32-bit port
    uvm_analysis_imp_data   #(acc_mem_item, acc_scoreboard) data_export;   // concurrent: 16-bit data port
    uvm_analysis_imp_weight #(acc_mem_item, acc_scoreboard) weight_export; // concurrent: 256-bit weight port

    acc_mem_model mem; // shared memory model (backdoor access for the golden model)

    // Register mirror, rebuilt from observed CSR writes (same decode as the RTL)
    logic [31:0] input_base;
    logic [31:0] weights_base;
    logic [31:0] bias_base;
    logic [31:0] input_size;
    logic [31:0] output_size;
    bit          relu_enable;
    logic [31:0] output_base;
    bit          start;

    // Snapshot of the mirror taken at the start write: the expectations are
    // built from these, so CSR writes during a job cannot change them
    logic [31:0] job_output_base;

    // Expected activity for the job in flight, in exact port order
    logic [31:0] exp_reads[$];        // sequential: every read address (bias, then input/weight pairs)
    logic [31:0] exp_data_reads[$];   // concurrent: per group, the biases then the inputs
    logic [31:0] exp_weight_reads[$]; // concurrent: per group, one word per input

    typedef struct {
        logic [31:0]        address;
        logic [255:0]       data;       // right aligned, as wide as the port
        logic [31:0]        byteenable;
        logic signed [15:0] value;      // the Q8.8 activation, for log messages
    } exp_write_t;
    exp_write_t exp_writes[$];

    bit          job_active;
    int unsigned neuron_idx;      // index of the next output write we expect
    int unsigned jobs_checked;
    int unsigned outputs_checked;
    int unsigned relu_clamps;     // corner-case bookkeeping for the final report
    int unsigned saturations;

    // Manual functional coverage of the job configurations exercised
    // (the Starter license has no covergroup support)
    int unsigned isize_seen [int unsigned]; // job count per input_size value
    int unsigned osize_seen [int unsigned]; // job count per output_size value
    int unsigned relu_jobs;
    int unsigned no_relu_jobs;
    int unsigned multi_group_jobs; // concurrent: jobs with more than LANES neurons

    function new(string name, uvm_component parent);
        super.new(name, parent);
        csr_export    = new("csr_export", this);
        mem_export    = new("mem_export", this);
        data_export   = new("data_export", this);
        weight_export = new("weight_export", this);
    endfunction

    function void build_phase(uvm_phase phase);
        super.build_phase(phase);
        if (!uvm_config_db#(acc_mem_model)::get(this, "", "mem_model", mem))
            `uvm_fatal("SCB", "mem_model not found in config db")
    endfunction

    // ------ CSR side: mirror the registers and watch the done flag ------ //

    function void write_csr(acc_csr_item t);
        if (t.kind == acc_csr_item::CSR_WRITE) begin
            case (t.address)
                REG_START: begin
                    if (t.data[0] && !start)      start_job();
                    else if (!t.data[0] && start) end_job();
                    start = t.data[0];
                end
                REG_INPUT_BASE:   input_base   = t.data;
                REG_WEIGHTS_BASE: weights_base = t.data;
                REG_BIAS_BASE:    bias_base    = t.data;
                REG_INPUT_SIZE:   input_size   = t.data;
                REG_OUTPUT_SIZE:  output_size  = t.data;
                REG_RELU_ENABLE:  relu_enable  = t.data[0];
                REG_OUTPUT_BASE:  output_base  = legacy_rtl() ? bias_base : t.data; // legacy RTL ignores the write
                default: ; // the DUT ignores undefined addresses
            endcase
        end
        else begin
            check_readback(t);
        end
    endfunction

    // Every CSR read is compared against the register mirror. On the legacy
    // RTL only the done bit exists (every address returns {31'b0, done}).
    function void check_readback(acc_csr_item t);
        logic [31:0] expected;
        bit          check = 1;

        case (t.address)
            REG_START: begin
                // If the DUT claims to be done, every expected output write
                // must already have been observed
                if (t.data[0] && job_active && exp_writes.size() > 0)
                    `uvm_error("SCB", $sformatf("done reads back 1 but %0d output write(s) are still outstanding",
                                                exp_writes.size()))
                // Bit 1 is busy (not in the original RTL), and while a job is
                // active exactly one of busy / done is set
                if (!legacy_rtl() && job_active && (t.data[1] == t.data[0]))
                    `uvm_error("SCB", $sformatf("status reads back busy=%0b done=%0b during a job", t.data[1], t.data[0]))
                check = 0;
            end
            REG_INPUT_BASE:   expected = input_base;
            REG_WEIGHTS_BASE: expected = weights_base;
            REG_BIAS_BASE:    expected = bias_base;
            REG_INPUT_SIZE:   expected = input_size;
            REG_OUTPUT_SIZE:  expected = output_size;
            REG_RELU_ENABLE:  expected = {31'b0, relu_enable};
            REG_OUTPUT_BASE:  expected = output_base;
            REG_LANES:        expected = LANES;
            default:          check = 0; // counters and undefined addresses are not mirrored
        endcase

        if (check && !legacy_rtl() && t.data !== expected)
            `uvm_error("SCB", $sformatf("register %0d reads back 0x%08h, expected 0x%08h", t.address, t.data, expected))
    endfunction

    // ------ Golden model ------ //

    // Round a Q16.16 accumulation back to Q8.8 exactly like the RTL, then
    // saturate. Kept at 64 bits on purpose: the original RTL truncates the
    // rounded value to 32 bits first, which wraps once |acc_v| >= 2^39 (512+
    // max-magnitude products), and a golden model with the same truncation
    // would agree with the bug instead of catching it.
    function logic signed [15:0] activation_of(longint acc_v);
        longint out_t;
        if (acc_v >= 0)
            out_t = (acc_v + 64'sd128) >>> 8;
        else if (relu_enable) begin
            out_t = 0; // ReLU clamps negative values to 0
            relu_clamps++;
        end
        else
            out_t = -(((-acc_v) + 64'sd128) >>> 8);

        if (out_t > 32767) begin
            saturations++;
            return 16'sd32767;
        end
        if (out_t < -32768) begin
            saturations++;
            return -16'sd32768;
        end
        return out_t[15:0];
    endfunction

    // Queue the expected write of one activation
    function void expect_write(int unsigned n, logic signed [15:0] activation);
        exp_write_t ew;
        ew.address = job_output_base + (n << 1);
        ew.value   = activation;
        if (sequential_rtl()) begin
            // 32-bit port: the halfword selected by address bit 1, via byteenables
            if (ew.address[1] == 1'b0) begin
                ew.data       = 256'({16'b0, activation});
                ew.byteenable = 32'(4'b0011);
            end
            else begin
                ew.data       = 256'({activation, 16'b0});
                ew.byteenable = 32'(4'b1100);
            end
        end
        else begin
            // 16-bit port: the halfword itself, both bytes enabled (zero
            // extended like the monitor does with the raw bus value)
            ew.data       = '0;
            ew.data[15:0] = activation;
            ew.byteenable = 32'(2'b11);
        end
        exp_writes.push_back(ew);
    endfunction

    // Sequential RTL: one neuron at a time, bias read, then for every input the
    // input read and the weight read, then the write
    function void expect_sequential_job();
        for (int unsigned i = 0; i < output_size; i++) begin
            longint acc_v;
            exp_reads.push_back(bias_base + (i << 1));
            acc_v = longint'(mem.read16(bias_base + (i << 1))) <<< 8; // sign-extend and shift to Q16.16

            for (int unsigned j = 0; j < input_size; j++) begin
                logic [31:0] xa = input_base + (j << 1);
                logic [31:0] wa = weight_addr(weights_base, i, j, input_size);
                exp_reads.push_back(xa);
                exp_reads.push_back(wa);
                acc_v += longint'(mem.read16(xa)) * longint'(mem.read16(wa)); // Q16.16 multiply-accumulate
            end
            expect_write(i, activation_of(acc_v));
        end
    endfunction

    // Concurrent RTL: groups of LANES neurons. Per group the data port reads
    // the group's biases then the whole input vector, the weight port reads
    // one lane-packed word per input, and the group's activations are
    // written lane by lane.
    function void expect_concurrent_job();
        for (int unsigned g = 0; g * LANES < output_size; g++) begin
            int unsigned lanes = (output_size - g * LANES < LANES) ? output_size - g * LANES : LANES;
            longint      acc_v[LANES];

            for (int unsigned l = 0; l < lanes; l++) begin
                logic [31:0] ba = bias_base + ((g * LANES + l) << 1);
                exp_data_reads.push_back(ba);
                acc_v[l] = longint'(mem.read16(ba)) <<< 8;
            end

            for (int unsigned j = 0; j < input_size; j++) begin
                logic [31:0] xa = input_base + (j << 1);
                logic signed [15:0] x = mem.read16(xa);
                exp_data_reads.push_back(xa);
                exp_weight_reads.push_back(weights_base + (g * input_size + j) * W_BYTES);
                for (int unsigned l = 0; l < lanes; l++)
                    acc_v[l] += longint'(x) * longint'(mem.read16(weight_addr(weights_base, g * LANES + l, j, input_size)));
            end

            for (int unsigned l = 0; l < lanes; l++)
                expect_write(g * LANES + l, activation_of(acc_v[l]));
        end
        if (output_size > LANES) multi_group_jobs++;
    endfunction

    function void start_job();
        if (job_active)
            `uvm_error("SCB", "start written while a job is already active")

        job_active      = 1;
        neuron_idx      = 0;
        job_output_base = output_base;
        exp_reads.delete();
        exp_data_reads.delete();
        exp_weight_reads.delete();
        exp_writes.delete();

        if (sequential_rtl()) expect_sequential_job();
        else                  expect_concurrent_job();

        // exists() check avoids Questa's missing-entry warning on first hit
        if (isize_seen.exists(input_size))  isize_seen[input_size]++;
        else                                isize_seen[input_size] = 1;
        if (osize_seen.exists(output_size)) osize_seen[output_size]++;
        else                                osize_seen[output_size] = 1;
        if (relu_enable) relu_jobs++;
        else             no_relu_jobs++;
        `uvm_info("SCB", $sformatf("job started: %0d neurons x %0d inputs, relu=%0b",
                                   output_size, input_size, relu_enable), UVM_MEDIUM)
    endfunction

    // The CPU clearing start ends the job, so anything still queued was never
    // seen on the bus
    function void end_job();
        if (!job_active) return;

        if (exp_writes.size() > 0)
            `uvm_error("SCB", $sformatf("job ended with %0d expected output write(s) never observed",
                                        exp_writes.size()))
        else if (exp_reads.size() + exp_data_reads.size() + exp_weight_reads.size() > 0)
            `uvm_error("SCB", $sformatf("job ended with %0d expected read(s) never issued",
                                        exp_reads.size() + exp_data_reads.size() + exp_weight_reads.size()))
        else begin
            jobs_checked++;
            `uvm_info("SCB", $sformatf("job complete: all %0d output(s) matched", neuron_idx), UVM_MEDIUM)
        end
        job_active = 0;
    endfunction

    // ------ Memory side: compare every accepted command in order ------ //

    // One read stream: the observed address must be the next expected one
    function void check_read(ref logic [31:0] expected[$], input acc_mem_item t, input string port);
        if (!job_active) begin
            `uvm_error("SCB", $sformatf("%s read from 0x%08h while no job is active", port, t.address))
            return;
        end
        if (expected.size() == 0)
            `uvm_error("SCB", $sformatf("unexpected %s read from 0x%08h - all expected reads already consumed", port, t.address))
        else begin
            logic [31:0] e = expected.pop_front();
            if (t.address !== e)
                `uvm_error("SCB", $sformatf("%s read address mismatch: expected 0x%08h, got 0x%08h", port, e, t.address))
        end
    endfunction

    function void check_write(acc_mem_item t);
        exp_write_t ew;
        if (!job_active || exp_writes.size() == 0) begin
            `uvm_error("SCB", $sformatf("unexpected memory write: %s", t.convert2string()))
            return;
        end
        ew = exp_writes.pop_front();
        if (t.address !== ew.address || t.data !== ew.data || t.byteenable !== ew.byteenable)
            `uvm_error("SCB", $sformatf("neuron %0d output mismatch: expected addr=0x%08h data=0x%0h be=%0b, got %s",
                                        neuron_idx, ew.address, ew.data, ew.byteenable, t.convert2string()))
        else
            `uvm_info("SCB", $sformatf("PASS neuron %0d: got 0x%04h (%0.4f)",
                                       neuron_idx, ew.value, q88_to_real(ew.value)), UVM_MEDIUM)
        neuron_idx++;
        outputs_checked++;
    endfunction

    // Sequential designs: the single port
    function void write_mem(acc_mem_item t);
        if (t.kind == acc_mem_item::MEM_READ) check_read(exp_reads, t, "memory");
        else                                  check_write(t);
    endfunction

    // Concurrent data port: bias / input reads and activation writes
    function void write_data(acc_mem_item t);
        if (t.kind == acc_mem_item::MEM_READ) check_read(exp_data_reads, t, "data port");
        else                                  check_write(t);
    endfunction

    // Concurrent weight port: read only
    function void write_weight(acc_mem_item t);
        if (t.kind == acc_mem_item::MEM_READ) check_read(exp_weight_reads, t, "weight port");
        else `uvm_error("SCB", $sformatf("write on the read-only weight port: %s", t.convert2string()))
    endfunction

    // Called by the reset test: a job aborted by reset has no outputs to check
    function void flush();
        exp_reads.delete();
        exp_data_reads.delete();
        exp_weight_reads.delete();
        exp_writes.delete();
        job_active = 0;
        start      = 0;
    endfunction

    function void report_phase(uvm_phase phase);
        string sizes;
        `uvm_info("SCB", $sformatf("summary: %0d job(s) fully checked, %0d output(s) compared, %0d ReLU clamp(s), %0d saturation(s)",
                                   jobs_checked, outputs_checked, relu_clamps, saturations), UVM_LOW)
        foreach (isize_seen[s]) sizes = {sizes, $sformatf(" %0d", s)};
        `uvm_info("SCB", $sformatf("coverage: input sizes seen:%s", sizes), UVM_LOW)
        sizes = "";
        foreach (osize_seen[s]) sizes = {sizes, $sformatf(" %0d", s)};
        `uvm_info("SCB", $sformatf("coverage: output sizes seen:%s | relu on/off jobs: %0d/%0d%s",
                                   sizes, relu_jobs, no_relu_jobs,
                                   sequential_rtl() ? "" : $sformatf(" | multi-group jobs: %0d", multi_group_jobs)), UVM_LOW)
    endfunction
endclass
