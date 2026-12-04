#!/usr/bin/env bash
# Regenerate the Platform Designer system, run the full Quartus compile and
# print the numbers that matter: Fmax of the 50 MHz clock, worst setup slack,
# and the resource usage of the accelerator, the interconnect and the whole
# design. Run from this directory in Git Bash:
#
#   ./build_and_report.sh            # generate + compile + report
#   ./build_and_report.sh report     # report only, from the last compile
#
# Quartus Prime Lite 18.1 is assumed at C:\intelFPGA_lite\18.1 (override with
# QUARTUS_ROOTDIR).

set -u
cd "$(dirname "$0")"

QUARTUS=${QUARTUS_ROOTDIR:-/c/intelFPGA_lite/18.1/quartus}
export PATH="$QUARTUS/bin64:$QUARTUS/sopc_builder/bin:$PATH"

if [ "${1:-}" != "report" ]; then
    echo "== generating basics.qsys"
    qsys-generate basics.qsys --synthesis=VERILOG --output-directory=basics > generate.log 2>&1 \
        || { grep -E "Error" generate.log | head; echo "generation failed (generate.log)"; exit 1; }
    echo "== compiling (this takes a while)"
    quartus_sh --flow compile accelerator > compile.log 2>&1 \
        || { grep -E "^Error" compile.log | head; echo "compile failed (compile.log)"; exit 1; }
fi

fit=output_files/accelerator.fit.rpt
sta=output_files/accelerator.sta.rpt
map=output_files/accelerator.map.rpt
[ -f "$fit" ] || { echo "no fit report"; exit 1; }

echo
echo "== device / fit summary"
grep -E "^(Device|Logic utilization|Total registers|Total block memory bits|Total RAM Blocks|Total DSP Blocks)" output_files/accelerator.fit.summary

echo
echo "== timing (slow 1100mV 85C model)"
# Fmax table: first data row after the header
awk '/; Fmax Summary/{f=1} f && /MHz/ {print "  " $0} f && /^$/ {exit}' "$sta" | head -4
awk '/Slow 1100mV 85C Model Setup Summary/{f=1} f && /^; [A-Za-z_0-9]+ +; +-?[0-9.]+ +;/ {print "  setup slack " $0} f && /^$/ {exit}' "$sta" | head -3
awk '/Unconstrained Paths Summary/{f=1} f && /Unconstrained Clocks/ {print "  " $0; exit}' "$sta"

echo
echo "== resource usage by block (ALMs needed | registers | M10Ks | DSPs)"
awk -F';' '/Fitter Resource Utilization by Entity/{f=1}
     f && ($2 ~ /\|accelerator *$/ || $2 ~ /\|acc:acc_0\| *$/ || $2 ~ /\|acc_fifo:(x|w)_fifo\| *$/ || $2 ~ /mm_interconnect_0\| *$/ || $2 ~ /nios2_cpu:nios2_cpu\| *$/) {
        gsub(/^ +| +$/, "", $2); gsub(/ +/, " ", $3); gsub(/ +/, " ", $9); gsub(/ +/, " ", $12); gsub(/ +/, " ", $13);
        printf "  %-50s %14s | %10s | %5s | %4s\n", $2, $3, $9, $12, $13 }' "$fit"

echo
echo "== multipliers inferred in acc (from synthesis)"
grep -E "Fixed Point (Signed|Unsigned|Mixed Sign) Multiplier" "$map" | sed 's/^/  /'
