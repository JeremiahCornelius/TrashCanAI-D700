#!/usr/bin/env bash
# ==============================================================================
# gpu-matrix.sh — isolate Vulkan "device lost" on dual FirePro D700 (MacPro6,1)
#
# Run as your normal user (Vulkan needs your render-group access); sudo is used
# only for journal reads and DPM writes.
#
#   ./gpu-matrix.sh                 base matrix T1–T7 (~10–15 min)
#   ./gpu-matrix.sh --set followup  F1–F4 (split-mode + flash-attention follow-up)
#
# Phase 0: kernel evidence for the device-lost already seen this boot
# Phase 1: Vulkan index ↔ PCI ↔ DRM card mapping
# Phase 2: matrix — one variable per test:
#   T1 Vulkan1 only  fa0                 (non-display GPU, simplest path)
#   T2 Vulkan1 only  fa1                 (flash attention on SI)
#   T3 Vulkan0 only  fa0                 (display GPU, DPM auto)
#   T4 Vulkan0 only  fa0  DPM high       (display GPU, no clock switching)
#   T5 both          fa0                 (split)
#   T6 both          fa1                 (the configuration that failed)
#   T7 Vulkan0 only  fa0  RADV_DEBUG=nocompute (experimental: gfx queue only)
# Follow-up set (uses the measured mapping; avoids solo load on the hot card):
#   F1 cool card only  fa1                       (is flash attention itself unsafe?)
#   F2 both  fa0  both cards DPM high            (split + DPM clock ramp)
#   F3 both  fa0  GGML_VK_MAX_NODES_PER_SUBMIT=10 (smaller submissions; ggml #21724)
#   F4 both  fa0  GGML_VK_MAX_NODES_PER_SUBMIT=1
# Stops early if amdgpu reports a failed GPU reset (reboot needed).
# DPM is returned to 'auto' and trashcan-llama restarted on any exit.
# ==============================================================================
set -uo pipefail

BENCH=${BENCH:-$HOME/llama.cpp/build/bin/llama-bench}
MODEL=${MODEL:-$HOME/models/qwen2.5-coder-7b-instruct-q4_k_m.gguf}
OUT=${OUT:-$HOME/gpu-matrix-$(date +%Y%m%d-%H%M%S).txt}
TIMEOUT=${TIMEOUT:-240}
COOLDOWN=${COOLDOWN:-20}
ARGS=(-ngl 99 -p 512 -n 128 -r 3)
TLOG=/var/log/trashcan-thermal.log
SET=base
[ "${1:-}" = "--set" ] && SET="${2:-base}"
case "$SET" in base|followup) ;; *) echo "--set base|followup"; exit 1 ;; esac
KPAT='amdgpu|radeon|drm|ring .*timeout|timeout|gpu reset|reset|vm_fault|page fault|fence|hang|lockup'

[ "$(id -u)" -ne 0 ] || { echo "Run as your normal user, not root."; exit 1; }
[ -x "$BENCH" ] || { echo "llama-bench not found: $BENCH"; exit 1; }
[ -f "$MODEL" ] || { echo "model not found: $MODEL"; exit 1; }
sudo -v || exit 1

say() { echo "$*" | tee -a "$OUT"; }
section() { say ""; say "==================== $* ===================="; }

RESTART_LLAMA=0
DPM_TOUCHED=""
cleanup() {
    for c in $DPM_TOUCHED; do
        echo auto | sudo tee "$c/device/power_dpm_force_performance_level" >/dev/null 2>&1
    done
    [ "$RESTART_LLAMA" -eq 1 ] && sudo systemctl start trashcan-llama
    say ""; say "Report: $OUT"
}
trap cleanup EXIT
trap 'exit 130' INT TERM

if systemctl is-active --quiet trashcan-llama 2>/dev/null; then
    sudo systemctl stop trashcan-llama && RESTART_LLAMA=1
fi

# ------------------------------------------------------------------ phase 0
section "Phase 0: kernel messages this boot (existing device-lost) — set: $SET"
sudo journalctl -k -b 0 --no-pager -q 2>/dev/null | grep -iE "$KPAT" | tail -n 80 | tee -a "$OUT"
say "--- amdgpu module parameters of interest"
for p in lockup_timeout dpm gpu_recovery si_support; do
    say "amdgpu.$p = $(cat /sys/module/amdgpu/parameters/$p 2>/dev/null || echo n/a)"
done
say "kernel: $(uname -r)   mesa: $(dpkg-query -W -f='${Version}' mesa-vulkan-drivers 2>/dev/null)"
say "llama.cpp: $(git -C "$HOME/llama.cpp" rev-parse --short HEAD 2>/dev/null)"
say "--- trashcan-thermal emergencies this boot (DPM-low switch during load is a suspect)"
sudo journalctl -b 0 -t trashcan-thermal --no-pager -q 2>/dev/null | tail -n 20 | tee -a "$OUT"
[ -r "$TLOG" ] && grep -c 'emerg=1' "$TLOG" | sed 's/^/log lines with emerg=1: /' | tee -a "$OUT"
NODES_ENV_OK=0
if grep -rqs GGML_VK_MAX_NODES_PER_SUBMIT "$HOME/llama.cpp/ggml/src/ggml-vulkan/"; then
    NODES_ENV_OK=1; say "GGML_VK_MAX_NODES_PER_SUBMIT: supported by this build"
else
    say "GGML_VK_MAX_NODES_PER_SUBMIT: NOT in this build (F3/F4 will be skipped)"
fi

# ------------------------------------------------------------------ phase 1
section "Phase 1: Vulkan ↔ PCI ↔ card mapping"
mapfile -t VK_BUS < <(vulkaninfo 2>/dev/null | awk -F'= *' '/^[[:space:]]*pciBus[[:space:]]*=/{print $2}')
declare -A VK_CARD=()
for i in "${!VK_BUS[@]}"; do
    bus=$(printf '%02x' "${VK_BUS[$i]}" 2>/dev/null)
    for c in /sys/class/drm/card[0-9]; do
        case "$(basename "$(readlink -f "$c/device")")" in
            *:"$bus":00.0) VK_CARD[$i]=$c ;;
        esac
    done
    say "Vulkan$i → PCI bus 0x$bus → ${VK_CARD[$i]:-unknown}"
done
[ "${#VK_BUS[@]}" -ge 2 ] || say "!! could not read pciBus from vulkaninfo; T4 will force both cards high"

# ------------------------------------------------------------------ helpers
peak_gpu_since() {   # max gpu temp per card in thermal log since $1
    [ -r "$TLOG" ] || { echo "n/a"; return; }
    awk -v s="$1" '($1" "$2) >= s {
        for (i=3;i<=NF;i++) if ($i ~ /^gpu=/) {
            split(substr($i,5), t, ","); for (k in t) if (t[k]+0 > m[k]) m[k]=t[k]+0
        } }
        END { out=""; for (k=1;k in m;k++) out=out (k>1?",":"") m[k]; print (out==""?"n/a":out) }' "$TLOG"
}

run_test() {   # name  env-string  dpm-high-card-or-empty  bench-args...
    local name=$1 envs=$2 dpmcard=$3; shift 3
    local since tmp rc verdict k
    section "$name"
    say "env: ${envs:-<none>}   dpm_high: ${dpmcard:-no}   args: $*"
    if [ -n "$dpmcard" ]; then
        for c in $dpmcard; do
            echo high | sudo tee "$c/device/power_dpm_force_performance_level" >/dev/null
            DPM_TOUCHED="$DPM_TOUCHED $c"
        done
        sleep 2
    fi
    since=$(date '+%F %T'); tmp=$(mktemp)
    # shellcheck disable=SC2086
    env $envs timeout "$TIMEOUT" "$BENCH" -m "$MODEL" "$@" >"$tmp" 2>&1; rc=$?
    grep -E '^\|' "$tmp" | tee -a "$OUT"
    if grep -q 'DeviceLost\|device lost' "$tmp"; then verdict="DEVICE_LOST ($(grep -o 'device lost on Vulkan[0-9]' "$tmp" | head -n1))"
    elif [ "$rc" -eq 0 ]; then verdict="PASS"
    elif [ "$rc" -eq 124 ]; then verdict="TIMEOUT (${TIMEOUT}s)"
    else verdict="FAIL rc=$rc"; grep -vE '^\|' "$tmp" | tail -n 5 | tee -a "$OUT"; fi
    say "RESULT: $verdict   peak gpu °C: $(peak_gpu_since "$since")"
    k=$(sudo journalctl -k --since "$since" --no-pager -q 2>/dev/null | grep -iE "$KPAT")
    [ -n "$k" ] && { say "--- kernel:"; echo "$k" | tail -n 30 | tee -a "$OUT"; }
    rm -f "$tmp"
    if [ -n "$dpmcard" ]; then
        for c in $dpmcard; do echo auto | sudo tee "$c/device/power_dpm_force_performance_level" >/dev/null; done
    fi
    if echo "$k" | grep -qiE 'reset.*(fail|error)|recover.*fail|failed to (reset|recover)'; then
        say "!! amdgpu GPU reset FAILED — stopping matrix. Reboot before further tests."
        exit 3
    fi
    say "cooldown ${COOLDOWN}s"; sleep "$COOLDOWN"
}

# ------------------------------------------------------------------ phase 2
section "Phase 2: matrix ($SET)"
V0CARD=${VK_CARD[0]:-$(echo /sys/class/drm/card[0-9])}
ALLCARDS="${VK_CARD[*]:-$(echo /sys/class/drm/card[0-9])}"

if [ "$SET" = followup ]; then
    # Cool card = the one that stayed coolest under solo load in the base run.
    # Default: Vulkan0; override with COOL_VK=1.
    COOL_VK=${COOL_VK:-0}
    run_test "F1 Vulkan${COOL_VK} only (cool card), fa1" "GGML_VK_VISIBLE_DEVICES=${COOL_VK}" "" "${ARGS[@]}" -fa 1
    run_test "F2 both, fa0, both DPM high"   ""  "$ALLCARDS" "${ARGS[@]}" -fa 0
    if [ "$NODES_ENV_OK" -eq 1 ]; then
        run_test "F3 both, fa0, nodes/submit=10" "GGML_VK_MAX_NODES_PER_SUBMIT=10" "" "${ARGS[@]}" -fa 0
        run_test "F4 both, fa0, nodes/submit=1"  "GGML_VK_MAX_NODES_PER_SUBMIT=1"  "" "${ARGS[@]}" -fa 0
    fi
else
run_test "T1 Vulkan1 only, fa0"            "GGML_VK_VISIBLE_DEVICES=1" ""          "${ARGS[@]}" -fa 0
run_test "T2 Vulkan1 only, fa1"            "GGML_VK_VISIBLE_DEVICES=1" ""          "${ARGS[@]}" -fa 1
run_test "T3 Vulkan0 only, fa0"            "GGML_VK_VISIBLE_DEVICES=0" ""          "${ARGS[@]}" -fa 0
run_test "T4 Vulkan0 only, fa0, DPM high"  "GGML_VK_VISIBLE_DEVICES=0" "$V0CARD"   "${ARGS[@]}" -fa 0
run_test "T5 both, fa0"                    ""                          ""          "${ARGS[@]}" -fa 0
run_test "T6 both, fa1 (original)"         ""                          ""          "${ARGS[@]}" -fa 1
run_test "T7 Vulkan0 only, fa0, RADV_DEBUG=nocompute" \
         "GGML_VK_VISIBLE_DEVICES=0 RADV_DEBUG=nocompute" ""                       "${ARGS[@]}" -fa 0
fi

section "Summary"
awk '/^=+ [TF][0-9]/ { sub(/^=+ /,""); sub(/ =+$/,""); n=$0 }
     /^RESULT:/   { sub(/^RESULT: /,""); printf "%-46s %s\n", n, $0 }' "$OUT" | tee -a "$OUT.summary"
cat "$OUT.summary" >> "$OUT"; rm -f "$OUT.summary"
