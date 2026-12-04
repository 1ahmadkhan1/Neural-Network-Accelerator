# Rewire basics.qsys for the concurrent accelerator. Run from this directory:
#
#   qsys-script --script=update_system.tcl --system-file=basics.qsys
#
# What it changes (everything else in the system is left as it was):
#   * w1 / w2 / w3   -> 256-bit ROMs holding the lane-packed weights from
#                       weights_biases/lanes/*.mif (w3 grows to 16 words to
#                       pad its 10 neurons to a full group of 16 lanes)
#   * act            -> new 256-byte on-chip RAM for the activations: h1 at
#                       +0x00, h2 at +0x40, logits at +0x80 (the accelerator's
#                       output_base, so the biases are never overwritten)
#   * timer_0        -> new 32-bit interval timer; the benchmark reads its
#                       registers directly as a cycle counter (no HAL driver)
#   * acc_0          -> the single acc_master is gone; data_master connects to
#                       input_layer, b1, b2, b3 and act, weight_master to the
#                       three weight ROMs
#   * nios2_cpu      -> gains act.s1 and timer_0.s1; loses w1/w2/w3 (they are
#                       MIF-initialised ROMs the CPU never accesses, and each
#                       connection to a 256-bit slave would cost a width adapter)
#
# Address map additions: acc_0.s1 0x10100-0x1017F (11 registers, 128-byte span),
# timer_0 0x10180-0x1019F, act 0x12000-0x120FF. Everything else keeps its address.

package require -exact qsys 18.1

set here [pwd]
set repo [file dirname $here]
set mifs [file join $repo weights_biases lanes]

load_system [file join $here basics.qsys]

# ---- weight ROMs: 256-bit lane-packed words ----
foreach {inst words} {w1 784 w2 16 w3 16} {
    set_instance_parameter_value $inst dataWidth 256
    set_instance_parameter_value $inst memorySize [expr {$words * 32}]
    set_instance_parameter_value $inst initializationFileName [file join $mifs $inst.mif]
}

# ---- activation buffer ----
add_instance act altera_avalon_onchip_memory2 18.1
set_instance_parameter_value act dataWidth 16
set_instance_parameter_value act memorySize 256
set_instance_parameter_value act initMemContent false
set_instance_parameter_value act writable true
set_instance_parameter_value act dualPort false
add_connection clk_0.clk       act.clk1
add_connection clk_0.clk_reset act.reset1

# ---- timestamp timer ----
add_instance timer_0 altera_avalon_timer 18.1
set_instance_parameter_value timer_0 counterSize 32
set_instance_parameter_value timer_0 alwaysRun false
set_instance_parameter_value timer_0 fixedPeriod false
set_instance_parameter_value timer_0 snapshot true
set_instance_parameter_value timer_0 timeoutPulseOutput false
add_connection clk_0.clk       timer_0.clk
add_connection clk_0.clk_reset timer_0.reset
add_connection nios2_cpu.data_master timer_0.s1
set_connection_parameter_value nios2_cpu.data_master/timer_0.s1 baseAddress 0x00010180
add_connection nios2_cpu.irq timer_0.irq
set_connection_parameter_value nios2_cpu.irq/timer_0.irq irqNumber 1

# ---- accelerator masters ----
# The component's old acc_master interface no longer exists, so any
# connection still naming it is stale. Platform Designer may already have
# dropped them on load; remove whatever is left.
foreach c [get_connections] {
    if {[string match "acc_0.acc_master/*" $c]} {
        catch {remove_connection $c}
    }
}
set_instance_parameter_value acc_0 LANES 16
set_instance_parameter_value acc_0 FIFO_DEPTH 16

foreach {slave base} {input_layer.s1 0x00011000 b1.s1 0x00010080 b2.s1 0x00010060 b3.s1 0x00010040 act.s1 0x00012000} {
    add_connection acc_0.data_master $slave
    set_connection_parameter_value acc_0.data_master/$slave baseAddress $base
}
foreach {slave base} {w1.s1 0x00018000 w2.s1 0x00010200 w3.s1 0x00010400} {
    add_connection acc_0.weight_master $slave
    set_connection_parameter_value acc_0.weight_master/$slave baseAddress $base
}

# ---- CPU: reads the activations, never the weight ROMs ----
add_connection nios2_cpu.data_master act.s1
set_connection_parameter_value nios2_cpu.data_master/act.s1 baseAddress 0x00012000
foreach slave {w1.s1 w2.s1 w3.s1} {
    catch {remove_connection nios2_cpu.data_master/$slave}
}

save_system [file join $here basics.qsys]
