// --------------------------------------------------- //
//            Byte addressable memory model            //
// --------------------------------------------------- //

// Sparse byte memory shared by three parts of the bench:
//   - the sequences backdoor-load inputs / weights / biases before each job
//   - the memory responder serves the DUT's reads and commits its writes
//   - the scoreboard reads it to compute the expected activations
class acc_mem_model extends uvm_object;
    `uvm_object_utils(acc_mem_model)

    logic [7:0] mem [logic [31:0]]; // associative array = sparse memory, unwritten bytes read as 0

    function new(string name = "acc_mem_model");
        super.new(name);
    endfunction

    function logic [7:0] read8(logic [31:0] address);
        return mem.exists(address) ? mem[address] : 8'h00;
    endfunction

    // Little-endian 16 bit access, same byte layout the directed tb used
    function void write16(logic [31:0] address, logic signed [15:0] data);
        mem[address]         = data[7:0];
        mem[address + 32'd1] = data[15:8];
    endfunction

    function logic signed [15:0] read16(logic [31:0] address);
        return {read8(address + 32'd1), read8(address)};
    endfunction

    // Word read the way an on chip memory of that width responds: the address
    // is aligned down to the word size, bytes are little-endian. n is the port
    // width in bytes (2, 4 or 32); the result is right aligned in 256 bits.
    function logic [255:0] read_bytes(logic [31:0] address, int unsigned n);
        logic [255:0] d = '0;
        logic [31:0]  a = address - (address % n);
        for (int unsigned i = 0; i < n; i++)
            d[8*i +: 8] = read8(a + i);
        return d;
    endfunction

    // Byte-enabled word write, committed exactly like a real Avalon slave would
    function void write_bytes(logic [31:0] address, logic [255:0] data, logic [31:0] byteenable, int unsigned n);
        logic [31:0] a = address - (address % n);
        for (int unsigned i = 0; i < n; i++)
            if (byteenable[i]) mem[a + i] = data[8*i +: 8];
    endfunction
endclass
