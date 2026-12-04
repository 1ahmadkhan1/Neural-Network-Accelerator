# System_Accelerated_Concurrent

The DE1-SoC (Cyclone V 5CSEMA5F31C6) system with the **16-lane concurrent
accelerator**. Started as a byte-for-byte copy of `System_Accelerated` and
differs from it in exactly the files listed below. Verification lives in
`../testbenching/uvm` (`./regress.sh concurrent`), which is where every
cycle count quoted here comes from.

## What is different from System_Accelerated

| File | Change |
|------|--------|
| `acc.sv` | The accelerator. 16 MAC lanes, a 16-bit data master and a 256-bit weight master with pipelined reads paired through FIFOs; `output_base`, latched configuration, register readback, `{busy, done}` status, cycle counters. Register map and weight layout are documented in the file header. |
| `accelerator_hw.tcl` | Platform Designer component description for the new ports and the `LANES` / `FIFO_DEPTH` parameters. |
| `update_system.tcl` | `qsys-script` that rewires `basics.qsys`: weight ROMs to 256-bit lane-packed words, a new `act` activation buffer, a new `timer_0`, the two accelerator masters, and drops the CPU's connections to the weight ROMs. Already applied; kept so the change is reproducible. |
| `basics.qsys` | The result of the script (`../System_Accelerated/basics.qsys` is what it started from). |
| `timing_constraints.sdc` | `accelerator.qsf` always named this file but it did not exist, so the 50 MHz clock was never constrained. Now it is. |
| `accelerator.qsf` | `AUTO_RAM_RECOGNITION` / `AUTO_ROM_RECOGNITION` turned **on** (the template had them off, which forces every inferred memory - the accelerator's FIFOs and the fabric's response FIFOs - into flip-flops). |
| `software/Accelerated_Inference/hello_world_small.c` | Driver for the new register map plus a cycle-accurate benchmark (timer around 100 inferences, the accelerator's own counters, CPU overhead, repeatability check). |
| `../weights_biases/lanes/w{1,2,3}.mif` | Lane-packed weight images, generated and cross-checked against the originals by `../training/convert_data_q88_lanes.py`. |

## Memory map (from Platform Designer)

| Slave | Base | Size | Notes |
|-------|------|------|-------|
| onchip_memory | 0x00000 | 64 KB | Nios II program / data |
| jtag_uart, sysid, leds, switches, sev_seg | 0x10000 - 0x1003F | | unchanged |
| b3 / b2 / b1 | 0x10040 / 0x10060 / 0x10080 | 32 B each | biases, 16-bit, MIF-initialised, **no longer overwritten** |
| acc_0.s1 | 0x10100 | 128 B | 11 registers |
| timer_0 | 0x10180 | 32 B | new, free-running cycle counter for the benchmark |
| w2 / w3 | 0x10200 / 0x10400 | 512 B each | 256-bit ROMs, lane packed (w3: 10 real lanes + 6 padding) |
| input_layer | 0x11000 | 1568 B | 784 x Q8.8 image, 16-bit |
| act | 0x12000 | 256 B | new: h1 at +0x00, h2 at +0x40, logits at +0x80 |
| w1 | 0x18000 | 25088 B | 256-bit ROM, 784 words |

Accelerator data master -> input_layer, b1, b2, b3, act (all 16-bit: no width
adapters). Weight master -> w1, w2, w3 (256-bit: no adapters). The CPU keeps
everything it had except w1/w2/w3, and gains act and timer_0.

## Rebuilding from scratch

All commands from this directory with Quartus Prime Lite 18.1 on the path
(`C:\intelFPGA_lite\18.1\quartus\bin64` and `...\quartus\sopc_builder\bin`).

```
# 1. lane-packed weight MIFs (only if the trained weights changed)
python ..\training\convert_data_q88_lanes.py

# 2. (only if starting again from System_Accelerated's basics.qsys)
qsys-script --script=update_system.tcl --system-file=basics.qsys

# 3. generate the system, then compile
qsys-generate basics.qsys --synthesis=VERILOG --output-directory=basics
quartus_sh --flow compile accelerator
```

Or open `accelerator.qpf` in Quartus, generate `basics.qsys` in Platform
Designer, and Start Compilation. Program `output_files/accelerator.sof`.

## Software

The Nios II project needs a BSP generated from **this** directory's
`basics.sopcinfo` (the copied `software/Accelerated_Inference_bsp/settings.bsp`
still points at `..\..\basics.sopcinfo`, which is correct relative to the
copy, but its `BspGeneratedLocation` names the old folder). In the Nios II
SBT for Eclipse, use a fresh workspace, create the BSP from this
`basics.sopcinfo`, and either create the application from
`hello_world_small.c` or import the existing project. No BSP settings need
changing: the benchmark drives `timer_0` through its registers directly and
does not use the HAL timestamp driver.

The program prints the logits and the prediction, then times 100 complete
inferences and reports:

* per layer, the accelerator's own `busy_cycles` and read-wait percentage
* end-to-end cycles per inference from the timer (min / avg / max),
  including the CPU's register writes and polling
* the CPU overhead (end-to-end minus accelerator busy)
* whether the logits after 100 runs still equal the first run's (they must:
  the biases are no longer overwritten)

## Expected numbers

From the UVM yardstick with ideal 1-cycle memory (`acc_perf_test`): 828 +
60 + 48 = **936 cycles** per inference for the accelerator alone (18.7 us at
50 MHz), against 78,102 for the original design. With 4- or 8-cycle memory
latency: 945 / 957. On the board the fabric adds its own latency and the
Merlin traffic limiter on the data master inserts a short bubble whenever
the port switches slave (biases -> inputs), so a few tens of cycles more per
layer is normal; `read_wait_cycles / busy_cycles` shows exactly how much.
The CPU side (seven register writes, a poll loop and three handoffs per
inference, on a Nios II/e) will be a comparable number of cycles again -
that is the next thing to remove (fuse the three layers in hardware).

## Synthesis results (Quartus Prime Lite 18.1, slow 1100mV 85C model)

`./build_and_report.sh report` prints these from the last compile; the
summaries of the runs below are kept in `results/`.

| | original `System_Accelerated` (+ the same SDC) | this design, FIFOs in flip-flops | **this design** |
|---|--:|--:|--:|
| Fmax on CLOCK_50 | 85.57 MHz | 69.57 MHz | **74.63 MHz** (6.6 ns setup slack at 50 MHz) |
| ALMs, whole design | 2,170 (7 %) | 7,519 (23 %) | **4,134 (13 %)** |
| registers | 2,145 | 9,685 | 4,660 |
| DSP blocks | 4 | 16 | **16** (one 16x16 per lane) |
| M10K blocks | 108 | 114 | 122 (+8 for the pairing FIFOs) |
| `acc_0` ALMs / registers | 477 / 481 | 5,658 / 7,901 | **2,332 / 2,907** |
| `mm_interconnect_0` ALMs | 918 | 726 | 742 |
| cycles per inference (UVM, ideal memory) | 78,102 | 936 | **936** |
| time per inference at 50 MHz | 1.56 ms | 18.7 us | **18.7 us** |
| time per inference at each design's own Fmax | 913 us | 13.5 us | **12.5 us** |

The middle column is the first compile of this design, before
`AUTO_RAM_RECOGNITION` was turned on in the qsf: the 16 x 256-bit weight
FIFO alone was 3,357 ALMs and 4,981 flip-flops. With inference on it is 240
ALMs and 7 M10Ks, and the whole accelerator is 4.9x the original's logic for
16x the MACs.

Critical path (`results/crit_paths.txt`): every one of the six worst paths
runs from the fabric's response FIFO (`b1_s1_agent_rsp_fifo`, whose read
data is combinational) into the bias-initialisation write of an accumulator.
Registering the two masters' response signals at the accelerator boundary
would remove it at the cost of one cycle of latency that the FIFOs absorb -
that is the first change to make for a 100 MHz build.
