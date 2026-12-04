// --------------------------------------------------- //
//   Shared definitions for the accelerator UVM bench  //
// --------------------------------------------------- //

// One bench, three RTL versions, picked at compile time by regress.sh:
//
//              datapath                         register interface
//   legacy     sequential (SEQUENTIAL_DUT)      original: outputs over the biases,
//                                               no readback, no counters, read live
//   refined    sequential (SEQUENTIAL_DUT)      output_base, readback, counters, latched
//   concurrent 16 lanes, two masters            same as refined, plus LANES
//
// The two axes are kept separate so each check asks only about the thing it
// depends on: sequential_rtl() for ports, weight layout and FSM, legacy_rtl()
// for the register interface.

function automatic bit sequential_rtl();
`ifdef SEQUENTIAL_DUT
    return 1'b1;
`else
    return 1'b0;
`endif
endfunction

function automatic bit legacy_rtl();
`ifdef LEGACY_DUT
    return 1'b1;
`else
    return 1'b0;
`endif
endfunction

// Register map, matching the CSR decode in the RTL
localparam logic [4:0] REG_START        = 5'b00000; // start signal; reads back {busy, done}
localparam logic [4:0] REG_INPUT_BASE   = 5'b00001; // base address of input vector
localparam logic [4:0] REG_WEIGHTS_BASE = 5'b00010; // base address of weight matrix
localparam logic [4:0] REG_BIAS_BASE    = 5'b00011; // base address of bias vector
localparam logic [4:0] REG_INPUT_SIZE   = 5'b00100; // number of inputs per neuron
localparam logic [4:0] REG_OUTPUT_SIZE  = 5'b00101; // number of output neurons
localparam logic [4:0] REG_RELU_ENABLE  = 5'b00110; // ReLU enable
// Not in the original RTL, which ignores these writes and returns done at every address
localparam logic [4:0] REG_OUTPUT_BASE      = 5'b00111; // base address of the output activations
localparam logic [4:0] REG_BUSY_CYCLES      = 5'b01000; // read-only: cycles from start to done
localparam logic [4:0] REG_READ_WAIT_CYCLES = 5'b01001; // read-only: of those, cycles waiting for read data
localparam logic [4:0] REG_LANES            = 5'b01010; // read-only, concurrent RTL only

// Concurrent RTL geometry
localparam int unsigned LANES        = 16;        // neurons per group, mirrors the acc.sv parameter
localparam int unsigned W_BYTES      = LANES * 2; // bytes per weight word
localparam int unsigned DATA_PORT_W  = 16;        // data master width (bits)
localparam int unsigned WEIGHT_PORT_W = LANES * 16; // weight master width (bits)
localparam int unsigned FIFO_DEPTH   = 16;        // reads in flight per port, mirrors acc.sv

// Byte address of weight w[n][j] for a layer with n_in inputs, in whichever
// layout the RTL under test expects:
//   sequential  row major:      base + (n * n_in + j) * 2
//   concurrent  lane packed:    word (n / LANES) * n_in + j, lane n % LANES
function automatic logic [31:0] weight_addr(logic [31:0] base, int unsigned n, int unsigned j, int unsigned n_in);
    if (sequential_rtl())
        return base + ((n * n_in + j) << 1);
    else
        return base + ((n / LANES) * n_in + j) * W_BYTES + (n % LANES) * 2;
endfunction

// Bytes a weight matrix occupies in the RTL's layout
function automatic int unsigned weight_bytes(int unsigned n_in, int unsigned n_out);
    if (sequential_rtl())
        return 2 * n_in * n_out;
    else
        return W_BYTES * n_in * ((n_out + LANES - 1) / LANES);
endfunction

// FSM state encodings (must match the RTL exactly)
`ifdef SEQUENTIAL_DUT
localparam logic [4:0] idle_st         = 5'b0_0000;
localparam logic [4:0] outer_loop_st   = 5'b0_0001;
localparam logic [4:0] read_1_st       = 5'b0_0010;
localparam logic [4:0] inner_loop_st   = 5'b0_0011;
localparam logic [4:0] read_2_st       = 5'b0_0100;
localparam logic [4:0] read_3_st       = 5'b0_0101;
localparam logic [4:0] dot_st          = 5'b0_0110;
localparam logic [4:0] done_inn_st     = 5'b0_0111;
localparam logic [4:0] saturate_st     = 5'b0_1000;
localparam logic [4:0] write_st        = 5'b0_1001;
localparam logic [4:0] write_wait_st   = 5'b0_1010;
localparam logic [4:0] done_out_st     = 5'b1_1011;
localparam logic [4:0] wait_start_st   = 5'b1_1100;
`else
localparam logic [4:0] idle_st         = 5'b0_0000;
localparam logic [4:0] group_st        = 5'b0_0001;
localparam logic [4:0] stream_st       = 5'b0_0010;
localparam logic [4:0] write_st        = 5'b0_0011;
localparam logic [4:0] done_out_st     = 5'b1_1011;
localparam logic [4:0] wait_start_st   = 5'b1_1100;
`endif

// Q8.8 helper so log messages can show 2.0 instead of 16'sh0200
function automatic real q88_to_real(logic signed [15:0] v);
    return real'(v) / 256.0;
endfunction

// Pretty-print a state encoding for log and error messages
function automatic string state_name(logic [4:0] s);
    case (s)
`ifdef SEQUENTIAL_DUT
        idle_st:       return "idle_st";
        outer_loop_st: return "outer_loop_st";
        read_1_st:     return "read_1_st";
        inner_loop_st: return "inner_loop_st";
        read_2_st:     return "read_2_st";
        read_3_st:     return "read_3_st";
        dot_st:        return "dot_st";
        done_inn_st:   return "done_inn_st";
        saturate_st:   return "saturate_st";
        write_st:      return "write_st";
        write_wait_st: return "write_wait_st";
        done_out_st:   return "done_out_st";
        wait_start_st: return "wait_start_st";
`else
        idle_st:       return "idle_st";
        group_st:      return "group_st";
        stream_st:     return "stream_st";
        write_st:      return "write_st";
        done_out_st:   return "done_out_st";
        wait_start_st: return "wait_start_st";
`endif
        default:       return $sformatf("UNKNOWN(5'b%05b)", s);
    endcase
endfunction
