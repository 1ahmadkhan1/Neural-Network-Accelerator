// --------------------------------------------------- //
//      CSR transaction (CPU register interface)       //
// --------------------------------------------------- //

// One register access on the accelerator's s1 slave port, driven the same
// way the NIOSII CPU would (see cpu_write / cpu_read in accelerator_tb.sv)
class acc_csr_item extends uvm_sequence_item;
    typedef enum { CSR_WRITE, CSR_READ } kind_e;

    kind_e       kind;    // register write or register read
    logic [4:0]  address; // one of the REG_* addresses
    logic [31:0] data;    // write data, or read data filled in by the driver

    `uvm_object_utils(acc_csr_item)

    function new(string name = "acc_csr_item");
        super.new(name);
    endfunction

    function string convert2string();
        return $sformatf("%s addr=%0d data=0x%08h", kind.name(), address, data);
    endfunction
endclass
