// --------------------------------------------------- //
//        Constrained-random layer job stimulus        //
// --------------------------------------------------- //

// One complete "compute a layer" job: the register settings plus the
// input / weight / bias contents that get backdoor-loaded into memory
// before the accelerator is started.
//
// NOTE: the Questa Starter license does not include the SystemVerilog
// constraint solver (svverification feature), so randomization is done
// procedurally with $urandom_range while enforcing the same constraints a
// solver would: bounded sizes, halfword-aligned non-overlapping regions in
// the low 4KB, and weighted Q8.8 value distributions.
class acc_layer_job extends uvm_sequence_item;

    // Weighted value distributions for the Q8.8 data arrays
    typedef enum {
        VALS_MIXED,      // mostly small values with occasional extremes
        VALS_MOSTLY_NEG, // pushes accumulations below zero, for ReLU
        VALS_STRICT_NEG, // always negative
        VALS_EXTREME     // only the extreme magnitudes, to drive saturation
    } value_profile_e;

    // ------ job fields (filled by do_randomize, or directly by a directed sequence) ------ //
    int unsigned input_size;    // number of inputs per neuron
    int unsigned output_size;   // number of output neurons
    bit          relu_enable;   // apply ReLU if 1

    logic [31:0] input_base;    // base address of input vector
    logic [31:0] weights_base;  // base address of weight matrix (row major, one row per neuron)
    logic [31:0] bias_base;     // base address of bias vector
    logic [31:0] output_base;   // where the activations go (== bias_base on the legacy RTL)

    logic signed [15:0] inputs[];  // Q8.8 input vector
    logic signed [15:0] weights[]; // Q8.8 weight matrix, flattened [neuron * input_size + input]
                                   // (the memory layout is the RTL's - see weight_addr in acc_defs)
    logic signed [15:0] biases[];  // Q8.8 bias vector

    // ------ randomization knobs (sequences set these before calling do_randomize) ------ //
    int unsigned    min_input_size  = 0; // 0 is allowed but rare, see pick_size
    int unsigned    max_input_size  = 8; // small layers keep jobs short; the math is size-independent
    int unsigned    min_output_size = 0;
    int unsigned    max_output_size = 8;
    int             force_relu      = -1; // -1 = random, 0 / 1 = forced
    value_profile_e input_profile   = VALS_MIXED;
    value_profile_e weight_profile  = VALS_MIXED;
    value_profile_e bias_profile    = VALS_MIXED;

    `uvm_object_utils(acc_layer_job)

    function new(string name = "acc_layer_job");
        super.new(name);
    endfunction

    // Fill every job field according to the knobs above
    function void do_randomize();
        input_size  = pick_size(min_input_size, max_input_size);
        output_size = pick_size(min_output_size, max_output_size);
        relu_enable = (force_relu < 0) ? bit'($urandom_range(1)) : bit'(force_relu);

        inputs  = new[input_size];
        weights = new[input_size * output_size];
        biases  = new[output_size];
        foreach (inputs[j])  inputs[j]  = rand_val(input_profile);
        foreach (weights[k]) weights[k] = rand_val(weight_profile);
        foreach (biases[i])  biases[i]  = rand_val(bias_profile);

        place_regions();
    endfunction

    // Pick a layer dimension. A zero-size layer is a legal FSM edge case,
    // so when the range allows it, it shows up about 1 time in 20.
    function int unsigned pick_size(int unsigned min_size, int unsigned max_size);
        if (min_size == 0) begin
            if ($urandom_range(19) == 0) return 0;
            min_size = 1;
        end
        if (max_size == 0) return 0;
        return $urandom_range(max_size, min_size);
    endfunction

    // Draw one Q8.8 value from the requested weighted distribution
    function logic signed [15:0] rand_val(value_profile_e profile);
        int v;
        case (profile)
            VALS_MOSTLY_NEG: v = ($urandom_range(9) < 8) ? -$urandom_range(8192, 256)
                                                         :  $urandom_range(8192, 256);
            VALS_STRICT_NEG: v = -$urandom_range(16384, 256);
            VALS_EXTREME:
                case ($urandom_range(3))
                    0:       v = -32768;
                    1:       v =  32767;
                    2:       v = -16384;
                    default: v =  16384;
                endcase
            default: // VALS_MIXED: buckets weighted 1:2:6:2:1, centered on small values
                case ($urandom_range(11))
                    0:       v = -$urandom_range(32768, 8193);
                    1, 2:    v = -$urandom_range(8192, 513);
                    9, 10:   v =  $urandom_range(8191, 512);
                    11:      v =  $urandom_range(32767, 8192);
                    default: v =  $urandom_range(1023, 0) - 512; // [-512:511]
                endcase
        endcase
        return v;
    endfunction

    // Place the four data regions in the low 4KB without overlap, in random
    // order with random even gaps. Overlap must be avoided because the
    // accelerator writes its outputs while it is still reading, so an overlap
    // would corrupt inputs or weights mid-job. Random placement still
    // exercises both halfword alignments of every base address.
    function void place_regions();
        int unsigned lens[4];
        int unsigned bases[4];
        int unsigned order[4];
        int unsigned cursor;
        int unsigned tmp;

        lens[0] = 2 * input_size;                         // input vector bytes
        lens[1] = weight_bytes(input_size, output_size);  // weight matrix bytes, in the RTL's layout
        lens[2] = 2 * output_size;                        // bias vector bytes
        lens[3] = 2 * output_size;                        // output vector bytes

        // Random placement order (Fisher-Yates shuffle)
        order = '{0, 1, 2, 3};
        for (int i = 3; i > 0; i--) begin
            int j = $urandom_range(i);
            tmp = order[i]; order[i] = order[j]; order[j] = tmp;
        end

        // Random even start in the low 2KB, then regions with random even gaps.
        // Worst case: 2048 + 272 bytes of data + 4 * 64 of gaps + alignment < 4096.
        cursor = 2 * $urandom_range(1024);
        foreach (order[k]) begin
            // The concurrent RTL reads weights as 32-byte words, so that
            // region must start on a word boundary
            if (order[k] == 1 && !sequential_rtl())
                cursor = (cursor + W_BYTES - 1) / W_BYTES * W_BYTES;
            bases[order[k]] = cursor;
            cursor += lens[order[k]] + 2 * $urandom_range(32);
        end

        input_base   = bases[0];
        weights_base = bases[1];
        bias_base    = bases[2];
        set_output_base(bases[3]);
    endfunction

    // The original RTL has no output register and always writes over the
    // biases, so on that RTL output_base is forced to bias_base to make the
    // expectations match what it actually does
    function void set_output_base(logic [31:0] base);
        output_base = legacy_rtl() ? bias_base : base;
    endfunction

    function string convert2string();
        return $sformatf("layer job: %0d neurons x %0d inputs, relu=%0b, inputs@0x%04h weights@0x%04h biases@0x%04h outputs@0x%04h",
                         output_size, input_size, relu_enable, input_base, weights_base, bias_base, output_base);
    endfunction
endclass
