# Accelerator_Refined

The original sequential accelerator with the bugs the UVM bench found fixed.
Same datapath, same FSM, same **78,102 cycles** per inference. It has the
same ports and module name as `System_Accelerated/acc.sv`, so it can replace
that file without touching the Platform Designer system; the software then
also has to write `output_base` (reg 7).

| Change | Why |
| --- | --- |
| `output_base` register (reg 7) | The original wrote each output over its own bias, so a layer could only be run once before the bias memories had to be reloaded (bug #3) |
| Configuration latched when `start` is sampled | The original read its registers live, so a CPU write during a job changed the job (bug #4) |
| 48-bit accumulate and rounding path | The original truncated to 32 bits before saturating, which wraps and picks the wrong rail past 511 max-magnitude products; the real layer 1 has 784 (bug #2) |
| Every register reads back; reg 0 reads `{busy, done}` | The original returned `done` at every address, so software could not check what it had written |
| `busy_cycles` (reg 8) and `read_wait_cycles` (reg 9) | The board can report its own cycle counts instead of needing a timer around every call |
| Address pointers that step by 2 | The original computed `weights_base + (neuron_i * input_size + input_j) * 2` every read, a 32x32 multiply in the address path; the data is sequential, so adding 2 is enough |

## Verification

Simulation only, so far:

```
cd ../testbenching/uvm
./regress.sh refined
```

All 12 tests pass, including the three that fail on the original
(`acc_overflow_test`, `acc_rerun_test`, `acc_latch_test`). It has not been
synthesized or run on the board yet.
