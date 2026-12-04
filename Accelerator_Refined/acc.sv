module acc (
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

    // Memory master interface
    input  logic [31:0] acc_master_readdata,
    input  logic        acc_master_waitrequest,
    input  logic        acc_master_readdatavalid,

    output logic [31:0] acc_master_address,
    output logic        acc_master_read,
    output logic        acc_master_write,
    output logic [31:0] acc_master_writedata,
    output logic [3:0]  acc_master_byteenable
);

    logic clk;
    logic reset;

    assign clk   = clk_clk;
    assign reset = reset_reset;

    // --------------------------------------------------- //
    //                    Register map                     //
    // --------------------------------------------------- //
    //
    //  reg  name              access  description
    //  ---  ----------------  ------  ------------------------------------------------
    //   0   start             R/W     bit 0: start (level). Reads back {busy, done}
    //   1   input_base        R/W     byte address of the Q8.8 input vector
    //   2   weights_base      R/W     byte address of the Q8.8 weight matrix (row major)
    //   3   bias_base         R/W     byte address of the Q8.8 bias vector
    //   4   input_size        R/W     inputs per neuron
    //   5   output_size       R/W     number of output neurons
    //   6   relu_enable       R/W     bit 0: apply ReLU
    //   7   output_base       R/W     byte address the Q8.8 activations are written to
    //   8   busy_cycles       R       clock cycles from start to done of the last job
    //   9   read_wait_cycles  R       of those, cycles spent waiting for read data
    //
    // Registers 1-7 may be written at any time but are latched when start is
    // sampled, so a job always runs with the configuration it was started with.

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

    logic        start;        // start level from the NIOSII CPU
    logic [31:0] input_base;   // base address of input vector
    logic [31:0] weights_base; // base address of weight matrix
    logic [31:0] bias_base;    // base address of bias vector
    logic [31:0] output_base;  // base address of the output activations
    logic [31:0] input_size;   // number of inputs per neuron
    logic [31:0] output_size;  // number of output neurons
    logic        relu_enable;  // apply ReLU if 1
    logic        done;         // accelerator finished flag
    logic        busy;         // a job is in progress

    // Performance counters, reset when a job starts
    logic [31:0] busy_cycles;      // posedges from the one that sampled start to the one done rose on
    logic [31:0] read_wait_cycles; // cycles spent in a read state without readdatavalid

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
            default:              s1_readdata = 32'b0;
        endcase
    end


    // --------------------------------------------------- //
    //             Actual Accelerator FSM                  //
    // --------------------------------------------------- //

    // Parameters for arithmetic
    localparam int q_fractional_bits = 8; // Number of fractional bits in Q8.8

    // Accumulator width. Every product |x * w| < 2^30 and the bias contributes
    // < 2^24 after the Q16.16 shift, so 48 bits hold a dot product of up to
    // 2^17 = 131072 inputs without overflow.
    localparam int acc_width = 48;
    localparam signed [acc_width-1:0] q_max   = 48'sd32767;  // Maximum value for saturation
    localparam signed [acc_width-1:0] q_min   = -48'sd32768; // Minimum value for saturation
    localparam signed [acc_width-1:0] q_round = 48'sd1 <<< (q_fractional_bits - 1); // +0.5 in Q16.16

    // Defining local state encodings
    localparam [4:0] idle_st         = 5'b0_0000;
    localparam [4:0] outer_loop_st   = 5'b0_0001;
    localparam [4:0] read_1_st       = 5'b0_0010;
    localparam [4:0] inner_loop_st   = 5'b0_0011;
    localparam [4:0] read_2_st       = 5'b0_0100;
    localparam [4:0] read_3_st       = 5'b0_0101;
    localparam [4:0] dot_st          = 5'b0_0110;
    localparam [4:0] done_inn_st     = 5'b0_0111;
    localparam [4:0] saturate_st     = 5'b0_1000;
    localparam [4:0] write_st        = 5'b0_1001;
    localparam [4:0] write_wait_st   = 5'b0_1010;
    localparam [4:0] done_out_st     = 5'b1_1011;
    localparam [4:0] wait_start_st   = 5'b1_1100;

    logic [4:0] state = idle_st;

    assign done = state[4];                        // done_out_st and wait_start_st are the only states with the MSB set
    assign busy = (state != idle_st) && !done;     // anything in between is a job in progress

    // Configuration latched when start is sampled in idle_st. The FSM only
    // ever looks at these copies, never at the live CPU registers.
    logic [31:0] cfg_input_base;
    logic [31:0] cfg_input_size;
    logic [31:0] cfg_output_size;
    logic        cfg_relu_enable;

    // Address pointers. The data is laid out sequentially (row major weights,
    // one row per neuron), so every address is the previous one plus 2 -
    // no multiplier is needed anywhere in the address path.
    logic [31:0] b_ptr; // next bias to read
    logic [31:0] x_ptr; // next input to read (rewinds to cfg_input_base for every neuron)
    logic [31:0] w_ptr; // next weight to read (runs through the whole matrix)
    logic [31:0] o_ptr; // next activation to write

    // Loop counters
    logic [31:0] neuron_i;
    logic [31:0] input_j;

    // Datapath
    logic signed [15:0]          x;
    logic signed [15:0]          w;
    logic signed [31:0]          product;           // Q16.16 product of two Q8.8 values
    logic signed [acc_width-1:0] accumulation;      // Q16.16 dot product
    logic signed [acc_width-1:0] output_temp;       // rounded back to Q8.8, still full width
    logic signed [15:0]          neuron_activation; // saturated Q8.8 result

    assign product = x * w;

    logic in_read_state;
    assign in_read_state = (state == read_1_st) || (state == read_2_st) || (state == read_3_st);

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
            neuron_i              <= 32'b0;
            input_j               <= 32'b0;
            x                     <= 16'b0;
            w                     <= 16'b0;
            accumulation          <= '0;
            output_temp           <= '0;
            neuron_activation     <= 16'b0;
            acc_master_read       <= 1'b0;
            acc_master_write      <= 1'b0;
            acc_master_address    <= 32'b0;
            acc_master_writedata  <= 32'b0;
            acc_master_byteenable <= 4'b1111;
        end
        else begin
            // Kept outside the case so every state is counted without
            // touching each state's logic
            if (state == idle_st && start) begin
                busy_cycles      <= 32'd1; // accounts for the posedge that sampled start
                read_wait_cycles <= 32'b0;
            end
            else if (busy) begin
                busy_cycles <= busy_cycles + 1;
                if (in_read_state && !acc_master_readdatavalid)
                    read_wait_cycles <= read_wait_cycles + 1;
            end

            case (state)

                idle_st: begin
                    acc_master_read  <= 1'b0;
                    acc_master_write <= 1'b0;
                    if (start) begin
                        cfg_input_base  <= input_base;
                        cfg_input_size  <= input_size;
                        cfg_output_size <= output_size;
                        cfg_relu_enable <= relu_enable;
                        b_ptr           <= bias_base;
                        w_ptr           <= weights_base;
                        o_ptr           <= output_base;
                        neuron_i        <= 32'b0;
                        input_j         <= 32'b0;
                        state           <= outer_loop_st;
                    end
                end

                outer_loop_st: begin
                    if (neuron_i == cfg_output_size) begin
                        state <= done_out_st;
                    end else begin
                        state <= read_1_st;

                        // Read the neuron's Q8.8 bias
                        acc_master_read    <= 1'b1;
                        acc_master_address <= b_ptr;
                        b_ptr              <= b_ptr + 32'd2;

                        // The input vector is re-read from the top for every neuron
                        x_ptr   <= cfg_input_base;
                        input_j <= 32'b0;
                    end
                end

                read_1_st: begin

                    if (acc_master_read && acc_master_waitrequest) begin
                        acc_master_read <= 1'b1;   // keep request alive
                    end else begin
                        acc_master_read <= 1'b0;   // request accepted, now wait for data
                    end

                    if (acc_master_readdatavalid) begin
                        // Accumulation starts as the bias, sign extended and shifted to Q16.16
                        if (acc_master_address[1] == 1'b0)
                            accumulation <= acc_width'($signed(acc_master_readdata[15:0]))  <<< q_fractional_bits;
                        else
                            accumulation <= acc_width'($signed(acc_master_readdata[31:16])) <<< q_fractional_bits;
                        state <= inner_loop_st;
                    end
                end

                inner_loop_st: begin
                    if (input_j == cfg_input_size) begin
                        state <= done_inn_st;
                    end else begin
                        state <= read_2_st;

                        // Read input value
                        acc_master_read    <= 1'b1;
                        acc_master_address <= x_ptr;
                        x_ptr              <= x_ptr + 32'd2;
                    end
                end

                read_2_st: begin

                    if (acc_master_read && acc_master_waitrequest) begin
                        acc_master_read <= 1'b1;   // keep request alive
                    end else begin
                        acc_master_read <= 1'b0;   // request accepted, now wait for data
                    end

                    if (acc_master_readdatavalid) begin
                        // Capture the correct input value
                        if (acc_master_address[1] == 1'b0)
                            x <= acc_master_readdata[15:0];
                        else
                            x <= acc_master_readdata[31:16];

                        state <= read_3_st;

                        // Read the weight for the current neuron and input
                        acc_master_read    <= 1'b1;
                        acc_master_address <= w_ptr;
                        w_ptr              <= w_ptr + 32'd2;
                    end
                end

                read_3_st: begin

                    if (acc_master_read && acc_master_waitrequest) begin
                        acc_master_read <= 1'b1;   // keep request alive
                    end else begin
                        acc_master_read <= 1'b0;   // request accepted, now wait for data
                    end

                    if (acc_master_readdatavalid) begin
                        // Capture the correct weight value
                        if (acc_master_address[1] == 1'b0)
                            w <= acc_master_readdata[15:0];
                        else
                            w <= acc_master_readdata[31:16];

                        state <= dot_st;
                    end
                end

                dot_st: begin
                    acc_master_read <= 1'b0;
                    // Multiply-accumulate in Q16.16
                    accumulation <= accumulation + acc_width'(product);

                    // Move to the next input
                    input_j <= input_j + 1;
                    state   <= inner_loop_st;
                end

                done_inn_st: begin
                    // Round and shift back to Q8.8 scale, keeping the full width so
                    // the saturation stage sees the true value
                    if (accumulation >= 0) begin
                        output_temp <= (accumulation + q_round) >>> q_fractional_bits;
                    end else if (cfg_relu_enable) begin
                        output_temp <= '0; // ReLU clamps negative values to 0
                    end else begin
                        output_temp <= -((-accumulation + q_round) >>> q_fractional_bits);
                    end
                    state <= saturate_st;
                end

                saturate_st: begin
                    // Saturate the activation into the Q8.8 range
                    if (output_temp > q_max) begin
                        neuron_activation <= 16'sd32767;
                    end else if (output_temp < q_min) begin
                        neuron_activation <= -16'sd32768;
                    end else begin
                        neuron_activation <= output_temp[15:0];
                    end

                    // Get ready to write the activation to its output slot
                    state              <= write_st;
                    acc_master_address <= o_ptr;
                    o_ptr              <= o_ptr + 32'd2;
                end

                write_st: begin
                    // Write the activation into the halfword selected by the address
                    if (acc_master_address[1] == 1'b0) begin
                        acc_master_writedata  <= {16'b0, neuron_activation};
                        acc_master_byteenable <= 4'b0011;
                    end else begin
                        acc_master_writedata  <= {neuron_activation, 16'b0};
                        acc_master_byteenable <= 4'b1100;
                    end
                    acc_master_write <= 1'b1;
                    state            <= write_wait_st;
                end

                write_wait_st: begin
                    // Wait for the write to be accepted before moving on to the next neuron
                    if (!acc_master_waitrequest) begin
                        acc_master_write <= 1'b0;
                        state            <= outer_loop_st;
                        neuron_i         <= neuron_i + 1;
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
