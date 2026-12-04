# Platform Designer component description for the concurrent accelerator
# (acc.sv): a LANES-neuron-parallel dense-layer engine with
#   s1             Avalon-MM slave, 11 x 32-bit registers (see acc.sv header)
#   data_master    Avalon-MM master, 16-bit, pipelined reads: inputs and biases
#                  in, activations out
#   weight_master  Avalon-MM master, LANES*16-bit, pipelined, read only: one
#                  lane-packed weight word per input
#
# Written by hand to replace the Component Editor output for the original
# single-master design. Re-open in the Component Editor if you change ports.

package require -exact qsys 16.1


#
# module acc
#
set_module_property DESCRIPTION "Q8.8 dense-layer accelerator, LANES neurons per cycle"
set_module_property NAME acc
set_module_property VERSION 2.0
set_module_property INTERNAL false
set_module_property OPAQUE_ADDRESS_MAP true
set_module_property GROUP System
set_module_property AUTHOR ""
set_module_property DISPLAY_NAME acc
set_module_property INSTANTIATE_IN_SYSTEM_MODULE true
set_module_property EDITABLE true
set_module_property REPORT_TO_TALKBACK false
set_module_property ALLOW_GREYBOX_GENERATION false
set_module_property REPORT_HIERARCHY false


#
# file sets
#
add_fileset QUARTUS_SYNTH QUARTUS_SYNTH "" ""
set_fileset_property QUARTUS_SYNTH TOP_LEVEL acc
set_fileset_property QUARTUS_SYNTH ENABLE_RELATIVE_INCLUDE_PATHS false
set_fileset_property QUARTUS_SYNTH ENABLE_FILE_OVERWRITE_MODE true
add_fileset_file acc.sv SYSTEM_VERILOG PATH acc.sv TOP_LEVEL_FILE

add_fileset SIM_VERILOG SIM_VERILOG "" ""
set_fileset_property SIM_VERILOG TOP_LEVEL acc
set_fileset_property SIM_VERILOG ENABLE_RELATIVE_INCLUDE_PATHS false
set_fileset_property SIM_VERILOG ENABLE_FILE_OVERWRITE_MODE true
add_fileset_file acc.sv SYSTEM_VERILOG PATH acc.sv


#
# parameters
#
add_parameter LANES INTEGER 16
set_parameter_property LANES DEFAULT_VALUE 16
set_parameter_property LANES DISPLAY_NAME "MAC lanes (neurons per cycle)"
set_parameter_property LANES DESCRIPTION "Output neurons computed in parallel. Sets the weight master width to LANES*16 bits."
set_parameter_property LANES ALLOWED_RANGES {8 16 32}
set_parameter_property LANES UNITS None
set_parameter_property LANES HDL_PARAMETER true
set_parameter_property LANES AFFECTS_ELABORATION true

add_parameter FIFO_DEPTH INTEGER 16
set_parameter_property FIFO_DEPTH DEFAULT_VALUE 16
set_parameter_property FIFO_DEPTH DISPLAY_NAME "Reads in flight per port"
set_parameter_property FIFO_DEPTH DESCRIPTION "Depth of the pairing FIFOs and the outstanding-read limit of each master. Must be at least the fabric read latency to sustain one MAC step per cycle."
set_parameter_property FIFO_DEPTH ALLOWED_RANGES {4 8 16 32}
set_parameter_property FIFO_DEPTH UNITS None
set_parameter_property FIFO_DEPTH HDL_PARAMETER true


#
# display items
#


#
# connection point clk
#
add_interface clk clock end
set_interface_property clk clockRate 0
set_interface_property clk ENABLED true
set_interface_property clk EXPORT_OF ""
set_interface_property clk PORT_NAME_MAP ""
set_interface_property clk CMSIS_SVD_VARIABLES ""
set_interface_property clk SVD_ADDRESS_GROUP ""

add_interface_port clk clk_clk clk Input 1


#
# connection point reset
#
add_interface reset reset end
set_interface_property reset associatedClock clk
set_interface_property reset synchronousEdges DEASSERT
set_interface_property reset ENABLED true
set_interface_property reset EXPORT_OF ""
set_interface_property reset PORT_NAME_MAP ""
set_interface_property reset CMSIS_SVD_VARIABLES ""
set_interface_property reset SVD_ADDRESS_GROUP ""

add_interface_port reset reset_reset reset Input 1


#
# connection point s1 (CPU register interface)
#
add_interface s1 avalon end
set_interface_property s1 addressUnits WORDS
set_interface_property s1 associatedClock clk
set_interface_property s1 associatedReset reset
set_interface_property s1 bitsPerSymbol 8
set_interface_property s1 burstOnBurstBoundariesOnly false
set_interface_property s1 burstcountUnits WORDS
set_interface_property s1 explicitAddressSpan 128
set_interface_property s1 holdTime 0
set_interface_property s1 linewrapBursts false
set_interface_property s1 maximumPendingReadTransactions 0
set_interface_property s1 maximumPendingWriteTransactions 0
set_interface_property s1 readLatency 0
set_interface_property s1 readWaitTime 1
set_interface_property s1 setupTime 0
set_interface_property s1 timingUnits Cycles
set_interface_property s1 writeWaitTime 0
set_interface_property s1 ENABLED true
set_interface_property s1 EXPORT_OF ""
set_interface_property s1 PORT_NAME_MAP ""
set_interface_property s1 CMSIS_SVD_VARIABLES ""
set_interface_property s1 SVD_ADDRESS_GROUP ""

add_interface_port s1 s1_address address Input 5
add_interface_port s1 s1_read read Input 1
add_interface_port s1 s1_readdata readdata Output 32
add_interface_port s1 s1_write write Input 1
add_interface_port s1 s1_writedata writedata Input 32
add_interface_port s1 s1_waitrequest waitrequest Output 1
add_interface_port s1 s1_byteenable byteenable Input 4
set_interface_assignment s1 embeddedsw.configuration.isFlash 0
set_interface_assignment s1 embeddedsw.configuration.isMemoryDevice 0
set_interface_assignment s1 embeddedsw.configuration.isNonVolatileStorage 0
set_interface_assignment s1 embeddedsw.configuration.isPrintableDevice 0


#
# connection point data_master (16-bit: inputs, biases, activations)
#
add_interface data_master avalon start
set_interface_property data_master addressUnits SYMBOLS
set_interface_property data_master associatedClock clk
set_interface_property data_master associatedReset reset
set_interface_property data_master bitsPerSymbol 8
set_interface_property data_master burstOnBurstBoundariesOnly false
set_interface_property data_master burstcountUnits WORDS
set_interface_property data_master doStreamReads false
set_interface_property data_master doStreamWrites false
set_interface_property data_master holdTime 0
set_interface_property data_master linewrapBursts false
set_interface_property data_master maximumPendingReadTransactions 0
set_interface_property data_master maximumPendingWriteTransactions 0
set_interface_property data_master readLatency 0
set_interface_property data_master readWaitTime 1
set_interface_property data_master setupTime 0
set_interface_property data_master timingUnits Cycles
set_interface_property data_master writeWaitTime 0
set_interface_property data_master ENABLED true
set_interface_property data_master EXPORT_OF ""
set_interface_property data_master PORT_NAME_MAP ""
set_interface_property data_master CMSIS_SVD_VARIABLES ""
set_interface_property data_master SVD_ADDRESS_GROUP ""

add_interface_port data_master data_master_address address Output 32
add_interface_port data_master data_master_read read Output 1
add_interface_port data_master data_master_readdata readdata Input 16
add_interface_port data_master data_master_write write Output 1
add_interface_port data_master data_master_writedata writedata Output 16
add_interface_port data_master data_master_waitrequest waitrequest Input 1
add_interface_port data_master data_master_byteenable byteenable Output 2
add_interface_port data_master data_master_readdatavalid readdatavalid Input 1


#
# connection point weight_master (LANES*16-bit, read only: lane-packed weights)
#
add_interface weight_master avalon start
set_interface_property weight_master addressUnits SYMBOLS
set_interface_property weight_master associatedClock clk
set_interface_property weight_master associatedReset reset
set_interface_property weight_master bitsPerSymbol 8
set_interface_property weight_master burstOnBurstBoundariesOnly false
set_interface_property weight_master burstcountUnits WORDS
set_interface_property weight_master doStreamReads false
set_interface_property weight_master doStreamWrites false
set_interface_property weight_master holdTime 0
set_interface_property weight_master linewrapBursts false
set_interface_property weight_master maximumPendingReadTransactions 0
set_interface_property weight_master maximumPendingWriteTransactions 0
set_interface_property weight_master readLatency 0
set_interface_property weight_master readWaitTime 1
set_interface_property weight_master setupTime 0
set_interface_property weight_master timingUnits Cycles
set_interface_property weight_master writeWaitTime 0
set_interface_property weight_master ENABLED true
set_interface_property weight_master EXPORT_OF ""
set_interface_property weight_master PORT_NAME_MAP ""
set_interface_property weight_master CMSIS_SVD_VARIABLES ""
set_interface_property weight_master SVD_ADDRESS_GROUP ""

add_interface_port weight_master weight_master_address address Output 32
add_interface_port weight_master weight_master_read read Output 1
add_interface_port weight_master weight_master_readdata readdata Input LANES*16
add_interface_port weight_master weight_master_waitrequest waitrequest Input 1
add_interface_port weight_master weight_master_readdatavalid readdatavalid Input 1
