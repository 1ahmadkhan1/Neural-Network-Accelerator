// --------------------------------------------------------------------- //
//   Neural-network layer accelerator: LANES-neuron-parallel MAC engine   //
// --------------------------------------------------------------------- //
//
// Computes one dense layer, activation[n] = f(bias[n] + sum_j x[j] * w[n][j])
// in Q8.8, for LANES output neurons at a time:
//
//   * the weight master reads one LANES*16-bit word per input j that holds
//     w[n][j] for all LANES neurons of the current group (transposed,
//     lane-packed layout - see "Weight memory layout" below)
//   * the data master streams the input vector x[j] (16 bits each) and, per
//     group, the LANES biases in, and the LANES activations out
//   * both read streams are pipelined (many reads in flight) and paired
//     through FIFOs, so a MAC step fires every cycle both x[j] and w[.][j]
//     have arrived, whatever the latency of either path
//
// Weight memory layout (byte addresses, W_BYTES = LANES * 2 = 32):
//   word index k = g * input_size + j          (g = neuron group, j = input)
//   at   weights_base + k * W_BYTES
//   bits [16*l +: 16] = w[g * LANES + l][j]     (lane l, Q8.8)
// Lanes beyond output_size in the last group are don't-care.
//
// Register map (Avalon-MM slave s1, 32-bit words):
//
//  reg  name              access  description
//  ---  ----------------  ------  ------------------------------------------------
//   0   start             R/W     bit 0: start (level). Reads back {busy, done}
//   1   input_base        R/W     byte address of the Q8.8 input vector
//   2   weights_base      R/W     byte address of the weight words (32-byte aligned)
//   3   bias_base         R/W     byte address of the Q8.8 bias vector
//   4   input_size        R/W     inputs per neuron
//   5   output_size       R/W     number of output neurons
//   6   relu_enable       R/W     bit 0: apply ReLU
//   7   output_base       R/W     byte address the Q8.8 activations are written to
//   8   busy_cycles       R       clock cycles from start to done of the last job
//   9   read_wait_cycles  R       of those, streaming cycles in which no MAC could fire
//  10   lanes             R       LANES (neurons computed per cycle)
//
// Registers 1-7 may be written at any time but are latched when start is
// sampled, so a job always runs with the configuration it was started with.

module acc #(
    parameter int LANES      = 16, // neurons computed in parallel
    parameter int FIFO_DEPTH = 16  // reads in flight per port
) (
    input  logic        clk_clk,
    input  logic        reset_reset,

    // CPU register interface
    input  logic [4:0]  s1_address,     // 32 addresses for 32 possible registers
    input  logic        s1_read,
    input  logic        s1_write,
    input  logic [31:0] s1_writedata,
    input  logic [3:0]  s1_byteenable,

    output logic [31:0] s1_readdata,
    output logic        s1_waitrequest,

    // Data master: 16-bit, pipelined reads. Inputs and biases in, activations out
    input  logic [15:0] data_master_readdata,
    input  logic        data_master_waitrequest,
    input  logic        data_master_readdatavalid,

    output logic [31:0] data_master_address,
    output logic        data_master_read,
    output logic        data_master_write,
    output logic [15:0] data_master_writedata,
    output logic [1:0]  data_master_byteenable,

    // Weight master: LANES*16-bit, pipelined, read only
    input  logic [LANES*16-1:0] weight_master_readdata,
    input  logic                weight_master_waitrequest,
    input  logic                weight_master_readdatavalid,

    output logic [31:0]         weight_master_address,
    output logic                weight_master_read
);

    logic clk;
    logic reset;

    assign clk   = clk_clk;
    assign reset = reset_reset;

    localparam int W_BYTES = LANES * 2;          // bytes per weight word
    localparam int LANE_W  = $clog2(LANES) + 1;  // lane counters run 0..LANES

    // --------------------------------------------------- //
    //                    Register file                    //
    // --------------------------------------------------- //

    localparam [4:0] REG_START            = 5'd0;
    localparam [4:0] REG_INPUT_BASE       = 5'd1;
    localparam [4:0] REG_WEIGHTS_BASE     = 5'd2;
    localparam [4:0] REG_BIAS_BASE        = 5'd3;
    localparam [4:0] REG_INPUT_SIZE       = 5'd4;
    localparam [4:0] REG_OUTPUT_SIZE      = 5'd5;
    localparam [4:0] REG_RELU_ENABLE      = 5'd6;
    localparam [4:0] REG_OUTPUT_BASE      = 5'd7;
    localparam [4:0] REG_BUSY_CYCLES      = 5'd8;
    localparam [4:0] REG_READ_WAIT_CYCLES = 5'd9;
    localparam [4:0] REG_LANES            = 5'd10;

    logic        start;        // start level from the NIOSII CPU
    logic [31:0] input_base;   // base address of input vector
    logic [31:0] weights_base; // base address of weight words
    logic [31:0] bias_base;    // base address of bias vector
    logic [31:0] output_base;  // base address of the output activations
    logic [31:0] input_size;   // number of inputs per neuron
    logic [31:0] output_size;  // number of output neurons
    logic        relu_enable;  // apply ReLU if 1
    logic        done;         // accelerator finished flag
    logic        busy;         // a job is in progress

    // Performance counters, reset when a job starts
    logic [31:0] busy_cycles;      // posedges from the one that sampled start to the one done rose on
    logic [31:0] read_wait_cycles; // streaming cycles with no MAC step (waiting for data)

    assign s1_waitrequest = 1'b0;

    always_ff @(posedge clk) begin
        if (reset) begin
            start        <= 1'b0;
            input_base   <= 32'b0;
            weights_base <= 32'b0;
            bias_base    <= 32'b0;
            output_base  <= 32'b0;
            input_size   <= 32'b0;
            output_size  <= 32'b0;
            relu_enable  <= 1'b0;
        end
        else if (s1_write) begin
            case (s1_address)
                REG_START:        start        <= s1_writedata[0];
                REG_INPUT_BASE:   input_base   <= s1_writedata;
                REG_WEIGHTS_BASE: weights_base <= s1_writedata;
                REG_BIAS_BASE:    bias_base    <= s1_writedata;
                REG_INPUT_SIZE:   input_size   <= s1_writedata;
                REG_OUTPUT_SIZE:  output_size  <= s1_writedata;
                REG_RELU_ENABLE:  relu_enable  <= s1_writedata[0];
                REG_OUTPUT_BASE:  output_base  <= s1_writedata;
                default: begin
                    // Read-only and undefined addresses ignore writes
                end
            endcase
        end
    end

    // Every register reads back at its own address
    always_comb begin
        case (s1_address)
            REG_START:            s1_readdata = {30'b0, busy, done};
            REG_INPUT_BASE:       s1_readdata = input_base;
            REG_WEIGHTS_BASE:     s1_readdata = weights_base;
            REG_BIAS_BASE:        s1_readdata = bias_base;
            REG_INPUT_SIZE:       s1_readdata = input_size;
            REG_OUTPUT_SIZE:      s1_readdata = output_size;
            REG_RELU_ENABLE:      s1_readdata = {31'b0, relu_enable};
            REG_OUTPUT_BASE:      s1_readdata = output_base;
            REG_BUSY_CYCLES:      s1_readdata = busy_cycles;
            REG_READ_WAIT_CYCLES: s1_readdata = read_wait_cycles;
            REG_LANES:            s1_readdata = LANES;
            default:              s1_readdata = 32'b0;
        endcase
    end


    // --------------------------------------------------- //
    //                     Arithmetic                      //
    // --------------------------------------------------- //

    localparam int q_fractional_bits = 8; // Number of fractional bits in Q8.8

    // Accumulator width. Every product |x * w| < 2^30 and the bias contributes
    // < 2^24 after the Q16.16 shift, so 48 bits hold a dot product of up to
    // 2^17 = 131072 inputs without overflow.
    localparam int acc_width = 48;
    localparam signed [acc_width-1:0] q_max   = 48'sd32767;  // Maximum value for saturation
    localparam signed [acc_width-1:0] q_min   = -48'sd32768; // Minimum value for saturation
    localparam signed [acc_width-1:0] q_round = 48'sd1 <<< (q_fractional_bits - 1); // +0.5 in Q16.16

    // Round a Q16.16 accumulation half away from zero back to Q8.8 scale,
    // applying ReLU on the way. Full width in and out so saturation sees
    // the true value.
    function automatic logic signed [acc_width-1:0] round_q88(input logic signed [acc_width-1:0] a,
                                                              input logic relu);
        if (a >= 0)     return (a + q_round) >>> q_fractional_bits;
        else if (relu)  return '0;
        else            return -((-a + q_round) >>> q_fractional_bits);
    endfunction

    // Saturate into the Q8.8 range
    function automatic logic signed [15:0] saturate_q88(input logic signed [acc_width-1:0] a);
        if (a > q_max)      return 16'sd32767;
        else if (a < q_min) return 16'sh8000; // -32768 (the signed decimal literal would overflow 16 bits)
        else                return a[15:0];
    endfunction


    // --------------------------------------------------- //
    //                   FSM and datapath                  //
    // --------------------------------------------------- //

    // State encodings. done is the MSB, as in the original design.
    localparam [4:0] idle_st       = 5'b0_0000;
    localparam [4:0] group_st      = 5'b0_0001; // set up the next group of LANES neurons
    localparam [4:0] stream_st     = 5'b0_0010; // biases, inputs and weights streamed, MACs fire
    localparam [4:0] write_st      = 5'b0_0011; // round / saturate / write one lane per cycle
    localparam [4:0] done_out_st   = 5'b1_1011;
    localparam [4:0] wait_start_st = 5'b1_1100;

    logic [4:0] state = idle_st;

    assign done = state[4];
    assign busy = (state != idle_st) && !done;

    // Configuration latched when start is sampled in idle_st
    logic [31:0] cfg_input_base;
    logic [31:0] cfg_input_size;
    logic [31:0] cfg_output_size;
    logic        cfg_relu_enable;

    // Address pointers, all sequential
    logic [31:0] b_ptr; // next bias to read
    logic [31:0] x_ptr; // next input to read (rewinds to cfg_input_base for every group)
    logic [31:0] w_ptr; // next weight word to read
    logic [31:0] o_ptr; // next activation to write

    // Group bookkeeping
    logic [31:0]       neuron_base; // first neuron of the current group
    logic [LANE_W-1:0] group_lanes; // neurons in the current group (1..LANES)

    // Stream phase: issue counters (what is still to be requested)
    logic [31:0]       d_bias_todo; // bias reads left to issue on the data port
    logic [31:0]       d_x_todo;    // input reads left to issue on the data port
    logic [31:0]       w_todo;      // weight reads left to issue on the weight port
    // and response counters
    logic [31:0]       bias_rsp_todo; // bias responses still expected (arrive before any input)
    logic [LANE_W-1:0] bias_lane;     // lane the next bias response initialises
    logic [31:0]       macs_done;     // MAC steps that have reached the accumulators

    // Reads in flight per port (issued, response not yet received). Each one
    // reserves a FIFO slot, so a port never issues more than it can absorb.
    logic [$clog2(FIFO_DEPTH):0] d_outstanding;
    logic [$clog2(FIFO_DEPTH):0] w_outstanding;

    // ---- pairing FIFOs ----
    logic                        x_push, x_pop, x_empty;
    logic [15:0]                 x_dout;
    logic [$clog2(FIFO_DEPTH):0] x_count;

    logic                        w_push, w_pop, w_empty;
    logic [LANES*16-1:0]         w_dout;
    logic [$clog2(FIFO_DEPTH):0] w_count;

    acc_fifo #(.WIDTH(16), .DEPTH(FIFO_DEPTH)) x_fifo (
        .clk(clk), .reset(reset),
        .push(x_push), .din(data_master_readdata),
        .pop(x_pop), .dout(x_dout),
        .empty(x_empty), .count(x_count)
    );

    acc_fifo #(.WIDTH(LANES*16), .DEPTH(FIFO_DEPTH)) w_fifo (
        .clk(clk), .reset(reset),
        .push(w_push), .din(weight_master_readdata),
        .pop(w_pop), .dout(w_dout),
        .empty(w_empty), .count(w_count)
    );

    // ---- MAC lanes ----
    // A MAC step fires whenever both an input and its weight word are waiting.
    // Stage P registers the LANES products, stage A adds them to the accumulators.
    logic                        mac_fire;
    logic                        p_valid;
    logic signed [31:0]          product [LANES];
    logic signed [acc_width-1:0] acc     [LANES];

    assign mac_fire = (state == stream_st) && !x_empty && !w_empty;
    assign x_pop    = mac_fire;
    assign w_pop    = mac_fire;

    // ---- write phase: round -> saturate -> write, one lane per cycle ----
    logic [LANE_W-1:0]           lane_r;      // next lane into the rounding stage
    logic                        r_valid;
    logic signed [acc_width-1:0] r_val;       // rounded (stage R)
    logic                        s_valid;
    logic signed [15:0]          s_val;       // saturated (stage S); stage W is the bus itself
    logic [LANE_W-1:0]           wr_todo;     // writes not yet accepted
    logic                        wr_advance;  // the write pipeline moves unless the bus stalls it
    logic                        wr_accept;

    assign wr_advance = !(data_master_write && data_master_waitrequest);
    assign wr_accept  =   data_master_write && !data_master_waitrequest;

    // ---- port issue conditions ----
    logic d_hold, d_want, d_can_issue;
    logic w_hold, w_want, w_can_issue;

    assign d_hold      = data_master_read && data_master_waitrequest;      // request not yet accepted
    assign d_want      = (d_bias_todo != 0) || (d_x_todo != 0);
    assign d_can_issue = (state == stream_st) && !d_hold && d_want &&
                         (32'(d_outstanding) + 32'(x_count) < FIFO_DEPTH);

    assign w_hold      = weight_master_read && weight_master_waitrequest;
    assign w_want      = (w_todo != 0);
    assign w_can_issue = (state == stream_st) && !w_hold && w_want &&
                         (32'(w_outstanding) + 32'(w_count) < FIFO_DEPTH);

    // Responses. Bias responses come back before any input response because
    // they were issued first and Avalon-MM returns a master's reads in order.
    logic d_rsp_bias;
    assign d_rsp_bias = data_master_readdatavalid && (bias_rsp_todo != 0);
    assign x_push     = data_master_readdatavalid && (bias_rsp_todo == 0);
    assign w_push     = weight_master_readdatavalid;

    assign data_master_byteenable = 2'b11;

    always_ff @(posedge clk) begin
        if (reset) begin
            state                 <= idle_st;
            busy_cycles           <= 32'b0;
            read_wait_cycles      <= 32'b0;
            cfg_input_base        <= 32'b0;
            cfg_input_size        <= 32'b0;
            cfg_output_size       <= 32'b0;
            cfg_relu_enable       <= 1'b0;
            b_ptr                 <= 32'b0;
            x_ptr                 <= 32'b0;
            w_ptr                 <= 32'b0;
            o_ptr                 <= 32'b0;
            neuron_base           <= 32'b0;
            group_lanes           <= '0;
            d_bias_todo           <= 32'b0;
            d_x_todo              <= 32'b0;
            w_todo                <= 32'b0;
            bias_rsp_todo         <= 32'b0;
            bias_lane             <= '0;
            macs_done             <= 32'b0;
            d_outstanding         <= '0;
            w_outstanding         <= '0;
            p_valid               <= 1'b0;
            lane_r                <= '0;
            r_valid               <= 1'b0;
            r_val                 <= '0;
            s_valid               <= 1'b0;
            s_val                 <= 16'b0;
            wr_todo               <= '0;
            data_master_read      <= 1'b0;
            data_master_write     <= 1'b0;
            data_master_address   <= 32'b0;
            data_master_writedata <= 16'b0;
            weight_master_read    <= 1'b0;
            weight_master_address <= 32'b0;
            for (int l = 0; l < LANES; l++) begin
                product[l] <= '0;
                acc[l]     <= '0;
            end
        end
        else begin
            // ---- performance counters, independent of the state logic ----
            if (state == idle_st && start) begin
                busy_cycles      <= 32'd1; // accounts for the posedge that sampled start
                read_wait_cycles <= 32'b0;
            end
            else if (busy) begin
                busy_cycles <= busy_cycles + 1;
                if (state == stream_st && !mac_fire)
                    read_wait_cycles <= read_wait_cycles + 1;
            end

            // ---- data port: issue, and bookkeeping of reads in flight ----
            if (!d_hold) begin
                data_master_read <= d_can_issue;
                if (d_can_issue) begin
                    if (d_bias_todo != 0) begin
                        data_master_address <= b_ptr;
                        b_ptr               <= b_ptr + 32'd2;
                        d_bias_todo         <= d_bias_todo - 1;
                    end else begin
                        data_master_address <= x_ptr;
                        x_ptr               <= x_ptr + 32'd2;
                        d_x_todo            <= d_x_todo - 1;
                    end
                end
            end
            d_outstanding <= d_outstanding + (d_can_issue ? 1'b1 : 1'b0) - (data_master_readdatavalid ? 1'b1 : 1'b0);

            // ---- weight port: issue and bookkeeping ----
            if (!w_hold) begin
                weight_master_read <= w_can_issue;
                if (w_can_issue) begin
                    weight_master_address <= w_ptr;
                    w_ptr                 <= w_ptr + W_BYTES;
                    w_todo                <= w_todo - 1;
                end
            end
            w_outstanding <= w_outstanding + (w_can_issue ? 1'b1 : 1'b0) - (weight_master_readdatavalid ? 1'b1 : 1'b0);

            // ---- bias responses initialise the accumulators ----
            // Never coincides with an accumulate: every bias response precedes
            // every input response on the data port, and the first accumulate
            // is two cycles behind the first input response.
            if (d_rsp_bias) begin
                acc[bias_lane] <= acc_width'($signed(data_master_readdata)) <<< q_fractional_bits;
                bias_lane      <= bias_lane + 1'b1;
                bias_rsp_todo  <= bias_rsp_todo - 1;
            end

            // ---- MAC pipeline ----
            p_valid <= mac_fire;
            if (mac_fire) begin
                for (int l = 0; l < LANES; l++)
                    product[l] <= $signed(x_dout) * $signed(w_dout[l*16 +: 16]);
            end
            if (p_valid) begin
                for (int l = 0; l < LANES; l++)
                    acc[l] <= acc[l] + acc_width'(product[l]);
                macs_done <= macs_done + 1;
            end

            // ---- control ----
            case (state)

                idle_st: begin
                    data_master_write <= 1'b0;
                    if (start) begin
                        // Latch the job's configuration and rewind everything
                        cfg_input_base  <= input_base;
                        cfg_input_size  <= input_size;
                        cfg_output_size <= output_size;
                        cfg_relu_enable <= relu_enable;
                        b_ptr           <= bias_base;
                        w_ptr           <= weights_base;
                        o_ptr           <= output_base;
                        neuron_base     <= 32'b0;
                        state           <= group_st;
                    end
                end

                group_st: begin
                    if (neuron_base >= cfg_output_size) begin
                        state <= done_out_st;
                    end else begin
                        // Lanes in this group: LANES, or whatever is left
                        if (cfg_output_size - neuron_base >= LANES) begin
                            group_lanes   <= LANE_W'(LANES);
                            d_bias_todo   <= LANES;
                            bias_rsp_todo <= LANES;
                        end else begin
                            group_lanes   <= LANE_W'(cfg_output_size - neuron_base);
                            d_bias_todo   <= cfg_output_size - neuron_base;
                            bias_rsp_todo <= cfg_output_size - neuron_base;
                        end

                        // Biases first, then inputs, on the data port; weight
                        // words on the weight port
                        d_x_todo  <= cfg_input_size;
                        w_todo    <= cfg_input_size;
                        x_ptr     <= cfg_input_base;
                        bias_lane <= '0;
                        macs_done <= 32'b0;
                        state     <= stream_st;
                    end
                end

                stream_st: begin
                    // Everything requested has been consumed once every bias has
                    // landed and every input has been through the accumulators
                    if (bias_rsp_todo == 0 && macs_done == cfg_input_size) begin
                        lane_r  <= '0;
                        r_valid <= 1'b0;
                        s_valid <= 1'b0;
                        wr_todo <= group_lanes;
                        state   <= write_st;
                    end
                end

                write_st: begin
                    if (wr_accept)
                        wr_todo <= wr_todo - 1'b1;

                    if (wr_advance) begin
                        // stage W (the bus) takes the saturated value
                        data_master_write <= s_valid;
                        if (s_valid) begin
                            data_master_writedata <= s_val;
                            data_master_address   <= o_ptr;
                            o_ptr                 <= o_ptr + 32'd2;
                        end
                        // stage S saturates what stage R rounded
                        s_valid <= r_valid;
                        s_val   <= saturate_q88(r_val);
                        // stage R rounds the next lane
                        if (lane_r < group_lanes) begin
                            r_valid <= 1'b1;
                            r_val   <= round_q88(acc[lane_r], cfg_relu_enable);
                            lane_r  <= lane_r + 1'b1;
                        end else begin
                            r_valid <= 1'b0;
                        end
                    end

                    if (wr_todo == 0) begin
                        neuron_base <= neuron_base + group_lanes;
                        state       <= group_st;
                    end
                end

                done_out_st: begin
                    state <= wait_start_st;
                end

                wait_start_st: begin
                    if (~start) state <= idle_st;
                end

                default: begin
                    state <= idle_st;
                end
            endcase
        end
    end

endmodule


// --------------------------------------------------------------------- //
//   Small synchronous FIFO: registered occupancy, first-word-fall-through  //
// --------------------------------------------------------------------- //
module acc_fifo #(
    parameter int WIDTH = 16,
    parameter int DEPTH = 16
) (
    input  logic                    clk,
    input  logic                    reset,
    input  logic                    push,
    input  logic [WIDTH-1:0]        din,
    input  logic                    pop,
    output logic [WIDTH-1:0]        dout,
    output logic                    empty,
    output logic [$clog2(DEPTH):0]  count
);
    localparam int AW = $clog2(DEPTH);

    logic [WIDTH-1:0] mem [DEPTH];
    logic [AW-1:0]    wr_ptr;
    logic [AW-1:0]    rd_ptr;

    assign dout  = mem[rd_ptr];
    assign empty = (count == 0);

    always_ff @(posedge clk) begin
        if (reset) begin
            wr_ptr <= '0;
            rd_ptr <= '0;
            count  <= '0;
        end
        else begin
            if (push) begin
                mem[wr_ptr] <= din;
                wr_ptr      <= wr_ptr + 1'b1;
            end
            if (pop)
                rd_ptr <= rd_ptr + 1'b1;
            count <= count + (push ? 1'b1 : 1'b0) - (pop ? 1'b1 : 1'b0);
        end
    end
endmodule
