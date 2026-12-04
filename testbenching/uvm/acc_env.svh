// --------------------------------------------------- //
//                     Environment                     //
// --------------------------------------------------- //

//   csr_agent     CPU register interface, driven and observed
//   mem_agent     sequential RTL: the single 32-bit master
//   data_agent    concurrent RTL: 16-bit data master (biases, inputs, activations)
//   weight_agent  concurrent RTL: 256-bit weight master
//   scoreboard    golden-model check of every read address and output write
//   fsm_checker   legal transitions and coverage, through the probe interface
//   mem_model     one memory image shared by all of the above, so a value the
//                 DUT writes is exactly what the next layer's check reads
class acc_env extends uvm_env;
    `uvm_component_utils(acc_env)

    acc_csr_agent         csr_agent;
    acc_mem_agent #(32)   mem_agent;
    acc_mem_agent #(16)   data_agent;
    acc_mem_agent #(256)  weight_agent;
    acc_scoreboard        scoreboard;
    acc_fsm_checker       fsm_checker;
    acc_mem_model         mem_model;

    function new(string name, uvm_component parent);
        super.new(name, parent);
    endfunction

    function void build_phase(uvm_phase phase);
        super.build_phase(phase);

        mem_model = acc_mem_model::type_id::create("mem_model");
        uvm_config_db#(acc_mem_model)::set(this, "*", "mem_model", mem_model);

        csr_agent = acc_csr_agent::type_id::create("csr_agent", this);
        if (sequential_rtl()) begin
            // The sequential FSM never has more than one read in flight
            uvm_config_db#(int unsigned)::set(this, "mem_agent.responder", "max_outstanding", 1);
            mem_agent = acc_mem_agent #(32)::type_id::create("mem_agent", this);
        end
        else begin
            // Each port may have up to its FIFO depth in flight
            uvm_config_db#(int unsigned)::set(this, "data_agent.responder",   "max_outstanding", FIFO_DEPTH);
            uvm_config_db#(int unsigned)::set(this, "weight_agent.responder", "max_outstanding", FIFO_DEPTH);
            data_agent   = acc_mem_agent #(16)::type_id::create("data_agent", this);
            weight_agent = acc_mem_agent #(256)::type_id::create("weight_agent", this);
        end
        scoreboard  = acc_scoreboard::type_id::create("scoreboard", this);
        fsm_checker = acc_fsm_checker::type_id::create("fsm_checker", this);
    endfunction

    function void connect_phase(uvm_phase phase);
        csr_agent.monitor.ap.connect(scoreboard.csr_export);
        if (sequential_rtl())
            mem_agent.monitor.ap.connect(scoreboard.mem_export);
        else begin
            data_agent.monitor.ap.connect(scoreboard.data_export);
            weight_agent.monitor.ap.connect(scoreboard.weight_export);
        end
    endfunction
endclass
