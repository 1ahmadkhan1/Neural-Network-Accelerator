// --------------------------------------------------- //
//                     Test library                    //
// --------------------------------------------------- //
// Run any test with:
//   vsim -L mtiUvm acc_tb_top +UVM_TESTNAME=<test name> -do "run -all"

// Base test: builds the environment and provides the common run flow.
// Derived tests only pick a sequence (and optionally memory timing knobs).
class acc_base_test extends uvm_test;
    `uvm_component_utils(acc_base_test)

    acc_env env;
    virtual acc_fsm_probe_if fsm_vif;

    function new(string name, uvm_component parent);
        super.new(name, parent);
    endfunction

    function void build_phase(uvm_phase phase);
        uvm_report_server svr;
        super.build_phase(phase);
        env = acc_env::type_id::create("env", this);
        if (!uvm_config_db#(virtual acc_fsm_probe_if)::get(this, "", "fsm_vif", fsm_vif))
            `uvm_fatal("TEST", "fsm_vif not found in config db")

        // One broken job produces a mismatch per output, so stop after 30
        // instead of flooding the transcript
        svr = uvm_report_server::get_server();
        svr.set_max_quit_count(30);
    endfunction

    // Derived tests put their stimulus here
    virtual task main_body();
    endtask

    task run_phase(uvm_phase phase);
        phase.raise_objection(this);
        main_body();
        repeat (10) @(posedge fsm_vif.clk); // let the last bus command reach the monitors
        phase.drop_objection(this);
    endtask

    // regress.sh decides pass/fail by looking for this exact line
    function void report_phase(uvm_phase phase);
        uvm_report_server svr = uvm_report_server::get_server();
        if (svr.get_severity_count(UVM_FATAL) + svr.get_severity_count(UVM_ERROR) == 0)
            `uvm_info("TEST", "TEST PASSED", UVM_NONE)
        else
            `uvm_info("TEST", "TEST FAILED", UVM_NONE)
    endfunction
endclass


// Same scenario as accelerator_tb.sv, checked by the scoreboard instead of
// hand-computed constants
class acc_smoke_test extends acc_base_test;
    `uvm_component_utils(acc_smoke_test)

    function new(string name, uvm_component parent);
        super.new(name, parent);
    endfunction

    task main_body();
        acc_smoke_seq seq;
        seq = acc_smoke_seq::type_id::create("seq");
        seq.start(env.csr_agent.sequencer);
    endtask
endclass


// Main constrained-random regression: 20 random layer jobs with variable
// pipelined read latency on the memory port
class acc_random_test extends acc_base_test;
    `uvm_component_utils(acc_random_test)

    function new(string name, uvm_component parent);
        super.new(name, parent);
    endfunction

    function void build_phase(uvm_phase phase);
        super.build_phase(phase);
        uvm_config_db#(int unsigned)::set(this, "env.*_agent.responder", "min_latency", 1);
        uvm_config_db#(int unsigned)::set(this, "env.*_agent.responder", "max_latency", 4);
    endfunction

    task main_body();
        acc_random_layer_seq seq;
        seq = acc_random_layer_seq::type_id::create("seq");
        seq.num_jobs = 20;
        seq.start(env.csr_agent.sequencer);
    endtask
endclass


// ReLU corner test: accumulations pushed negative so the clamp is exercised
class acc_relu_test extends acc_base_test;
    `uvm_component_utils(acc_relu_test)

    function new(string name, uvm_component parent);
        super.new(name, parent);
    endfunction

    task main_body();
        acc_relu_seq seq;
        seq = acc_relu_seq::type_id::create("seq");
        seq.start(env.csr_agent.sequencer);
    endtask
endclass


// Saturation corner test: extreme Q8.8 values overflow both output rails
class acc_saturate_test extends acc_base_test;
    `uvm_component_utils(acc_saturate_test)

    function new(string name, uvm_component parent);
        super.new(name, parent);
    endfunction

    task main_body();
        acc_saturate_seq seq;
        seq = acc_saturate_seq::type_id::create("seq");
        seq.start(env.csr_agent.sequencer);
    endtask
endclass


// FSM edge cases: 1x1 layer, input_size == 0 and output_size == 0
class acc_edge_test extends acc_base_test;
    `uvm_component_utils(acc_edge_test)

    function new(string name, uvm_component parent);
        super.new(name, parent);
    endfunction

    task main_body();
        acc_edge_seq seq;
        seq = acc_edge_seq::type_id::create("seq");
        seq.start(env.csr_agent.sequencer);
    endtask
endclass


// Reset recovery: yank reset in the middle of a computation, check the FSM
// lands back in idle_st, then run a clean job to prove full recovery
class acc_reset_test extends acc_base_test;
    `uvm_component_utils(acc_reset_test)

    function new(string name, uvm_component parent);
        super.new(name, parent);
    endfunction

    task main_body();
        acc_start_only_seq   sseq;
        acc_random_layer_seq rseq;

        // Kick off a job without waiting for it to finish
        sseq = acc_start_only_seq::type_id::create("sseq");
        sseq.start(env.csr_agent.sequencer);

        // Let the FSM get well into the computation, then pull reset
        wait (fsm_vif.state != idle_st);
        repeat ($urandom_range(40, 5)) @(posedge fsm_vif.clk);
        `uvm_info("TEST", $sformatf("asserting reset in state %s", state_name(fsm_vif.state)), UVM_LOW)

        @(negedge fsm_vif.clk);
        fsm_vif.force_reset = 1'b1;
        repeat (3) @(posedge fsm_vif.clk);
        @(negedge fsm_vif.clk);
        fsm_vif.force_reset = 1'b0;

        // The very next cycle the FSM must be back in idle_st
        @(negedge fsm_vif.clk);
        if (fsm_vif.state !== idle_st)
            `uvm_error("TEST", $sformatf("FSM is in %s after reset instead of idle_st", state_name(fsm_vif.state)))
        else
            `uvm_info("TEST", "FSM returned to idle_st after mid-computation reset", UVM_LOW)

        // The aborted job's expectations no longer apply
        env.scoreboard.flush();

        // Prove the accelerator fully recovers by running a clean job
        rseq = acc_random_layer_seq::type_id::create("rseq");
        rseq.num_jobs = 1;
        rseq.start(env.csr_agent.sequencer);
    endtask
endclass


// Layers wider than LANES neurons: the concurrent RTL's group loop, with
// pipelined latency on both ports
class acc_group_test extends acc_base_test;
    `uvm_component_utils(acc_group_test)

    function new(string name, uvm_component parent);
        super.new(name, parent);
    endfunction

    function void build_phase(uvm_phase phase);
        super.build_phase(phase);
        uvm_config_db#(int unsigned)::set(this, "env.*_agent.responder", "min_latency", 1);
        uvm_config_db#(int unsigned)::set(this, "env.*_agent.responder", "max_latency", 3);
    endfunction

    task main_body();
        acc_group_seq seq;
        seq = acc_group_seq::type_id::create("seq");
        seq.start(env.csr_agent.sequencer);
    endtask
endclass


// Realistic-fabric stress: random waitrequest back-pressure plus variable
// read latency. An Avalon slave may assert waitrequest at any time, even
// between commands, so a compliant master has to cope with it.
class acc_stress_test extends acc_base_test;
    `uvm_component_utils(acc_stress_test)

    function new(string name, uvm_component parent);
        super.new(name, parent);
    endfunction

    function void build_phase(uvm_phase phase);
        super.build_phase(phase);
        uvm_config_db#(int unsigned)::set(this, "env.*_agent.responder", "waitrequest_pct", 30);
        uvm_config_db#(int unsigned)::set(this, "env.*_agent.responder", "min_latency", 1);
        uvm_config_db#(int unsigned)::set(this, "env.*_agent.responder", "max_latency", 4);
    endfunction

    task main_body();
        acc_random_layer_seq seq;
        seq = acc_random_layer_seq::type_id::create("seq");
        seq.num_jobs = 10;
        seq.start(env.csr_agent.sequencer);
    endtask
endclass


// Performance yardstick: the real 784 -> 16 -> 16 -> 10 network, cycle-exact.
// Memory is ideal by default (1-cycle reads, no waitrequest), which gives the
// RTL's own floor; +perf_latency=N models a slower fabric.
// +perf_budget=N turns the test into a regression guard: total cycles above
// the budget is an error.
class acc_perf_test extends acc_base_test;
    `uvm_component_utils(acc_perf_test)

    function new(string name, uvm_component parent);
        super.new(name, parent);
    endfunction

    function void build_phase(uvm_phase phase);
        int unsigned latency = 1;
        super.build_phase(phase);
        void'($value$plusargs("perf_latency=%d", latency));
        uvm_config_db#(int unsigned)::set(this, "env.*_agent.responder", "min_latency", latency);
        uvm_config_db#(int unsigned)::set(this, "env.*_agent.responder", "max_latency", latency);
    endfunction

    task main_body();
        acc_mlp_perf_seq seq;
        longint unsigned total_cycles = 0;
        int unsigned     total_macs   = 0;
        int unsigned     budget       = 0;
        string           names[3]     = '{"layer 1 (784 x 16)", "layer 2 ( 16 x 16)", "layer 3 ( 16 x 10)"};

        seq = acc_mlp_perf_seq::type_id::create("seq");
        seq.start(env.csr_agent.sequencer);

        `uvm_info("PERF", "---------------------------------------------------------------------------", UVM_NONE)
        `uvm_info("PERF", "  layer                 cycles      MACs   cycles/MAC   cyc/neuron   read-wait", UVM_NONE)
        foreach (seq.layer_cycles[l]) begin
            `uvm_info("PERF", $sformatf("  %-18s %10d %9d %12.3f %12.1f %9.1f%%",
                                        names[l], seq.layer_cycles[l], seq.layer_macs[l],
                                        real'(seq.layer_cycles[l]) / real'(seq.layer_macs[l]),
                                        real'(seq.layer_cycles[l]) / real'(seq.layer_neurons[l]),
                                        100.0 * real'(seq.layer_read_wait[l]) / real'(seq.layer_cycles[l])), UVM_NONE)
            total_cycles += seq.layer_cycles[l];
            total_macs   += seq.layer_macs[l];
        end
        `uvm_info("PERF", $sformatf("  %-18s %10d %9d %12.3f", "total", total_cycles, total_macs,
                                    real'(total_cycles) / real'(total_macs)), UVM_NONE)
        if (legacy_rtl())
            `uvm_info("PERF", "  (read-wait is the DUT's own counter; the legacy RTL has none)", UVM_NONE)
        `uvm_info("PERF", $sformatf("  = %0.1f us per inference at 50 MHz (accelerator only, no CPU overhead)",
                                    real'(total_cycles) / 50.0), UVM_NONE)
        `uvm_info("PERF", "---------------------------------------------------------------", UVM_NONE)

        if ($value$plusargs("perf_budget=%d", budget) && total_cycles > budget)
            `uvm_error("PERF", $sformatf("total %0d cycles exceeds the budget of %0d", total_cycles, budget))
    endtask
endclass


// Directed rounding-stage overflow check: the 511-product job must pass, the
// two 784-product jobs expose the 32-bit output_temp truncation in the
// original RTL
class acc_overflow_test extends acc_base_test;
    `uvm_component_utils(acc_overflow_test)

    function new(string name, uvm_component parent);
        super.new(name, parent);
    endfunction

    task main_body();
        acc_overflow_seq seq;
        seq = acc_overflow_seq::type_id::create("seq");
        seq.start(env.csr_agent.sequencer);
    endtask
endclass


// Directed idempotence check: the same layer run twice on the same memory
// must give the same outputs (fails on the original RTL, which writes the
// outputs over the biases)
class acc_rerun_test extends acc_base_test;
    `uvm_component_utils(acc_rerun_test)

    function new(string name, uvm_component parent);
        super.new(name, parent);
    endfunction

    task main_body();
        acc_rerun_seq seq;
        seq = acc_rerun_seq::type_id::create("seq");
        seq.start(env.csr_agent.sequencer);
    endtask
endclass


// Directed configuration-latch check: registers rewritten mid-job must not
// affect the running job (fails on the original RTL, which reads them live)
class acc_latch_test extends acc_base_test;
    `uvm_component_utils(acc_latch_test)

    function new(string name, uvm_component parent);
        super.new(name, parent);
    endfunction

    task main_body();
        acc_latch_seq seq;
        seq = acc_latch_seq::type_id::create("seq");
        seq.start(env.csr_agent.sequencer);
    endtask
endclass
