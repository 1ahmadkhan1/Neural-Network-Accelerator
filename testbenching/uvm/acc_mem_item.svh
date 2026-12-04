// --------------------------------------------------- //
//     Memory transaction (accelerator master ports)   //
// --------------------------------------------------- //

// One accepted command on one of the accelerator's memory master ports, as
// observed by a memory monitor. A command is "accepted" on a rising clock
// edge where it is asserted and waitrequest is low. Data is carried at the
// widest port width (256 bits); bytes says how many of them are real.
class acc_mem_item extends uvm_sequence_item;
    typedef enum { MEM_READ, MEM_WRITE } kind_e;

    kind_e        kind;       // read request or write
    logic [31:0]  address;    // byte address the accelerator drove
    logic [255:0] data;       // write data (writes only), right aligned
    logic [31:0]  byteenable; // which bytes the write touches (writes only), right aligned
    int unsigned  bytes;      // port width in bytes (2, 4 or 32)

    `uvm_object_utils(acc_mem_item)

    function new(string name = "acc_mem_item");
        super.new(name);
    endfunction

    function string convert2string();
        if (kind == MEM_WRITE) begin
            // Mask down to the port width so narrow ports print short numbers
            logic [255:0] d  = data       & ((256'd1 << (8 * bytes)) - 1);
            logic [31:0]  be = byteenable & ((32'd1  << bytes) - 1);
            return $sformatf("WRITE addr=0x%08h data=0x%0h be=%0b (%0d-byte port)", address, d, be, bytes);
        end
        else
            return $sformatf("READ  addr=0x%08h (%0d-byte port)", address, bytes);
    endfunction
endclass
