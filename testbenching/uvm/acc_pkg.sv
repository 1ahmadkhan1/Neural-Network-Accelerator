// --------------------------------------------------- //
//        UVM package for the accelerator bench        //
// --------------------------------------------------- //

`include "uvm_macros.svh"

package acc_pkg;
    import uvm_pkg::*;

    // Shared constants and helpers
    `include "acc_defs.svh"

    // Transactions and the shared memory model
    `include "acc_csr_item.svh"
    `include "acc_mem_item.svh"
    `include "acc_mem_model.svh"
    `include "acc_layer_job.svh"

    // CSR agent (models the NIOSII CPU side)
    `include "acc_csr_driver.svh"
    `include "acc_csr_monitor.svh"
    `include "acc_csr_agent.svh"

    // Memory agent (models the on chip memory side)
    `include "acc_mem_responder.svh"
    `include "acc_mem_monitor.svh"
    `include "acc_mem_agent.svh"

    // Checking
    `include "acc_scoreboard.svh"
    `include "acc_fsm_checker.svh"

    // Stimulus
    `include "acc_seq_lib.svh"

    // Environment and tests
    `include "acc_env.svh"
    `include "acc_tests.svh"
endpackage
