# Accelerator UVM Testbench

UVM verification environment for the neural-network layer accelerator.
The RTL is compiled **unmodified**: the FSM is observed through a
hierarchical probe in `acc_tb_top.sv`, so no debug ports are added.

The same bench drives three RTL versions, selected at compile time by
`regress.sh`:

| Mode         | RTL                                        | Notes |
|--------------|--------------------------------------------|-------|
| `legacy`     | `accelerator.sv` (repo root)               | original design: one 32-bit master, one MAC, one read in flight; outputs overwrite the biases, no readback, no counters; row-major weights |
| `refined`    | `Accelerator_Refined/acc.sv`               | same datapath and FSM as legacy, with bugs #2-#4 fixed: `output_base`, latched configuration, full register readback, `{busy, done}` status, `busy_cycles` / `read_wait_cycles`, 48-bit rounding path |
| `concurrent` | `System_Accelerated_Concurrent/acc.sv`     | 16-lane neuron-parallel engine with the refined register interface: 16-bit data master + 256-bit weight master, pipelined reads paired through FIFOs, lane-packed weights, plus a `lanes` register |

Two questions decide everything version-specific, and `acc_defs.svh` keeps
them apart: `sequential_rtl()` (one port, row-major weights, the 13-state
FSM: legacy and refined) and `legacy_rtl()` (the original register
interface: legacy only).

## Structure

```
acc_tb_top.sv          top module: clock/reset, DUT, interfaces, run_test()
acc_pkg.sv             package that includes everything below
acc_defs.svh           mode switch, register map, both FSM state sets, weight layout helpers
acc_fsm_probe_if.sv    passive probe of the internal FSM state + test reset

acc_csr_item.svh       CSR read/write transaction
acc_mem_item.svh       memory-port transaction (observed commands)
acc_mem_model.svh      shared byte-addressable memory image
acc_layer_job.svh      constrained-random "compute a layer" stimulus

acc_csr_driver.svh     drives s1 port with the cpu_write/cpu_read timing
acc_csr_monitor.svh    observes all CSR traffic
acc_csr_agent.svh      driver + sequencer + monitor

acc_mem_responder.svh  reactive Avalon-MM slave (latency + waitrequest knobs)
acc_mem_monitor.svh    observes all master-port commands
acc_mem_agent.svh      responder + monitor

acc_scoreboard.svh     golden Q8.8 model, checks every read address and output write
acc_fsm_checker.svh    legal-transition checking + state/transition coverage
acc_seq_lib.svh        sequence library (smoke/random/relu/saturate/edge/reset/group/perf/overflow/rerun/latch)
acc_env.svh            environment
acc_tests.svh          test library
regress.sh             compile against one RTL version and run every test
```

Note: the Questa Starter license has no `svverification` feature, so
randomization is procedural (`$urandom_range` honoring the same constraints)
and coverage is counter-based instead of covergroups.

## Running

From this directory (`testbenching/uvm`), in Git Bash:

```
./regress.sh concurrent                      # all tests against the concurrent RTL
./regress.sh refined                         # all tests against the refined RTL
./regress.sh legacy                          # all tests against the original RTL
./regress.sh concurrent acc_perf_test +perf_latency=4    # one test, extra plusargs
```

The script compiles, runs every test, prints PASS/FAIL per test plus the
performance table, writes `<test>.log`, and exits with the number of failed
tests. By hand, the equivalent for the concurrent RTL is:

```
vlib work
vmap mtiUvm C:/altera/25.1std/questa_fse/uvm-1.2
vlog -sv ../avalon_mm_slave_if.sv ../avalon_mm_master_if.sv acc_fsm_probe_if.sv ../../System_Accelerated_Concurrent/acc.sv
vlog -sv +incdir+C:/altera/25.1std/questa_fse/verilog_src/uvm-1.2/src -L mtiUvm acc_pkg.sv acc_tb_top.sv
vsim -L mtiUvm acc_tb_top +UVM_TESTNAME=acc_random_test -do "run -all"
```

For the other two, compile their RTL instead and add the defines to both
vlog lines: `+define+SEQUENTIAL_DUT +define+LEGACY_DUT` with
`../../accelerator.sv`, or `+define+SEQUENTIAL_DUT +define+REFINED_DUT` with
`../../Accelerator_Refined/acc.sv`.

## Tests

| Test               | What it verifies                                              | legacy | refined | concurrent |
|--------------------|---------------------------------------------------------------|--------|---------|------------|
| acc_smoke_test     | The directed scenario from accelerator_tb.sv (24.0 / 13.0)    | PASS   | PASS    | PASS |
| acc_random_test    | 20 random jobs, read latency 1-4 cycles                       | PASS   | PASS    | PASS |
| acc_relu_test      | Negative accumulations get clamped to 0                       | PASS   | PASS    | PASS |
| acc_saturate_test  | Overflow saturates to +32767 / -32768                         | PASS   | PASS    | PASS |
| acc_edge_test      | 1x1 layer, input_size==0, output_size==0                      | PASS   | PASS    | PASS |
| acc_reset_test     | Mid-computation reset returns FSM to idle_st, then recovers   | PASS   | PASS    | PASS |
| acc_group_test     | Layers of 16, 17, 32, 33 and 40 neurons (the concurrent group loop), latency 1-3 | PASS | PASS | PASS |
| acc_stress_test    | Random waitrequest back-pressure (30%) + latency 1-4, on every port | PASS (was FAIL before fix #1) | PASS | PASS |
| acc_perf_test      | Cycle-exact yardstick: the real 784->16->16->10 network       | 78,102 cycles | 78,102 cycles | **936 cycles** |
| acc_overflow_test  | Rounding stage with >= 512 max-magnitude products             | FAIL - bug #2 | PASS | PASS |
| acc_rerun_test     | Same layer run twice on the same memory gives the same result | FAIL - bug #3 | PASS | PASS |
| acc_latch_test     | Registers rewritten mid-job do not affect the running job     | FAIL - bug #4 | PASS | PASS |

The refined column is the point of that design: the three bugs are gone and
the cycle count is unchanged, so the fixes cost nothing in speed.

In `refined` and `concurrent` mode every test also checks, on every job,
that all seven configuration registers read back what was written, that the
status register shows exactly one of busy/done while a job runs, and that
`busy_cycles` equals the bench's own start-to-done measurement. The
concurrent design's two memory ports are checked as two independent
in-order streams (each port's reads must come in exactly the golden order;
the ports may interleave freely). Each responder flags any read accepted
beyond the DUT's outstanding-read limit: 1 for the sequential designs,
`FIFO_DEPTH` = 16 per port for the concurrent one.

## Performance yardstick (acc_perf_test)

Measures the exact number of clock cycles from the posedge that samples
`start` to the posedge on which `done` rises, for each layer of the real
network, at the real `basics.qsys` addresses. Memory is ideal by default
(1-cycle reads, no waitrequest); `+perf_latency=N` models a slower fabric and
`+perf_budget=N` fails the test if the total exceeds N cycles.

| Layer (MACs)        | legacy, latency 1 | legacy, latency 4 | concurrent, latency 1 | concurrent, latency 4 | concurrent, latency 8 |
|---------------------|------:|------:|----:|----:|----:|
| 1 (784 x 16 = 12,544) | 75,394 | 150,706 | 828 | 831 | 835 |
| 2 (16 x 16 = 256)     |  1,666 |   3,250 |  60 |  63 |  67 |
| 3 (16 x 10 = 160)     |  1,042 |   2,032 |  48 |  51 |  55 |
| **total (12,960)**    | **78,102** | **155,988** | **936** | **945** | **957** |
| cycles per MAC        | 6.03 | 12.04 | 0.072 | 0.073 | 0.074 |
| per inference @ 50 MHz | 1.56 ms | 3.12 ms | 18.7 us | 18.9 us | 19.1 us |
| read-wait (DUT counter) | - | - | 2.5 % | 2.9 % | 3.4 % |

The original design pays two cycles per MAC for every cycle of read latency
because its two reads per MAC are issued one after the other and each waits
for its data. The concurrent design keeps up to `FIFO_DEPTH` reads in flight
on each port, so latency only adds a few cycles of fill per layer: **83x
faster at latency 1 and 165x at latency 4**, and within 15 % of the 810-cycle
bound set by one weight word per cycle. The 44-cycle per-group overhead is
the 16 bias reads issued ahead of the inputs on the data port, the 16
activation writes, and pipeline fill/drain.

`read_wait_cycles / busy_cycles` (register 9 / register 8) is the fraction of
streaming cycles in which no MAC step could fire, so on the board one
register read gives the real fabric overhead.

The refined design has the same FSM as legacy, so its cycle counts are the
legacy columns; the difference is that it reports them itself through
registers 8 and 9.

Note on the memory model: the responder answers every read `latency` cycles
after it was accepted, in order, one per cycle - a pipelined slave. Its
first version only counted down the latency of the oldest read, which is
indistinguishable for a DUT with one read in flight but throttles a
pipelined master to one read per `latency` cycles; that made the concurrent
RTL look 4x slower at latency 4 until the model was corrected.

Note on the golden model: `out_t` in the scoreboard is a `longint`. It used
to be an `int`, which mirrored the RTL's 32-bit truncation (bug #2 below)
and made the overflow undetectable.

## Hardware results

The original and concurrent designs were compiled with Quartus Prime Lite
18.1 for the DE1-SoC (5CSEMA5F31C6) with the same SDC. Full table and the
critical-path analysis in `System_Accelerated_Concurrent/README.md`;
summaries in `System_Accelerated_Concurrent/results/`. The refined design
has only been simulated.

| | original | concurrent |
|---|--:|--:|
| Fmax on CLOCK_50 | 85.57 MHz | 74.63 MHz |
| ALMs / DSPs / M10Ks | 2,170 / 4 / 108 | 4,134 / 16 / 122 |
| cycles per inference (this bench, ideal memory) | 78,102 | 936 |
| time per inference at 50 MHz | 1.56 ms | 18.7 us |

## RTL issue #1, found by acc_stress_test (fixed in accelerator.sv)

In `read_1_st`, `read_2_st` and `read_3_st` the "keep request alive" logic is:

```systemverilog
if (acc_master_waitrequest) begin
    acc_master_read <= 1'b1;   // keep request alive
end else begin
    acc_master_read <= 1'b0;   // request accepted, now wait for data
end
```

Once a read has been **accepted** (waitrequest low for one cycle) the FSM
stays in the same state waiting for `readdatavalid` with `read` deasserted.
If the slave asserts `waitrequest` during that waiting window (the
Avalon-MM spec allows it at any time, and the Platform Designer fabric does
it under arbitration with the Nios II), this branch re-asserts
`acc_master_read` and issues a **duplicate read request**. The extra response
then permanently desynchronizes the request/response pairing and every value
after it is wrong.

The bench never sees this with an ideal memory (waitrequest tied low), which
is why `accelerator_tb.sv` and all other tests pass. The fix, now applied in
all three read states, is to only hold the request while it is still being
presented:

```systemverilog
if (acc_master_read && acc_master_waitrequest) begin
    acc_master_read <= 1'b1;   // keep request alive
end else begin
    acc_master_read <= 1'b0;   // request accepted, now wait for data
end
```

## RTL issue #2, found by acc_overflow_test (fixed in refined and concurrent)

`done_inn_st` shifts the 64-bit `accumulation` into the 32-bit `output_temp`
before `saturate_st` compares it against the Q8.8 rails. Once
`|accumulation| >= 2^39` (512 or more products of -128.0 x -128.0), the
shifted value exceeds 2^31, wraps, and the saturation picks the wrong rail:
784 max-magnitude products give `-32768` where `+32767` is correct, and vice
versa on the negative path. 511 products is the largest count that fits.
Adversarial for a trained network, but the real layer-1 size (784) is inside
the failing range.

## RTL issue #3, found by acc_rerun_test (fixed in refined and concurrent)

Each output is written back over its own bias (`output_address` is captured
from the bias read in `read_1_st`). After one job the bias vector is gone, so
running the same layer again uses the previous activations as biases and
produces different outputs. The system is effectively single-shot: a second
inference needs the bias memories re-initialised. The refined RTL adds an
`output_base` register (reg 7) and writes activations there.

## RTL issue #4, found by acc_latch_test (fixed in refined and concurrent)

The FSM reads `input_size`, `output_size` and the base registers live, so a
CSR write during a job changes the job: the test overwrites `input_base`
mid-run and the very next input read comes from the new address. The
refined RTL latches all configuration when it samples `start`.

## Refined and concurrent register map

| Reg | Name               | Access | Notes |
|-----|--------------------|--------|-------|
| 0   | start              | R/W    | bit 0 start (level); reads back `{busy, done}` in bits [1:0] |
| 1   | input_base         | R/W    | |
| 2   | weights_base       | R/W    | refined: row-major, one row per neuron; concurrent: lane-packed, 32-byte aligned (below) |
| 3   | bias_base          | R/W    | |
| 4   | input_size         | R/W    | |
| 5   | output_size        | R/W    | |
| 6   | relu_enable        | R/W    | bit 0 |
| 7   | output_base        | R/W    | new: where activations are written |
| 8   | busy_cycles        | R      | new: cycles from the start posedge to the done posedge, last job |
| 9   | read_wait_cycles   | R      | new: of those, streaming cycles in which no MAC step could fire |
| 10  | lanes              | R      | concurrent only: neurons computed per cycle (16) |

Registers 1-7 are latched when start is sampled. With the refined RTL the
original Nios II driver works unchanged once it also sets reg 7 (to the bias
address it keeps today's behaviour; to a separate buffer it fixes bug #3).
The concurrent RTL also needs the lane-packed weights, so it has its own
driver in `System_Accelerated_Concurrent/software`.

## Concurrent RTL weight layout

Weights are stored transposed and lane-packed so that one 256-bit read
returns the weights of all 16 neurons of a group for one input:

```
word k = g * input_size + j          g = neuron group (n / 16), j = input index
byte address = weights_base + k * 32
bits [16*l +: 16] = w[g*16 + l][j]   l = lane (n % 16), Q8.8
```

`weights_base` must be 32-byte aligned. Lanes past `output_size` in the
last group are ignored (their accumulators are never written out). For the
784/16/16/10 network W1 and W2 keep their byte size; W3 grows from 320 to
512 bytes (10 real lanes, 6 padding). `weight_addr()` / `weight_bytes()` in
`acc_defs.svh` are the single source of truth for both layouts.
