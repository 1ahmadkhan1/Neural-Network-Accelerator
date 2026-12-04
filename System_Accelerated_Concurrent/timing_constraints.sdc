# Timing constraints for the accelerator project (DE1-SoC, 5CSEMA5F31C6).
# accelerator.qsf already names this file; it was missing, so the 50 MHz
# system clock had never been constrained and every Fmax figure was unknown.

# Board oscillator into the Platform Designer system
create_clock -name CLOCK_50 -period 20.000 [get_ports {CLOCK_50}]

# The Nios II debug module brings its own JTAG clock constraints
# (basics/synthesis/submodules/basics_nios2_cpu_cpu.sdc)

derive_pll_clocks
derive_clock_uncertainty

# Human-speed board I/O: switches, push buttons, LEDs and the 7-segment
# display are not synchronous to anything and must not limit the core
set_false_path -from [get_ports {SW[*] KEY[*]}]
set_false_path -to   [get_ports {LEDR[*] HEX0[*]}]
