#!/usr/bin/env bash
# ==============================================================================
# trashcan-recover.sh — stabilise a MacPro6,1 that hard-powers-off after the
# TrashCanAI restore, and collect evidence to separate thermal / power / GPU
# fault causes.  Idempotent; safe to re-run.
#
# Boot first with the performance service masked (GRUB 'e', append to linux line):
#     systemd.mask=trashcan-performance.service systemd.mask=trashcan-llama.service
#
# Then:  ./trashcan-recover.sh            (stabilise + diagnose)
#        ./trashcan-recover.sh --diag-only
#
# Does:
#   1. Disables trashcan-performance / trashcan-llama services
#   2. DPM 'auto' on all AMD GPUs, default CPU governor, fans to max
#   3. Makes the systemd journal persistent (so the next crash leaves evidence)
#   4. Installs + starts trashcan-thermal (if present next to this script)
#   5. Writes a diagnostic report to ~/trashcan-diag-<timestamp>.txt
# ==============================================================================

set -uo pipefail

if [ "$(id -u)" -ne 0 ]; then
    exec sudo -E bash "$0" "$@"
fi

DIAG_ONLY=0
[ "${1:-}" = "--diag-only" ] && DIAG_ONLY=1

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REAL_USER="${SUDO_USER:-root}"
REAL_HOME="$(getent passwd "$REAL_USER" | cut -d: -f6)"
TS="$(date +%Y%m%d-%H%M%S)"
REPORT="${REAL_HOME}/trashcan-diag-${TS}.txt"
smc_dir() {   # applesmc attrs live in platform dir (old) or hwmon/hwmonN (new)
    local h
    for h in /sys/class/hwmon/hwmon*; do
        [ "$(cat "$h/name" 2>/dev/null)" = "applesmc" ] || continue
        h=$(readlink -f "$h")
        if [ -e "$h/fan1_input" ] || [ -e "$h/temp1_input" ]; then echo "$h"; return; fi
        if [ -e "$h/device/fan1_input" ]; then readlink -f "$h/device"; return; fi
    done
    for h in /sys/devices/platform/applesmc.*/hwmon/hwmon* /sys/devices/platform/applesmc.*; do
        [ -e "$h/fan1_input" ] && { echo "$h"; return; }
    done
    echo /sys/devices/platform/applesmc.768
}
SMC=$(smc_dir)

say() { echo "[+] $*"; }

amd_cards() {
    local c
    for c in /sys/class/drm/card*; do
        [[ "${c##*/}" =~ ^card[0-9]+$ ]] || continue
        [ "$(cat "$c/device/vendor" 2>/dev/null)" = "0x1002" ] && echo "$c"
    done
    return 0
}

stabilise() {
    say "Disabling TrashCanAI performance/server services..."
    for u in trashcan-performance.service trashcan-llama.service; do
        if systemctl list-unit-files "$u" >/dev/null 2>&1; then
            systemctl disable --now "$u" 2>/dev/null || true
        fi
    done

    say "Forcing amdgpu DPM to 'auto'..."
    for c in $(amd_cards); do
        echo auto 2>/dev/null > "$c/device/power_dpm_force_performance_level" || true
    done

    say "Restoring default CPU frequency policy..."
    local def="powersave"
    [ -d /sys/devices/system/cpu/intel_pstate ] || def="schedutil"
    for g in /sys/devices/system/cpu/cpu*/cpufreq/scaling_governor; do
        echo "$def" 2>/dev/null > "$g" || true
    done
    [ -w /sys/devices/system/cpu/intel_pstate/max_perf_pct ] &&
        echo 100 > /sys/devices/system/cpu/intel_pstate/max_perf_pct 2>/dev/null || true

    say "Loading applesmc + coretemp and forcing fans to max..."
    printf 'applesmc\ncoretemp\n' > /etc/modules-load.d/trashcan.conf
    modprobe applesmc 2>/dev/null || true
    modprobe coretemp 2>/dev/null || true
    SMC=$(smc_dir); say "applesmc attributes: $SMC"
    if [ -f "${SCRIPT_DIR}/trashcan-thermal" ]; then
        # only take the fan if we are about to install the governor
        for f in "$SMC"/fan*_min; do
            [ -e "$f" ] || continue
            systemctl stop mbpfan.service macfanctld.service >/dev/null 2>&1 || true
            echo 0 2>/dev/null > "${f%_min}_manual" || true
            cat "${f%_min}_max" 2>/dev/null > "$f" || true
        done
    else
        say "trashcan-thermal not beside this script — leaving existing fan daemon (e.g. mbpfan) in charge."
    fi

    say "Making systemd journal persistent..."
    mkdir -p /var/log/journal
    systemd-tmpfiles --create --prefix /var/log/journal >/dev/null 2>&1 || true
    mkdir -p /etc/systemd/journald.conf.d
    printf '[Journal]\nStorage=persistent\nSyncIntervalSec=5s\n' \
        > /etc/systemd/journald.conf.d/trashcan.conf
    systemctl restart systemd-journald 2>/dev/null || true

    if [ -f "${SCRIPT_DIR}/trashcan-thermal" ]; then
        say "Installing trashcan-thermal governor (disabling mbpfan/macfanctld — one fan writer only)..."
        for u in mbpfan.service macfanctld.service; do
            systemctl disable --now "$u" >/dev/null 2>&1 || true
        done
        install -m 755 "${SCRIPT_DIR}/trashcan-thermal" /usr/local/bin/trashcan-thermal
        [ -f /etc/default/trashcan-thermal ] || printf 'DPM_RESTORE=auto\n' > /etc/default/trashcan-thermal
        cat > /etc/systemd/system/trashcan-thermal.service <<'EOF'
[Unit]
Description=TrashCanAI thermal governor (SMC fan floor curve, emergency demotion, fsync'd log)
After=systemd-modules-load.service
Before=trashcan-performance.service trashcan-llama.service

[Service]
Type=simple
ExecStart=/usr/local/bin/trashcan-thermal --daemon
Restart=always
RestartSec=2
Nice=-5

[Install]
WantedBy=multi-user.target
EOF
        systemctl daemon-reload
        systemctl enable trashcan-thermal.service >/dev/null 2>&1
        systemctl restart trashcan-thermal.service
    else
        say "trashcan-thermal not found beside this script; fans stay pinned at max until reboot."
    fi
}

section() { printf '\n==================== %s ====================\n' "$1"; }

diagnose() {
    say "Writing diagnostic report: ${REPORT}"
    {
        section "Host"
        date; uname -a
        cat /sys/class/dmi/id/product_name 2>/dev/null
        grep -m1 'model name' /proc/cpuinfo
        lspci -nnk | grep -EA3 'VGA|3D'

        section "Boots recorded"
        journalctl --list-boots --no-pager 2>/dev/null | tail -n 10
        local nboots; nboots=$(journalctl --list-boots --no-pager 2>/dev/null | grep -c . || true)
        if [ "${nboots:-0}" -lt 2 ]; then
            echo "!! Only one boot in journal — journal was volatile. Evidence starts from the NEXT crash."
        fi

        section "Previous boot: how did it end?"
        if journalctl -b -1 --no-pager -q >/dev/null 2>&1; then
            if journalctl -b -1 --no-pager -q 2>/dev/null |
               grep -Eq 'systemd-shutdown|reboot: Power down|Reached target.*(Power-Off|System Power Off|Reboot)|Shutting down'; then
                echo "VERDICT: OS-initiated shutdown (software asked for power-off)."
            else
                echo "VERDICT: ABRUPT end — no shutdown sequence logged. Power was cut below the OS"
                echo "         (SMC thermal trip, CPU THERMTRIP, PSU protection, or hardware fault)."
            fi
            echo "--- last 60 lines of previous boot ---"
            journalctl -b -1 --no-pager -o short-monotonic -n 60 2>/dev/null
            echo "--- thermal / power / GPU / MCE messages in previous boot ---"
            journalctl -b -1 -k --no-pager 2>/dev/null |
                grep -Ei 'thermal|critical temp|throttl|PROCHOT|mce|machine check|hardware error|amdgpu.*(error|fault|timeout|ring|hang)|radeon|power.?supply|over.?current|trashcan-thermal' | tail -n 80
        else
            echo "No previous boot available."
        fi

        section "Kernel warnings/oopses this boot"
        journalctl -k -b 0 --no-pager 2>/dev/null |
            grep -B4 -A40 -E 'WARNING:|BUG:|Oops|Call Trace' | head -n 200 || true

        section "trashcan-thermal log (tail — last readings before any cut)"
        for f in /var/log/trashcan-thermal.log.1 /var/log/trashcan-thermal.log; do
            [ -f "$f" ] && { echo "## $f"; tail -n 60 "$f"; }
        done

        section "Current sensors"
        sensors 2>/dev/null || echo "lm-sensors not available"
        if command -v trashcan-thermal >/dev/null 2>&1; then trashcan-thermal --status; fi

        section "Fans (applesmc)"
        for f in "$SMC"/fan*_input; do
            [ -e "$f" ] || continue
            local b=${f%_input}
            echo "$(basename "$b"): input=$(cat "$f") min=$(cat "${b}_min") max=$(cat "${b}_max") manual=$(cat "${b}_manual" 2>/dev/null || echo n/a)"
        done

        section "AMD GPU power state"
        for c in $(amd_cards); do
            echo "## $c ($(cat "$c/device/subsystem_device" 2>/dev/null))"
            echo "dpm_level: $(cat "$c/device/power_dpm_force_performance_level" 2>/dev/null)"
            for k in pp_dpm_sclk pp_dpm_mclk; do
                [ -r "$c/device/$k" ] && { echo "$k:"; cat "$c/device/$k"; }
            done
            for f in "$c"/device/hwmon/hwmon*/{temp1_input,power1_average}; do
                [ -r "$f" ] && echo "$(basename "$f"): $(cat "$f")"
            done
        done

        section "CPU policy"
        cat /sys/devices/system/cpu/cpu0/cpufreq/scaling_driver 2>/dev/null
        cat /sys/devices/system/cpu/cpu0/cpufreq/scaling_governor 2>/dev/null
        cat /sys/devices/system/cpu/intel_pstate/max_perf_pct 2>/dev/null
        echo "THP: $(cat /sys/kernel/mm/transparent_hugepage/enabled) defrag: $(cat /sys/kernel/mm/transparent_hugepage/defrag)"

        section "ECC memory (EDAC)"
        for mc in /sys/devices/system/edac/mc/mc*; do
            [ -d "$mc" ] && echo "$(basename "$mc"): ce=$(cat "$mc/ce_count") ue=$(cat "$mc/ue_count")"
        done
        ls /sys/devices/system/edac/mc >/dev/null 2>&1 || echo "EDAC not loaded (modprobe sb_edac)"

        section "Kernel cmdline + modprobe"
        cat /proc/cmdline
        cat /etc/modprobe.d/amdgpu.conf 2>/dev/null

        section "Services"
        systemctl --no-pager status trashcan-thermal.service trashcan-performance.service mbpfan.service 2>/dev/null | head -n 60
        [ -f /etc/mbpfan.conf ] && { echo "--- /etc/mbpfan.conf (active lines) ---"; grep -Ev '^\s*(#|$)' /etc/mbpfan.conf; }
    } > "$REPORT" 2>&1
    chown "$REAL_USER": "$REPORT" 2>/dev/null || true
    grep -A2 'VERDICT' "$REPORT" || true
}

[ "$DIAG_ONLY" -eq 1 ] || stabilise
diagnose

cat <<EOF

Next steps:
  1. Read ${REPORT}
  2. Watch live:      watch -n2 trashcan-thermal --status
  3. Isolation test (each 10 min, machine cool first, watch temps/fan):
       CPU only:      stress-ng --cpu 12 --timeout 10m      (DPM auto)
       GPU only:      after llama.cpp builds — llama-bench on a GPU-only model
  4. If it cuts again: reboot, run  ./trashcan-recover.sh --diag-only
     and read the 'Previous boot' + trashcan-thermal log sections.
EOF
