#!/usr/bin/env bash
# Linux port of the component checks in verify.ps1, compare.ps1 and
# verify_integration.py: simulations, formal jobs, and deliberately broken
# copies of the RTL that must be rejected. Expects iverilog, vvp, yosys and
# sby (OSS CAD Suite 2026-10-29) on PATH. Run from the repository root.
# The firmware-level SoC run (scripts/soc.py) is not included here because it
# also needs the RISC-V compiler.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUT="$ROOT/build/linux"
cd "$ROOT"
rm -rf "$OUT"
mkdir -p "$OUT"
pass=0

ok() { echo "PASS $1"; pass=$((pass + 1)); }
die() { echo "FAIL $1" >&2; exit 1; }

# Simulate: name, top, extra vvp args (space separated, may be empty), sources...
simulate() {
    local name=$1 top=$2 args=$3; shift 3
    local dir="$OUT/sim/$name"
    mkdir -p "$dir"
    iverilog -g2012 -s "$top" -o "$dir/sim.out" "$@" > "$dir/compile.log" 2>&1 \
        || { cat "$dir/compile.log"; die "compile $name"; }
    # shellcheck disable=SC2086
    (cd "$dir" && vvp sim.out $args) > "$dir/run.log" 2>&1 \
        || { tail -20 "$dir/run.log"; die "simulate $name"; }
    grep -q '^PASS' "$dir/run.log" || { tail -20 "$dir/run.log"; die "no PASS line in $name"; }
    ok "simulation $name: $(grep '^PASS' "$dir/run.log" | head -1)"
}

# Formal: name, directory to run in, sby file (relative to that directory), task.
prove() {
    local name=$1 dir=$2 sby=$3 task=$4 dest="$OUT/formal/$1"
    mkdir -p "$OUT/formal"
    (cd "$dir" && sby -f -d "$dest" "$sby" "$task") > "$OUT/formal/$name.log" 2>&1 \
        || { tail -20 "$OUT/formal/$name.log"; die "formal $name"; }
    grep -q '^PASS' "$dest/status" || die "formal status $name: $(cat "$dest/status")"
    ok "formal $name"
}

# Copy a source file with one exact substring replaced; fail if the anchor is missing.
mutate() {
    local src=$1 dst=$2 old=$3 new=$4
    python3 - "$src" "$dst" "$old" "$new" <<'PY'
import sys
src, dst, old, new = sys.argv[1:]
text = open(src, 'rb').read().decode('utf-8')
if old not in text:
    sys.exit('mutation anchor missing: ' + old)
open(dst, 'wb').write(text.replace(old, new).encode('utf-8'))
PY
}

# A broken design must make the simulation stop with a FATAL check, not a timeout.
expect_sim_failure() {
    local name=$1 top=$2 args=$3; shift 3
    local dir="$OUT/mutants/$name"
    iverilog -g2012 -s "$top" -o "$dir/sim.out" "$@" > "$dir/compile.log" 2>&1 \
        || { cat "$dir/compile.log"; die "compile mutant $name"; }
    # shellcheck disable=SC2086
    if (cd "$dir" && vvp sim.out $args) > "$dir/run.log" 2>&1; then
        die "simulation accepted mutant $name"
    fi
    grep -q 'FATAL' "$dir/run.log" || die "mutant $name did not fail on a check"
    if grep -qi 'timeout\|watchdog' "$dir/run.log"; then die "mutant $name only timed out"; fi
    ok "mutant $name rejected by simulation"
}

# A broken design must make bounded formal checking report an assertion failure.
expect_bmc_failure() {
    local name=$1 dir=$2 sby=$3 task=$4
    if (cd "$dir" && sby -f -d bmc "$sby" "$task") > "$dir/formal.log" 2>&1; then
        die "formal accepted mutant $name"
    fi
    grep -q 'Assert failed' "$dir/formal.log" || { tail -20 "$dir/formal.log"; die "mutant $name: no assertion failure"; }
    if grep -q 'ERROR:' "$dir/formal.log"; then die "mutant $name: tool error, not a detected fault"; fi
    ok "mutant $name rejected by bounded formal"
}

echo "== Structural check"
yosys -Q -T -p 'read_verilog -sv rtl/firewall.sv; hierarchy -check -top firewall; proc; check' \
    > "$OUT/structural.log" 2>&1 || { cat "$OUT/structural.log"; die structural; }
ok "structural firewall"

echo "== Simulations"
simulate directed tb_firewall "" rtl/firewall.sv tb/tb_firewall.sv
simulate system tb_system "" rtl/firewall.sv tb/tb_system.sv
for mode in 0 1; do
    mkdir -p "$OUT/sim/update$mode"
    iverilog -g2012 -s tb_update -Ptb_update.MODE=$mode -o "$OUT/sim/update$mode/sim.out" \
        rtl/firewall_update.sv tb/tb_update.sv
    (cd "$OUT/sim/update$mode" && vvp sim.out) > "$OUT/sim/update$mode/run.log" 2>&1 \
        || { tail -20 "$OUT/sim/update$mode/run.log"; die "simulate update$mode"; }
    grep -q '^PASS' "$OUT/sim/update$mode/run.log" || die "no PASS line in update$mode"
    ok "simulation update$mode: $(grep '^PASS' "$OUT/sim/update$mode/run.log" | head -1)"
done
simulate mmio tb_mmio "" rtl/firewall_update.sv rtl/peripherals/firewall_mmio.sv tb/soc/tb_mmio.sv
simulate dma tb_dma "" rtl/peripherals/dma_engine.sv tb/soc/tb_dma.sv
simulate shared tb_shared "" rtl/soc/shared_sram.sv tb/soc/tb_shared.sv

echo "== Formal"
for task in prove bmc cover; do prove "firewall_$task" "$ROOT" formal/firewall.sby "$task"; done
for prefix in stop shadow; do
    for task in prove bmc cover; do prove "update_${prefix}_$task" "$ROOT" formal/update.sby "${prefix}_$task"; done
done
for task in prove cover; do prove "shared_$task" "$ROOT/formal/integration" shared.sby "$task"; done
for task in prove0 prove1 bmc0 bmc1; do prove "mmio_$task" "$ROOT/formal/integration" mmio.sby "$task"; done

echo "== Deliberately broken designs"
firewall_mutant() {
    local name=$1 old=$2 new=$3 dir="$OUT/mutants/$1"
    mkdir -p "$dir/rtl" "$dir/formal"
    mutate rtl/firewall.sv "$dir/rtl/firewall.sv" "$old" "$new"
    cp formal/firewall.sby formal/firewall_properties.svh "$dir/formal/"
    expect_sim_failure "$name" tb_system "" "$dir/rtl/firewall.sv" "$ROOT/tb/tb_system.sv"
    expect_bmc_failure "$name" "$dir" formal/firewall.sby bmc
}
firewall_mutant deny_bypass 'if (allowed) state <= SEND;' "if (1'b1) state <= SEND;"
firewall_mutant live_payload 'assign mem_req_addr = addr_q;' 'assign mem_req_addr = req_addr;'
firewall_mutant reversed_priority 'if (!found && enabled[j]' 'if (enabled[j]'
firewall_mutant word_end_escape "({1'b0, req_addr} + 33'd3 <= {1'b0, limit[j]})" "1'b1"

for mode in 0 1; do
    prefix=$([ "$mode" = 0 ] && echo stop || echo shadow)
    name="early_drain_$prefix" dir="$OUT/mutants/early_drain_$prefix"
    mkdir -p "$dir/rtl" "$dir/formal"
    mutate rtl/firewall_update.sv "$dir/rtl/firewall_update.sv" 'DRAIN: if(state==IDLE) begin' "DRAIN: if(1'b1) begin"
    cp formal/update.sby formal/update_properties.svh "$dir/formal/"
    expect_sim_failure "$name" tb_update "+GAP=4 +STALL=64" -Ptb_update.MODE=$mode \
        "$dir/rtl/firewall_update.sv" "$ROOT/tb/tb_update.sv"
    expect_bmc_failure "$name" "$dir" formal/update.sby "${prefix}_bmc"
done

integration_mutant() {
    local name=$1 file=$2 old=$3 new=$4; shift 4
    local dir="$OUT/mutants/$name"
    mkdir -p "$dir"
    mutate "$file" "$dir/$(basename "$file")" "$old" "$new"
    local sources=()
    for s in "$@"; do
        if [ "$s" = "$file" ]; then sources+=("$dir/$(basename "$file")"); else sources+=("$ROOT/$s"); fi
    done
    local top=$([ "$name" = early_completion ] && echo tb_mmio || echo tb_shared)
    expect_sim_failure "$name" "$top" "" "${sources[@]}"
}
integration_mutant early_completion rtl/peripherals/firewall_mmio.sv \
    'mailbox==COMMIT_CMD && commit_ack' 'mailbox==COMMIT_CMD && commit_sent' \
    rtl/firewall_update.sv rtl/peripherals/firewall_mmio.sv tb/soc/tb_mmio.sv
integration_mutant address_alias rtl/soc/shared_sram.sv \
    "({1'b0,address} >= BASE) && ({1'b0,address} < LIMIT)" "1'b1" \
    rtl/soc/shared_sram.sv tb/soc/tb_shared.sv
integration_mutant response_owner rtl/soc/shared_sram.sv \
    'owner <= grant_d;' 'owner <= !grant_d;' \
    rtl/soc/shared_sram.sv tb/soc/tb_shared.sv

echo "== Liveness"
for task in firewall stop_request stop_drain shadow_request shadow_drain; do
    prove "live_$task" "$ROOT/formal/live" live.sby "$task"
done

# Liveness must fail for a design that can deadlock, under the same fairness
# assumptions (so the assumptions are not contradictory), and must fail when
# a needed fairness assumption is removed.
live_expect_failure() {
    local name=$1 task=$2 file=$3 old=$4 new=$5 dir="$OUT/mutants/$1"
    mkdir -p "$dir/rtl" "$dir/formal/live"
    cp formal/live/*.sv formal/live/live.sby "$dir/formal/live/"
    cp rtl/firewall.sv rtl/firewall_update.sv "$dir/rtl/"
    mutate "$ROOT/$file" "$dir/$file" "$old" "$new"
    if (cd "$dir/formal/live" && sby -f -d run live.sby "$task") > "$dir/formal.log" 2>&1; then
        die "liveness accepted $name"
    fi
    grep -q '^FAIL' "$dir/formal/live/run/status" || die "$name: no liveness failure ($(cat "$dir/formal/live/run/status"))"
    ok "liveness failure $name detected"
}
live_expect_failure stuck_response firewall rtl/firewall.sv \
    'WAIT_RSP: if (mem_rsp_valid) begin' "WAIT_RSP: if (mem_rsp_valid && 1'b0) begin"
live_expect_failure stuck_drain stop_drain rtl/firewall_update.sv \
    'DRAIN: if(state==IDLE) begin' "DRAIN: if(state==IDLE && 1'b0) begin"
live_expect_failure stuck_switch shadow_drain rtl/firewall_update.sv \
    'DRAIN: if(state==IDLE) begin' "DRAIN: if(state==IDLE && 1'b0) begin"
live_expect_failure no_response_fairness firewall formal/live/firewall_live.sv \
    'assume property (s_eventually (!rsp_valid || rsp_ready));' '// fairness removed'

echo "All $pass checks passed. Logs: build/linux"
