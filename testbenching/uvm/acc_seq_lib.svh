// --------------------------------------------------- //
//                   Sequence library                  //
// --------------------------------------------------- //

// Base sequence: CSR access helpers shared by every stimulus sequence.
// Mirrors the cpu_write / cpu_read / wait_done flow of accelerator_tb.sv.
class acc_base_seq extends uvm_sequence #(acc_csr_item);
    `uvm_object_utils(acc_base_seq)

    acc_mem_model mem; // shared memory model, for backdoor-loading job data
    virtual acc_fsm_probe_if fsm_vif; // for the cycle counter and the done edge

    // Performance measurement of the most recent run_job: exact number of
    // clock cycles from the posedge that sampled start=1 to the posedge on
    // which done rose. This is what a hardware timer around the start/done
    // handshake would see, minus the CPU's own overhead.
    longint unsigned last_cycles;

    // The DUT's own counters for the same job (refined and concurrent RTL):
    // busy_cycles must equal last_cycles exactly; read_wait_cycles is reported
    longint unsigned last_busy_cycles;
    longint unsigned last_read_wait_cycles;

    // Safety cap for the done poll loop, scaled per job in run_job so a
    // broken DUT fails the test instead of hanging the simulation
    int unsigned poll_limit = 20000;

    function new(string name = "acc_base_seq");
        super.new(name);
    endfunction

    task pre_start();
        if (!uvm_config_db#(acc_mem_model)::get(m_sequencer, "", "mem_model", mem))
            `uvm_fatal("SEQ", "mem_model not found in config db")
        if (!uvm_config_db#(virtual acc_fsm_probe_if)::get(m_sequencer, "", "fsm_vif", fsm_vif))
            `uvm_fatal("SEQ", "fsm_vif not found in config db")
    endtask

    task csr_write(input logic [4:0] address, input logic [31:0] data);
        acc_csr_item t;
        t = acc_csr_item::type_id::create("t");
        start_item(t);
        t.kind    = acc_csr_item::CSR_WRITE;
        t.address = address;
        t.data    = data;
        finish_item(t);
    endtask

    task csr_read(input logic [4:0] address, output logic [31:0] data);
        acc_csr_item t;
        t = acc_csr_item::type_id::create("t");
        start_item(t);
        t.kind    = acc_csr_item::CSR_READ;
        t.address = address;
        finish_item(t);
        data = t.data; // the driver fills the read data into the same object
    endtask

    // Backdoor-load one job's inputs, weights and biases into the memory model,
    // weights in whichever layout the RTL under test reads
    function void load_job(acc_layer_job job);
        foreach (job.inputs[j])  mem.write16(job.input_base + (j << 1), job.inputs[j]);
        for (int unsigned n = 0; n < job.output_size; n++)
            for (int unsigned j = 0; j < job.input_size; j++)
                mem.write16(weight_addr(job.weights_base, n, j, job.input_size), job.weights[n * job.input_size + j]);
        foreach (job.biases[i])  mem.write16(job.bias_base + (i << 1), job.biases[i]);
    endfunction

    // Same register order as the CPU code in accelerator_tb.sv
    task program_job(acc_layer_job job);
        csr_write(REG_INPUT_BASE,   job.input_base);
        csr_write(REG_WEIGHTS_BASE, job.weights_base);
        csr_write(REG_BIAS_BASE,    job.bias_base);
        csr_write(REG_INPUT_SIZE,   job.input_size);
        csr_write(REG_OUTPUT_SIZE,  job.output_size);
        csr_write(REG_RELU_ENABLE,  {31'b0, job.relu_enable});
        csr_write(REG_OUTPUT_BASE,  job.output_base);  // Ignored by the legacy RTL (== bias_base there)
        if (!legacy_rtl()) readback_sweep();
    endtask

    // Read every configuration register back. The scoreboard compares each
    // value against its register mirror, so a wrong readback is flagged there.
    task readback_sweep();
        logic [31:0] d;
        for (logic [4:0] a = REG_INPUT_BASE; a <= REG_OUTPUT_BASE; a++)
            csr_read(a, d);
    endtask

    // Read the DUT's performance counters for the job that just finished and
    // check busy_cycles against the bench's own measurement
    task read_counters();
        logic [31:0] d;
        csr_read(REG_BUSY_CYCLES, d);
        last_busy_cycles = d;
        csr_read(REG_READ_WAIT_CYCLES, d);
        last_read_wait_cycles = d;
        if (last_busy_cycles != last_cycles)
            `uvm_error("SEQ", $sformatf("busy_cycles reads %0d but the bench measured %0d cycles from start to done",
                                        last_busy_cycles, last_cycles))
    endtask

    // Poll the done flag like the CPU would, with a safety cap so a broken
    // DUT fails the test instead of hanging the simulation
    task wait_done();
        logic [31:0] poll_data;
        int unsigned polls = 0;
        do begin
            csr_read(REG_START, poll_data);
            polls++;
            if (polls > poll_limit)
                `uvm_fatal("SEQ", "accelerator never asserted done")
        end while (!poll_data[0]);
    endtask

    // Start the job and wait for done, measuring the exact cycle count in
    // parallel with the CPU-style polling (polls are 2 cycles apart, so the
    // poll loop alone would be +-1 cycle; the done edge is exact)
    task start_and_wait(acc_layer_job job);
        longint unsigned t0, t1;

        // Generous bound: far above any sane cycles/MAC, still finite
        poll_limit = 20000 + 16 * (job.input_size + 1) * (job.output_size + 1);

        csr_write(REG_START, 32'd1);
        t0 = fsm_vif.cycle;          // the driver returns on the negedge after the write posedge
        fork
            begin
                @(posedge fsm_vif.done);
                @(negedge fsm_vif.clk);
                t1 = fsm_vif.cycle;
            end
            wait_done();
        join
        last_cycles = t1 - t0;
        if (!legacy_rtl()) read_counters();
    endtask

    // Run one complete job: load memory, program, start, wait, clear start
    task run_job(acc_layer_job job);
        `uvm_info("SEQ", job.convert2string(), UVM_MEDIUM)
        load_job(job);
        program_job(job);
        start_and_wait(job);
        csr_write(REG_START, 32'd0); // Clear start so the FSM returns to idle
    endtask
endclass


// Random layer jobs back to back. No reset in between, so this also proves
// the FSM re-arms from wait_start_st through idle_st into the next job.
class acc_random_layer_seq extends acc_base_seq;
    `uvm_object_utils(acc_random_layer_seq)

    int unsigned num_jobs = 5;

    function new(string name = "acc_random_layer_seq");
        super.new(name);
    endfunction

    task body();
        acc_layer_job job;
        repeat (num_jobs) begin
            job = acc_layer_job::type_id::create("job");
            job.do_randomize();
            run_job(job);
        end
    endtask
endclass


// The exact scenario from accelerator_tb.sv, so both benches agree on one
// hand-checked answer:
// inputs [2.0, 3.0], neuron 0 = [4.0, 5.0] + 1.0 -> 24.0,
//                    neuron 1 = [1.0, 3.0] + 2.0 -> 13.0
class acc_smoke_seq extends acc_base_seq;
    `uvm_object_utils(acc_smoke_seq)

    function new(string name = "acc_smoke_seq");
        super.new(name);
    endfunction

    task body();
        acc_layer_job job;
        job = acc_layer_job::type_id::create("job");

        job.input_size   = 2;
        job.output_size  = 2;
        job.relu_enable  = 1'b0;
        job.input_base   = 32'h0000_0000;
        job.weights_base = 32'h0000_0100;
        job.bias_base    = 32'h0000_0200;
        job.set_output_base(32'h0000_0300);
        job.inputs  = '{16'sh0200, 16'sh0300}; // inputs:  [2.0, 3.0]
        job.weights = '{16'sh0400, 16'sh0500,  // neuron 0 weights: [4.0, 5.0]
                        16'sh0100, 16'sh0300}; // neuron 1 weights: [1.0, 3.0]
        job.biases  = '{16'sh0100, 16'sh0200}; // biases: [1.0, 2.0]
        run_job(job);
    endtask
endclass


// ReLU-focused jobs: negative biases and mostly negative weights so the
// accumulation regularly lands below zero and the clamp is observable
class acc_relu_seq extends acc_base_seq;
    `uvm_object_utils(acc_relu_seq)

    int unsigned num_jobs = 5;

    function new(string name = "acc_relu_seq");
        super.new(name);
    endfunction

    task body();
        acc_layer_job job;
        repeat (num_jobs) begin
            job = acc_layer_job::type_id::create("job");
            job.force_relu      = 1;
            job.min_input_size  = 1;
            job.min_output_size = 1;
            job.bias_profile    = acc_layer_job::VALS_STRICT_NEG;
            job.weight_profile  = acc_layer_job::VALS_MOSTLY_NEG;
            job.do_randomize();
            run_job(job);
        end
    endtask
endclass


// Saturation-focused jobs: extreme Q8.8 values so the Q16.16 accumulation
// overflows the output range on both rails
class acc_saturate_seq extends acc_base_seq;
    `uvm_object_utils(acc_saturate_seq)

    int unsigned num_jobs = 5;

    function new(string name = "acc_saturate_seq");
        super.new(name);
    endfunction

    task body();
        acc_layer_job job;
        repeat (num_jobs) begin
            job = acc_layer_job::type_id::create("job");
            job.force_relu      = 0;
            job.min_input_size  = 2;
            job.min_output_size = 1;
            job.input_profile   = acc_layer_job::VALS_EXTREME;
            job.weight_profile  = acc_layer_job::VALS_EXTREME;
            job.do_randomize();
            run_job(job);
        end
    endtask
endclass


// FSM edge cases: the smallest layer plus both empty-loop paths
// (input_size == 0 writes back just the rounded bias, output_size == 0
// finishes without touching memory at all)
class acc_edge_seq extends acc_base_seq;
    `uvm_object_utils(acc_edge_seq)

    function new(string name = "acc_edge_seq");
        super.new(name);
    endfunction

    task body();
        acc_layer_job job;

        // 1x1 layer: single bias read, single input/weight pair, single write
        job = acc_layer_job::type_id::create("job");
        job.min_input_size  = 1; job.max_input_size  = 1;
        job.min_output_size = 1; job.max_output_size = 1;
        job.do_randomize();
        run_job(job);

        // input_size == 0: the inner loop is skipped entirely
        job = acc_layer_job::type_id::create("job");
        job.min_input_size  = 0; job.max_input_size  = 0;
        job.min_output_size = 1; job.max_output_size = 3;
        job.do_randomize();
        run_job(job);

        // output_size == 0: outer_loop_st goes straight to done_out_st
        job = acc_layer_job::type_id::create("job");
        job.min_output_size = 0; job.max_output_size = 0;
        job.do_randomize();
        run_job(job);
    endtask
endclass


// Starts a job without waiting for done, so the reset test can pull reset
// in the middle of it
class acc_start_only_seq extends acc_base_seq;
    `uvm_object_utils(acc_start_only_seq)

    acc_layer_job job; // left public so the test can inspect it

    function new(string name = "acc_start_only_seq");
        super.new(name);
    endfunction

    task body();
        job = acc_layer_job::type_id::create("job");
        // Big enough that the FSM is guaranteed to be mid-computation when
        // the test pulls reset
        job.min_input_size  = 4;
        job.min_output_size = 4;
        job.do_randomize();
        load_job(job);
        program_job(job);
        csr_write(REG_START, 32'd1);
    endtask
endclass


// --------------------------------------------------- //
//    Layers wider than one group of lanes (LANES)     //
// --------------------------------------------------- //

// The concurrent RTL computes LANES neurons at a time and loops over groups
// for wider layers. These sizes pin the group boundaries: exactly one full
// group, one full group plus a single neuron, two full groups, two plus one,
// and a ragged last group. Random data, random input sizes.
class acc_group_seq extends acc_base_seq;
    `uvm_object_utils(acc_group_seq)

    function new(string name = "acc_group_seq");
        super.new(name);
    endfunction

    task body();
        acc_layer_job job;
        int unsigned  sizes[5] = '{LANES, LANES + 1, 2 * LANES, 2 * LANES + 1, 2 * LANES + LANES / 2};

        foreach (sizes[k]) begin
            job = acc_layer_job::type_id::create("job");
            job.min_input_size  = 1;  job.max_input_size  = 8;
            job.min_output_size = sizes[k]; job.max_output_size = sizes[k];
            job.do_randomize();
            run_job(job);
        end
    endtask
endclass


// --------------------------------------------------- //
//        Performance yardstick: the real network       //
// --------------------------------------------------- //

// Runs the exact 784 -> 16 -> 16 -> 10 MLP the Nios II software runs, at the
// real Platform Designer addresses from basics.qsys, as three chained layer
// jobs (each layer's outputs are the next layer's inputs). Records the exact
// cycle count of every layer so the number can be compared across RTL
// versions. Data is random: the cycle count is data independent.
class acc_mlp_perf_seq extends acc_base_seq;
    `uvm_object_utils(acc_mlp_perf_seq)

    // Memory map of basics.qsys (byte addresses)
    localparam logic [31:0] INPUT_LAYER_BASE = 32'h0001_1000;
    localparam logic [31:0] W1_BASE          = 32'h0001_8000;
    localparam logic [31:0] B1_BASE          = 32'h0001_0080;
    localparam logic [31:0] W2_BASE          = 32'h0001_0200;
    localparam logic [31:0] B2_BASE          = 32'h0001_0060;
    localparam logic [31:0] W3_BASE          = 32'h0001_0400;
    localparam logic [31:0] B3_BASE          = 32'h0001_0040;
    // Activation buffers for the refined and concurrent RTL (the original
    // writes over the biases instead, and set_output_base collapses these
    // onto them)
    localparam logic [31:0] H1_BASE          = 32'h0001_2000;
    localparam logic [31:0] H2_BASE          = 32'h0001_2040;
    localparam logic [31:0] LOGITS_BASE      = 32'h0001_2080;

    // Network shape
    localparam int unsigned INPUT_SIZE  = 784;
    localparam int unsigned H1_SIZE     = 16;
    localparam int unsigned H2_SIZE     = 16;
    localparam int unsigned OUTPUT_SIZE = 10;

    // Results, one entry per layer, left public for the test's report
    longint unsigned layer_cycles[3];
    longint unsigned layer_read_wait[3]; // from the DUT's counter (0 on the legacy RTL)
    int unsigned     layer_macs[3];
    int unsigned     layer_neurons[3];

    function new(string name = "acc_mlp_perf_seq");
        super.new(name);
    endfunction

    // Build one layer job. When chained, the inputs are whatever the previous
    // layer wrote into memory, so they are read back from the memory model
    // rather than generated (load_job then rewrites the same values).
    function acc_layer_job make_layer(int unsigned n_in, int unsigned n_out, bit relu,
                                      logic [31:0] in_base, logic [31:0] w_base, logic [31:0] b_base,
                                      logic [31:0] o_base, bit chained);
        acc_layer_job job = acc_layer_job::type_id::create("job");
        job.input_size   = n_in;
        job.output_size  = n_out;
        job.relu_enable  = relu;
        job.input_base   = in_base;
        job.weights_base = w_base;
        job.bias_base    = b_base;
        job.set_output_base(o_base);
        job.inputs  = new[n_in];
        job.weights = new[n_in * n_out];
        job.biases  = new[n_out];
        foreach (job.inputs[j])
            job.inputs[j] = chained ? mem.read16(in_base + (j << 1)) : job.rand_val(acc_layer_job::VALS_MIXED);
        foreach (job.weights[k]) job.weights[k] = job.rand_val(acc_layer_job::VALS_MIXED);
        foreach (job.biases[i])  job.biases[i]  = job.rand_val(acc_layer_job::VALS_MIXED);
        return job;
    endfunction

    task body();
        acc_layer_job job;

        // Layer 1: input image -> W1/B1 -> h1
        job = make_layer(INPUT_SIZE, H1_SIZE, 1'b1, INPUT_LAYER_BASE, W1_BASE, B1_BASE, H1_BASE, 1'b0);
        run_job(job);
        layer_cycles[0] = last_cycles; layer_read_wait[0] = last_read_wait_cycles;
        layer_macs[0]   = INPUT_SIZE * H1_SIZE; layer_neurons[0] = H1_SIZE;

        // Layer 2: h1 -> W2/B2 -> h2 (the input base is wherever layer 1 wrote)
        job = make_layer(H1_SIZE, H2_SIZE, 1'b1, job.output_base, W2_BASE, B2_BASE, H2_BASE, 1'b1);
        run_job(job);
        layer_cycles[1] = last_cycles; layer_read_wait[1] = last_read_wait_cycles;
        layer_macs[1]   = H1_SIZE * H2_SIZE; layer_neurons[1] = H2_SIZE;

        // Layer 3: h2 -> W3/B3 -> logits, no ReLU
        job = make_layer(H2_SIZE, OUTPUT_SIZE, 1'b0, job.output_base, W3_BASE, B3_BASE, LOGITS_BASE, 1'b1);
        run_job(job);
        layer_cycles[2] = last_cycles; layer_read_wait[2] = last_read_wait_cycles;
        layer_macs[2]   = H2_SIZE * OUTPUT_SIZE; layer_neurons[2] = OUTPUT_SIZE;
    endtask
endclass


// --------------------------------------------------- //
//     Directed: rounding-stage overflow (RTL bug)      //
// --------------------------------------------------- //

// The original RTL shifts the 64-bit accumulation into a 32-bit output_temp before
// saturating. With >= 512 max-magnitude products the shifted value exceeds
// 2^31, wraps, and the saturation picks the WRONG rail. Three jobs pin the
// boundary: 511 products is the largest count that fits, 784 (the real
// layer-1 size) does not, on both rails.
class acc_overflow_seq extends acc_base_seq;
    `uvm_object_utils(acc_overflow_seq)

    function new(string name = "acc_overflow_seq");
        super.new(name);
    endfunction

    // One neuron whose every input is x and every weight is w, bias 0
    function acc_layer_job make_job(int unsigned n_in, logic signed [15:0] x, logic signed [15:0] w);
        acc_layer_job job = acc_layer_job::type_id::create("job");
        job.input_size   = n_in;
        job.output_size  = 1;
        job.relu_enable  = 1'b0;
        job.input_base   = 32'h0000_0000;
        job.weights_base = 32'h0000_1000;
        job.bias_base    = 32'h0000_2000;
        job.set_output_base(32'h0000_2100);
        job.inputs  = new[n_in];
        job.weights = new[n_in];
        job.biases  = new[1];
        job.biases[0] = 16'sh0000;
        foreach (job.inputs[j])  job.inputs[j]  = x;
        foreach (job.weights[k]) job.weights[k] = w;
        return job;
    endfunction

    task body();
        // 511 x (-128.0 * -128.0): (511 * 2^30 + 128) >> 8 = 0x7FC0_0000, fits in 32 bits
        `uvm_info("SEQ", "overflow boundary: 511 max products (expected to saturate correctly to +32767)", UVM_LOW)
        run_job(make_job(511, -16'sd32768, -16'sd32768));

        // 784 x (-128.0 * -128.0): true value is +3.3e9 -> must saturate to +32767.
        // The RTL wraps it negative and saturates to -32768 instead.
        `uvm_info("SEQ", "overflow positive rail: 784 max products (true result +32767)", UVM_LOW)
        run_job(make_job(784, -16'sd32768, -16'sd32768));

        // 784 x (-128.0 * +127.996): true value is -3.3e9 -> must saturate to -32768.
        // The RTL's negate-shift-negate path wraps the other way and gives +32767.
        `uvm_info("SEQ", "overflow negative rail: 784 max products (true result -32768)", UVM_LOW)
        run_job(make_job(784, -16'sd32768, 16'sd32767));
    endtask
endclass


// --------------------------------------------------- //
//   Directed: re-running a layer must be idempotent    //
// --------------------------------------------------- //

// A layer engine given the same inputs, weights and biases must produce the
// same outputs every time. The original RTL writes each output over its bias, so a
// second run of the same job silently uses the first run's activations as
// biases. The scoreboard cannot see this (it models memory as it is), so the
// check is made here: run, snapshot outputs, run again without reloading,
// compare.
class acc_rerun_seq extends acc_base_seq;
    `uvm_object_utils(acc_rerun_seq)

    function new(string name = "acc_rerun_seq");
        super.new(name);
    endfunction

    task body();
        acc_layer_job       job;
        logic signed [15:0] first_out[];
        int unsigned        mismatches = 0;

        job = acc_layer_job::type_id::create("job");
        job.min_input_size  = 4;
        job.min_output_size = 4;
        job.do_randomize();

        // First run, from freshly loaded memory
        run_job(job);
        first_out = new[job.output_size];
        foreach (first_out[i]) first_out[i] = mem.read16(job.output_base + (i << 1));

        // Second run: same registers, memory untouched - no load_job
        `uvm_info("SEQ", "re-running the same job without reloading memory", UVM_LOW)
        program_job(job);
        start_and_wait(job);
        csr_write(REG_START, 32'd0);

        foreach (first_out[i]) begin
            logic signed [15:0] second = mem.read16(job.output_base + (i << 1));
            if (second !== first_out[i]) begin
                mismatches++;
                `uvm_error("SEQ", $sformatf("neuron %0d: first run wrote 0x%04h (%0.4f), second run wrote 0x%04h (%0.4f) - the layer is not idempotent (output overwrote the bias)",
                                            i, first_out[i], q88_to_real(first_out[i]), second, q88_to_real(second)))
            end
        end
        if (mismatches == 0)
            `uvm_info("SEQ", $sformatf("re-run produced identical outputs for all %0d neurons", job.output_size), UVM_LOW)
    endtask
endclass


// --------------------------------------------------- //
//  Directed: configuration must be latched at start   //
// --------------------------------------------------- //

// Starts a job, then overwrites every configuration register with garbage
// while the job is running. A correct engine finishes the job it was
// started with (the scoreboard built its expectations at the start write,
// so any use of the new values shows up as a mismatch). The readback sweep
// afterwards must return the garbage: the live registers did change, only
// the running job ignored them.
class acc_latch_seq extends acc_base_seq;
    `uvm_object_utils(acc_latch_seq)

    function new(string name = "acc_latch_seq");
        super.new(name);
    endfunction

    task body();
        acc_layer_job job;
        logic [31:0]  d;

        job = acc_layer_job::type_id::create("job");
        job.min_input_size  = 8;
        job.min_output_size = 4;
        job.do_randomize();
        load_job(job);
        program_job(job);

        csr_write(REG_START, 32'd1);
        repeat (10) csr_read(REG_START, d); // let the FSM get well into the first neuron

        `uvm_info("SEQ", "overwriting every configuration register mid-job", UVM_LOW)
        csr_write(REG_INPUT_BASE,   32'hDEAD_0000);
        csr_write(REG_WEIGHTS_BASE, 32'hDEAD_1000);
        csr_write(REG_BIAS_BASE,    32'hDEAD_2000);
        csr_write(REG_INPUT_SIZE,   32'd1);
        csr_write(REG_OUTPUT_SIZE,  32'd1);
        csr_write(REG_RELU_ENABLE,  {31'b0, ~job.relu_enable});
        csr_write(REG_OUTPUT_BASE,  32'hDEAD_3000);
        if (!legacy_rtl()) readback_sweep();

        poll_limit = 20000 + 16 * (job.input_size + 1) * (job.output_size + 1);
        wait_done();
        csr_write(REG_START, 32'd0);
    endtask
endclass
