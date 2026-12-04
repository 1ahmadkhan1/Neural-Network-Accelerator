// --------------------------------------------------- //
//         CSR driver (models the NIOSII CPU)          //
// --------------------------------------------------- //

// Drives register accesses onto the s1 slave port with the same negedge
// timing as the cpu_write / cpu_read tasks in accelerator_tb.sv
class acc_csr_driver extends uvm_driver #(acc_csr_item);
    `uvm_component_utils(acc_csr_driver)

    virtual avalon_mm_slave_if vif;

    function new(string name, uvm_component parent);
        super.new(name, parent);
    endfunction

    function void build_phase(uvm_phase phase);
        super.build_phase(phase);
        if (!uvm_config_db#(virtual avalon_mm_slave_if)::get(this, "", "csr_vif", vif))
            `uvm_fatal("CSR_DRV", "csr_vif not found in config db")
    endfunction

    task run_phase(uvm_phase phase);
        // Idle the bus exactly like the initialization in accelerator_tb.sv
        vif.address    = 5'b0;
        vif.read       = 1'b0;
        vif.write      = 1'b0;
        vif.writedata  = 32'b0;
        vif.byteenable = 4'b1111;

        wait (vif.reset === 1'b0);

        forever begin
            seq_item_port.get_next_item(req);
            if (req.kind == acc_csr_item::CSR_WRITE)
                drive_write(req);
            else
                drive_read(req);
            seq_item_port.item_done();
        end
    endtask

    // Assert on a negedge, let the DUT sample on the posedge, release on the next negedge
    task drive_write(acc_csr_item t);
        @(negedge vif.clk);
        vif.address   = t.address;
        vif.write     = 1'b1;
        vif.writedata = t.data;

        @(posedge vif.clk);
        @(negedge vif.clk);
        vif.write     = 1'b0;
    endtask

    task drive_read(acc_csr_item t);
        @(negedge vif.clk);
        vif.address = t.address;
        vif.read    = 1'b1;

        @(posedge vif.clk);
        @(negedge vif.clk);
        t.data   = vif.readdata; // captured into the sequence's item (same object handle)
        vif.read = 1'b0;
    endtask
endclass
