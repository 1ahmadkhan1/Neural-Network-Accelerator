// --------------------------------------------------- //
//                     Memory agent                    //
// --------------------------------------------------- //

// No sequencer: the DUT is the bus master, so the responder only reacts to
// what it requests. One agent per port: 32-bit for the sequential designs,
// 16-bit data plus 256-bit weight for the concurrent one.
class acc_mem_agent #(int DW = 32) extends uvm_agent;
    `uvm_component_param_utils(acc_mem_agent #(DW))

    acc_mem_responder #(DW) responder;
    acc_mem_monitor   #(DW) monitor;

    function new(string name, uvm_component parent);
        super.new(name, parent);
    endfunction

    function void build_phase(uvm_phase phase);
        super.build_phase(phase);
        responder = acc_mem_responder #(DW)::type_id::create("responder", this);
        monitor   = acc_mem_monitor   #(DW)::type_id::create("monitor", this);
    endfunction
endclass
