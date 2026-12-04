// Lets the bench see the DUT's FSM without adding debug ports to the RTL:
// acc_tb_top assigns dut.state and dut.done onto it hierarchically.
// force_reset is OR-ed into the DUT reset so the reset test can pull reset
// in the middle of a job.
interface acc_fsm_probe_if(input logic clk, input logic reset);
    logic [4:0] state;
    logic       done;
    logic       force_reset = 1'b0;

    // Never reset: only the difference between two reads is used, so a job
    // is measured from the posedge that sampled start to the one done rose on
    longint unsigned cycle = 0;
    always_ff @(posedge clk) cycle <= cycle + 1;
endinterface
