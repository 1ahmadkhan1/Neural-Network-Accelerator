// --------------------------------------------------- //
//                    Memory monitor                   //
// --------------------------------------------------- //

// Watches one of the accelerator's master ports and publishes every accepted
// command (read requests and output writes) so the scoreboard can check the
// address sequence and the written activations against the golden model
class acc_mem_monitor #(int DW = 32) extends uvm_monitor;
    `uvm_component_param_utils(acc_mem_monitor #(DW))

    localparam int BYTES = DW / 8;

    virtual avalon_mm_master_if #(DW) vif;

    uvm_analysis_port #(acc_mem_item) ap;

    function new(string name, uvm_component parent);
        super.new(name, parent);
        ap = new("ap", this);
    endfunction

    function void build_phase(uvm_phase phase);
        super.build_phase(phase);
        if (!uvm_config_db#(virtual avalon_mm_master_if #(DW))::get(this, "", "vif", vif))
            `uvm_fatal("MEM_MON", "vif not found in config db")
    endfunction

    task run_phase(uvm_phase phase);
        acc_mem_item t;

        forever begin
            @(posedge vif.clk);
            if (vif.reset) continue;

            // A command is accepted when it is asserted and not being stalled
            if (vif.read && !vif.waitrequest) begin
                t = acc_mem_item::type_id::create("t");
                t.kind    = acc_mem_item::MEM_READ;
                t.address = vif.address;
                t.bytes   = BYTES;
                ap.write(t);
            end
            else if (vif.write && !vif.waitrequest) begin
                t = acc_mem_item::type_id::create("t");
                t.kind       = acc_mem_item::MEM_WRITE;
                t.address    = vif.address;
                t.data       = 256'(vif.writedata);
                t.byteenable = 32'(vif.byteenable);
                t.bytes      = BYTES;
                ap.write(t);
            end
        end
    endtask
endclass
