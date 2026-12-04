// --------------------------------------------------- //
//                      CSR agent                      //
// --------------------------------------------------- //

typedef uvm_sequencer #(acc_csr_item) acc_csr_sequencer;

class acc_csr_agent extends uvm_agent;
    `uvm_component_utils(acc_csr_agent)

    acc_csr_driver    driver;
    acc_csr_sequencer sequencer;
    acc_csr_monitor   monitor;

    function new(string name, uvm_component parent);
        super.new(name, parent);
    endfunction

    function void build_phase(uvm_phase phase);
        super.build_phase(phase);
        driver    = acc_csr_driver::type_id::create("driver", this);
        sequencer = acc_csr_sequencer::type_id::create("sequencer", this);
        monitor   = acc_csr_monitor::type_id::create("monitor", this);
    endfunction

    function void connect_phase(uvm_phase phase);
        driver.seq_item_port.connect(sequencer.seq_item_export);
    endfunction
endclass
