// Avalon-MM master interface (as seen from the slave / responder side).
// DW is the data width in bits: 32 for the original accelerator's single
// master, 16 and 256 for the concurrent accelerator's data and weight masters.
interface avalon_mm_master_if #(parameter int DW = 32) (input logic clk, input logic reset);
    logic [DW-1:0]   readdata;
    logic            waitrequest;
    logic            readdatavalid;
    logic [31:0]     address;
    logic            read;
    logic            write;
    logic [DW-1:0]   writedata;
    logic [DW/8-1:0] byteenable;
endinterface
