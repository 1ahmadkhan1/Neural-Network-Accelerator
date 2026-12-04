// --------------------------------------------------- //
//                     CSR monitor                     //
// --------------------------------------------------- //

// Watches the s1 slave port and publishes every register access the CPU
// model performs, so the scoreboard can mirror the accelerator's registers
// and see the done flag exactly as the CPU sees it
class acc_csr_monitor extends uvm_monitor;
    `uvm_component_utils(acc_csr_monitor)

    virtual avalon_mm_slave_if vif;

    uvm_analysis_port #(acc_csr_item) ap;

    function new(string name, uvm_component parent);
        super.new(name, parent);
        ap = new("ap", this);
    endfunction

    function void build_phase(uvm_phase phase);
        super.build_phase(phase);
        if (!uvm_config_db#(virtual avalon_mm_slave_if)::get(this, "", "csr_vif", vif))
            `uvm_fatal("CSR_MON", "csr_vif not found in config db")
    endfunction

    task run_phase(uvm_phase phase);
        acc_csr_item t;

        forever begin
            @(posedge vif.clk);
            if (vif.reset) continue;

            if (vif.write) begin
                t = acc_csr_item::type_id::create("t");
                t.kind    = acc_csr_item::CSR_WRITE;
                t.address = vif.address;
                t.data    = vif.writedata;
                ap.write(t);
            end
            else if (vif.read) begin
                t = acc_csr_item::type_id::create("t");
                t.kind    = acc_csr_item::CSR_READ;
                t.address = vif.address;
                @(negedge vif.clk);    // read data is sampled on the following negedge,
                t.data = vif.readdata; // exactly where cpu_read in accelerator_tb.sv samples it
                ap.write(t);
            end
        end
    endtask
endclass
