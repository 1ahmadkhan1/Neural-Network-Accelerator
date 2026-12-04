// --------------------------------------------------- //
//    Memory responder (models the on chip memory)     //
// --------------------------------------------------- //

// Reactive Avalon-MM slave on one of the accelerator's master ports. Serves
// reads from the shared memory model and commits the accelerator's output
// writes back into it. With the default knobs (latency 1, no waitrequest) it
// behaves exactly like the memory model in accelerator_tb.sv; the tests can
// dial in pipelined read latency and random waitrequest back-pressure to
// stress the handshake logic.
//
// DW is the port's data width in bits. max_outstanding is how many accepted
// reads may be waiting for data at once: 1 for the sequential designs
// (they never pipeline), the DUT's FIFO depth for the concurrent one.
class acc_mem_responder #(int DW = 32) extends uvm_component;
    `uvm_component_param_utils(acc_mem_responder #(DW))

    localparam int BYTES = DW / 8;

    virtual avalon_mm_master_if #(DW) vif;
    acc_mem_model mem;

    // Stimulus knobs (tests override these through uvm_config_db)
    int unsigned waitrequest_pct = 0; // chance per cycle that waitrequest is asserted
    int unsigned min_latency     = 1; // read latency range in clock cycles
    int unsigned max_latency     = 1;
    int unsigned max_outstanding = 1; // reads in flight the DUT is allowed

    // A read that has been accepted but whose data has not been returned yet.
    // ready is the responder cycle on which its data may be driven. Reads are
    // pipelined - every one counts its own latency from its own acceptance -
    // and returned strictly in order, so a fast read behind a slow one waits.
    typedef struct {
        logic [31:0]     address;
        longint unsigned ready;
    } pending_t;
    pending_t pending[$];

    longint unsigned now;              // responder cycle counter
    int unsigned     peak_outstanding; // for the report

    function new(string name, uvm_component parent);
        super.new(name, parent);
    endfunction

    function void build_phase(uvm_phase phase);
        super.build_phase(phase);
        if (!uvm_config_db#(virtual avalon_mm_master_if #(DW))::get(this, "", "vif", vif))
            `uvm_fatal("MEM_RSP", "vif not found in config db")
        if (!uvm_config_db#(acc_mem_model)::get(this, "", "mem_model", mem))
            `uvm_fatal("MEM_RSP", "mem_model not found in config db")
        void'(uvm_config_db#(int unsigned)::get(this, "", "waitrequest_pct", waitrequest_pct));
        void'(uvm_config_db#(int unsigned)::get(this, "", "min_latency", min_latency));
        void'(uvm_config_db#(int unsigned)::get(this, "", "max_latency", max_latency));
        void'(uvm_config_db#(int unsigned)::get(this, "", "max_outstanding", max_outstanding));
    endfunction

    task run_phase(uvm_phase phase);
        logic [255:0] d;

        vif.readdata      <= '0;
        vif.readdatavalid <= 1'b0;
        vif.waitrequest   <= 1'b0;

        forever begin
            @(posedge vif.clk);
            now++;

            if (vif.reset) begin
                pending.delete();
                vif.readdatavalid <= 1'b0;
                vif.waitrequest   <= 1'b0;
                continue;
            end

            vif.readdatavalid <= 1'b0; // readdatavalid is a single-cycle pulse

            // Accept a command using the same read/waitrequest values the DUT
            // sampled on this edge. More reads in flight than the DUT can
            // absorb means it is issuing requests it has no room for (or,
            // for the sequential designs, re-issuing one it should not have).
            if (vif.read && !vif.waitrequest) begin
                if (pending.size() >= max_outstanding)
                    `uvm_error("MEM_RSP", $sformatf("read from 0x%08h accepted with %0d read(s) already pending - the DUT exceeded its %0d outstanding-read limit",
                                                    vif.address, pending.size(), max_outstanding))
                // A read accepted on this edge with latency L is answered on
                // edge now + L - 1, so latency 1 matches the single-cycle
                // memory in accelerator_tb.sv (readdatavalid one cycle later)
                pending.push_back('{address: vif.address,
                                    ready:   now + $urandom_range(max_latency, min_latency) - 1});
                if (pending.size() > peak_outstanding) peak_outstanding = pending.size();
            end
            else if (vif.write && !vif.waitrequest) begin
                mem.write_bytes(vif.address, 256'(vif.writedata), 32'(vif.byteenable), BYTES);
            end

            // Return the oldest read once its latency has elapsed (strictly in
            // order, as Avalon-MM requires for one master; one response per cycle)
            if (pending.size() > 0 && pending[0].ready <= now) begin
                d                 = mem.read_bytes(pending[0].address, BYTES);
                vif.readdata      <= d[DW-1:0];
                vif.readdatavalid <= 1'b1;
                void'(pending.pop_front());
            end

            // Randomized back-pressure for the next cycle
            vif.waitrequest <= ($urandom_range(99) < waitrequest_pct);
        end
    endtask

    function void report_phase(uvm_phase phase);
        `uvm_info("MEM_RSP", $sformatf("%0d-bit port: peak reads in flight %0d (limit %0d), latency %0d-%0d, waitrequest %0d%%",
                                       DW, peak_outstanding, max_outstanding, min_latency, max_latency, waitrequest_pct), UVM_LOW)
    endfunction
endclass
