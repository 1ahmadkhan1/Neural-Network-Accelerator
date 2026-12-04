// --------------------------------------------------- //
//         Top level module for the UVM bench          //
// --------------------------------------------------- //

// regress.sh picks the RTL version with defines; acc_defs.svh explains them.

`include "uvm_macros.svh"

module acc_tb_top;
    import uvm_pkg::*;
    import acc_pkg::*;

    logic clk;
    logic reset;
    logic por_reset = 1'b1; // power-on reset, released after a few clocks

    // CPU register interface
    avalon_mm_slave_if s1_if(clk, reset);

    // Probe interface for the FSM checker, the reset test and cycle counting
    acc_fsm_probe_if fsm_if(clk, reset);

    // Memory master interfaces. All three widths are always instantiated
    // because the parameterised agents reference every width as a virtual
    // interface type and Questa needs an instance of each to resolve them;
    // the ones the selected DUT does not use stay idle.
    avalon_mm_master_if #(32)            acc_master_if(clk, reset); // sequential: the single master
    avalon_mm_master_if #(DATA_PORT_W)   data_if(clk, reset);       // concurrent: data master
    avalon_mm_master_if #(WEIGHT_PORT_W) weight_if(clk, reset);     // concurrent: weight master

`ifdef SEQUENTIAL_DUT
    // The original and refined accelerators have the same ports; only the
    // module name differs (the refined one uses the Platform Designer name).
`ifdef LEGACY_DUT
    accelerator dut (
`else
    acc dut (
`endif
        .clk_clk(clk),
        .reset_reset(reset),

        .s1_address(s1_if.address),
        .s1_read(s1_if.read),
        .s1_write(s1_if.write),
        .s1_writedata(s1_if.writedata),
        .s1_byteenable(s1_if.byteenable),
        .s1_readdata(s1_if.readdata),
        .s1_waitrequest(s1_if.waitrequest),

        .acc_master_readdata(acc_master_if.readdata),
        .acc_master_waitrequest(acc_master_if.waitrequest),
        .acc_master_readdatavalid(acc_master_if.readdatavalid),
        .acc_master_address(acc_master_if.address),
        .acc_master_read(acc_master_if.read),
        .acc_master_write(acc_master_if.write),
        .acc_master_writedata(acc_master_if.writedata),
        .acc_master_byteenable(acc_master_if.byteenable)
    );
`else
    // ---- concurrent accelerator: 16-bit data master + 256-bit weight master ----
    acc #(.LANES(LANES), .FIFO_DEPTH(FIFO_DEPTH)) dut (
        .clk_clk(clk),
        .reset_reset(reset),

        .s1_address(s1_if.address),
        .s1_read(s1_if.read),
        .s1_write(s1_if.write),
        .s1_writedata(s1_if.writedata),
        .s1_byteenable(s1_if.byteenable),
        .s1_readdata(s1_if.readdata),
        .s1_waitrequest(s1_if.waitrequest),

        .data_master_readdata(data_if.readdata),
        .data_master_waitrequest(data_if.waitrequest),
        .data_master_readdatavalid(data_if.readdatavalid),
        .data_master_address(data_if.address),
        .data_master_read(data_if.read),
        .data_master_write(data_if.write),
        .data_master_writedata(data_if.writedata),
        .data_master_byteenable(data_if.byteenable),

        .weight_master_readdata(weight_if.readdata),
        .weight_master_waitrequest(weight_if.waitrequest),
        .weight_master_readdatavalid(weight_if.readdatavalid),
        .weight_master_address(weight_if.address),
        .weight_master_read(weight_if.read)
    );

    // The weight master never writes
    assign weight_if.write      = 1'b0;
    assign weight_if.writedata  = '0;
    assign weight_if.byteenable = '1;
`endif

    // Hierarchical references, so the RTL needs no extra debug ports
    assign fsm_if.state = dut.state;
    assign fsm_if.done  = dut.done;

    // 50 MHz, the DE1-SoC's CLOCK_50 (same as accelerator_tb.sv)
    initial begin
        clk = 1'b0;
    end
    always begin
        #10 clk = ~clk;
    end

    // Reset: power-on reset for 5 clocks, plus the test-controlled force_reset
    assign reset = por_reset | fsm_if.force_reset;

    initial begin
        repeat (5) @(posedge clk);
        @(negedge clk); // away from the edge the DUT samples on
        por_reset = 1'b0;
    end

    initial begin
        uvm_config_db#(virtual avalon_mm_slave_if)::set(null, "*", "csr_vif", s1_if);
        uvm_config_db#(virtual acc_fsm_probe_if)::set(null, "*", "fsm_vif", fsm_if);
`ifdef SEQUENTIAL_DUT
        uvm_config_db#(virtual avalon_mm_master_if #(32))::set(null, "*.mem_agent.*", "vif", acc_master_if);
`else
        uvm_config_db#(virtual avalon_mm_master_if #(DATA_PORT_W))::set(null, "*.data_agent.*", "vif", data_if);
        uvm_config_db#(virtual avalon_mm_master_if #(WEIGHT_PORT_W))::set(null, "*.weight_agent.*", "vif", weight_if);
`endif
        run_test(); // +UVM_TESTNAME picks the test
    end
endmodule
