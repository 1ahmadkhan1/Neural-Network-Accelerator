#!/usr/bin/env bash
# Compile the bench against one RTL version and run every test.
#
#   ./regress.sh legacy      accelerator.sv, the original
#   ./regress.sh refined     Accelerator_Refined/acc.sv, same datapath with the bugs fixed
#   ./regress.sh concurrent  System_Accelerated_Concurrent/acc.sv, 16 lanes
#   ./regress.sh <mode> acc_perf_test [+plusargs...]   run a single test
#
# Prints one line per test and exits non-zero if any test failed.
# On legacy, acc_overflow_test, acc_rerun_test and acc_latch_test are
# expected to FAIL: they were written to prove those bugs exist.

set -u
cd "$(dirname "$0")"

QUESTA=${QUESTA:-/c/altera/25.1std/questa_fse}
export PATH="$QUESTA/win64:$PATH"
UVM_SRC="$QUESTA/verilog_src/uvm-1.2/src"

mode=${1:-concurrent}
shift || true

# SEQUENTIAL_DUT covers both one-neuron-at-a-time designs (single 32-bit
# master, row-major weights, same FSM); LEGACY_DUT and REFINED_DUT then
# pick which register interface the bench expects.
case "$mode" in
    legacy)
        rtl=../../accelerator.sv
        defines="+define+SEQUENTIAL_DUT +define+LEGACY_DUT"
        ;;
    refined)
        rtl=../../Accelerator_Refined/acc.sv
        defines="+define+SEQUENTIAL_DUT +define+REFINED_DUT"
        ;;
    concurrent)
        rtl=../../System_Accelerated_Concurrent/acc.sv
        defines=""
        ;;
    *)
        echo "unknown mode '$mode' (legacy | refined | concurrent)" >&2
        exit 2
        ;;
esac

all_tests="acc_smoke_test acc_random_test acc_relu_test acc_saturate_test acc_edge_test \
           acc_reset_test acc_group_test acc_stress_test acc_perf_test \
           acc_overflow_test acc_rerun_test acc_latch_test"
tests=${1:-$all_tests}
shift || true
extra="$*"

echo "== compiling bench against $rtl"
vlib work > /dev/null 2>&1
vmap mtiUvm "$QUESTA/uvm-1.2" > /dev/null
vlog -sv $defines ../avalon_mm_slave_if.sv ../avalon_mm_master_if.sv acc_fsm_probe_if.sv "$rtl" > compile_rtl.log 2>&1 \
    || { grep -E "^\*\* Error" compile_rtl.log; echo "RTL compile failed (compile_rtl.log)"; exit 1; }
vlog -sv +incdir+"$UVM_SRC" -L mtiUvm $defines acc_pkg.sv acc_tb_top.sv > compile_tb.log 2>&1 \
    || { grep -E "^\*\* Error" compile_tb.log; echo "bench compile failed (compile_tb.log)"; exit 1; }

failed=0
for t in $tests; do
    log="$t.log"
    vsim -c -L mtiUvm acc_tb_top +UVM_TESTNAME="$t" $extra -do "run -all; quit -f" > "$log" 2>&1
    errors=$(grep -E "^# UVM_ERROR :" "$log" | awk '{print $4}')
    fatals=$(grep -E "^# UVM_FATAL :" "$log" | awk '{print $4}')
    if grep -q "TEST PASSED" "$log"; then
        printf "  %-20s PASS\n" "$t"
    else
        printf "  %-20s FAIL  (%s errors, %s fatals, see %s)\n" "$t" "${errors:-?}" "${fatals:-?}" "$log"
        failed=$((failed + 1))
    fi
    # acc_perf_test prints its cycle table into the log; echo it here
    grep -E "UVM_INFO.*\[PERF\]" "$log" | sed -E 's/^# UVM_INFO [^@]*@ [0-9]+: [^ ]+ \[PERF\] //' | grep -vE "^-+$"
done

echo "== $failed test(s) failed"
exit $failed
