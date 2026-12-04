// --------------------------------------------------- //
//       FSM state transition checker + coverage       //
// --------------------------------------------------- //

// Flags any state transition outside the intended FSM, checks that done is
// the MSB of the state, and counts state and arc coverage so an arc no test
// reached shows up in the report instead of passing silently.
class acc_fsm_checker extends uvm_component;
    `uvm_component_utils(acc_fsm_checker)

    virtual acc_fsm_probe_if vif;

    bit legal_tr [logic [9:0]]; // set of allowed {previous, next} state pairs
    int unsigned num_states;    // for the coverage summary
    int unsigned num_arcs;

    logic [4:0]  prev_state;
    logic [4:0]  curr_state;
    bit          have_prev;
    int unsigned samples_seen;

    // Counted by hand because the Questa Starter license has no covergroups.
    // Illegal transitions are reported as errors, not counted.
    int unsigned state_hits [logic [4:0]];
    int unsigned tr_hits    [logic [9:0]];

    function new(string name, uvm_component parent);
        super.new(name, parent);
`ifdef SEQUENTIAL_DUT
        // Original and refined accelerators share this FSM: 13 states, 21 arcs
        legal_tr[{idle_st,       idle_st}]       = 1; // waiting for start
        legal_tr[{idle_st,       outer_loop_st}] = 1; // start seen
        legal_tr[{outer_loop_st, read_1_st}]     = 1; // next neuron: fetch bias
        legal_tr[{outer_loop_st, done_out_st}]   = 1; // all neurons finished
        legal_tr[{read_1_st,     read_1_st}]     = 1; // waiting for bias data
        legal_tr[{read_1_st,     inner_loop_st}] = 1; // bias captured
        legal_tr[{inner_loop_st, read_2_st}]     = 1; // next input: fetch x
        legal_tr[{inner_loop_st, done_inn_st}]   = 1; // dot product finished
        legal_tr[{read_2_st,     read_2_st}]     = 1; // waiting for input data
        legal_tr[{read_2_st,     read_3_st}]     = 1; // input captured, fetch weight
        legal_tr[{read_3_st,     read_3_st}]     = 1; // waiting for weight data
        legal_tr[{read_3_st,     dot_st}]        = 1; // weight captured
        legal_tr[{dot_st,        inner_loop_st}] = 1; // multiply-accumulate done
        legal_tr[{done_inn_st,   saturate_st}]   = 1; // round / ReLU applied
        legal_tr[{saturate_st,   write_st}]      = 1; // activation saturated
        legal_tr[{write_st,      write_wait_st}] = 1; // write issued
        legal_tr[{write_wait_st, write_wait_st}] = 1; // write stalled by waitrequest
        legal_tr[{write_wait_st, outer_loop_st}] = 1; // write accepted
        legal_tr[{done_out_st,   wait_start_st}] = 1; // done flag raised
        legal_tr[{wait_start_st, wait_start_st}] = 1; // waiting for start to clear
        legal_tr[{wait_start_st, idle_st}]       = 1; // handshake complete
        num_states = 13;
`else
        // Concurrent accelerator: 6 states, 11 arcs
        legal_tr[{idle_st,       idle_st}]       = 1; // waiting for start
        legal_tr[{idle_st,       group_st}]      = 1; // start seen
        legal_tr[{group_st,      stream_st}]     = 1; // next group of neurons
        legal_tr[{group_st,      done_out_st}]   = 1; // all neurons finished
        legal_tr[{stream_st,     stream_st}]     = 1; // streaming biases / inputs / weights
        legal_tr[{stream_st,     write_st}]      = 1; // every MAC step accumulated
        legal_tr[{write_st,      write_st}]      = 1; // round / saturate / write lanes
        legal_tr[{write_st,      group_st}]      = 1; // all activations accepted
        legal_tr[{done_out_st,   wait_start_st}] = 1; // done flag raised
        legal_tr[{wait_start_st, wait_start_st}] = 1; // waiting for start to clear
        legal_tr[{wait_start_st, idle_st}]       = 1; // handshake complete
        num_states = 6;
`endif
        num_arcs = legal_tr.num();
    endfunction

    function void build_phase(uvm_phase phase);
        super.build_phase(phase);
        if (!uvm_config_db#(virtual acc_fsm_probe_if)::get(this, "", "fsm_vif", vif))
            `uvm_fatal("FSM", "fsm_vif not found in config db")
    endfunction

    // True only for the defined state encodings
    function bit state_known(logic [4:0] s);
        case (s)
`ifdef SEQUENTIAL_DUT
            idle_st, outer_loop_st, read_1_st, inner_loop_st,
            read_2_st, read_3_st, dot_st, done_inn_st,
            saturate_st, write_st, write_wait_st, done_out_st,
            wait_start_st: return 1'b1;
`else
            idle_st, group_st, stream_st, write_st,
            done_out_st, wait_start_st: return 1'b1;
`endif
            default:       return 1'b0;
        endcase
    endfunction

    task run_phase(uvm_phase phase);
        forever begin
            @(posedge vif.clk);

            if (vif.reset) begin
                have_prev = 0; // transitions across reset are not checked
                continue;
            end

            curr_state = vif.state;

            if (!state_known(curr_state))
                `uvm_error("FSM", $sformatf("FSM entered an undefined state: %s", state_name(curr_state)))
            else if (!have_prev) begin
                // The first cycle out of reset must land in idle_st
                if (curr_state !== idle_st)
                    `uvm_error("FSM", $sformatf("FSM came out of reset in %s instead of idle_st", state_name(curr_state)))
            end
            else if (!legal_tr.exists({prev_state, curr_state}))
                `uvm_error("FSM", $sformatf("illegal transition %s -> %s",
                                            state_name(prev_state), state_name(curr_state)))
            else begin
                // exists() check avoids Questa's missing-entry warning on first hit
                if (tr_hits.exists({prev_state, curr_state})) tr_hits[{prev_state, curr_state}]++;
                else                                          tr_hits[{prev_state, curr_state}] = 1;
            end

            // done must be exactly the MSB of the state encoding
            if (vif.done !== curr_state[4])
                `uvm_error("FSM", $sformatf("done=%0b does not match state[4] in %s",
                                            vif.done, state_name(curr_state)))

            if (state_known(curr_state)) begin
                if (state_hits.exists(curr_state)) state_hits[curr_state]++;
                else                               state_hits[curr_state] = 1;
            end
            samples_seen++;
            prev_state = curr_state;
            have_prev  = 1;
        end
    endtask

    // Coverage summary. Any arc that was never exercised is listed by name
    // so a coverage hole is obvious.
    function void report_phase(uvm_phase phase);
        string missing;
        foreach (legal_tr[key]) begin
            if (!tr_hits.exists(key))
                missing = {missing, $sformatf(" %s->%s", state_name(key[9:5]), state_name(key[4:0]))};
        end
        `uvm_info("FSM", $sformatf("checked %0d cycles - states covered %0d/%0d, transitions covered %0d/%0d",
                                   samples_seen, state_hits.num(), num_states, tr_hits.num(), num_arcs), UVM_LOW)
        if (missing != "")
            `uvm_info("FSM", $sformatf("transitions never exercised:%s", missing), UVM_LOW)
    endfunction
endclass
