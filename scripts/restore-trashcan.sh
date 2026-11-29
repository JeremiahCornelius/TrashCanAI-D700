#!/usr/bin/env bash
# ==============================================================================
# TrashCanAI: Complete Fresh Setup Script for 2013 Mac Pro (MacPro6,1)
# Targets Ubuntu 24.04+ / Debian 13+ (incl. Forky). Idempotent; safe to re-run.
#
#   - Southern Islands (FirePro D300/D500/D700) amdgpu + Vulkan RADV config
#   - trashcan-thermal governor: SMC fan-floor curve, emergency DPM/CPU demotion,
#     fsync'd thermal log (survives hard power-off)
#   - Boot-time performance profile (conservative | balanced | max)
#   - Ivy Bridge llama.cpp Vulkan build (AVX + F16C, no AVX2/FMA/BMI2), built
#     under a thermal guard (pause/resume on temperature), core-capped, niced
#   - trash-top dashboard, trash-ai CLI, model router (~/.trashcan-models.ini)
#   - Curated GGUF model downloads
#
# Changes vs upstream (see FIX tags):
#   FIX-1  thermal governor installed BEFORE any heavy load
#   FIX-2  DPM 'high' no longer the default (D700 heat); profiles instead
#   FIX-3  build parallelism capped + taskset + thermal pause/resume guard
#   FIX-4  GGML_NATIVE=OFF so the Ivy Bridge flags actually apply; BMI2 OFF
#   FIX-5  persistent journal so a power cut leaves evidence
#   FIX-6  sensor modules (applesmc, coretemp) loaded at boot
#   FIX-7  unpinning after --pin-llama returns to the default branch
#   FIX-14 --headless-ai: router ⟷ display-manager coupling via Conflicts/After + ExecStopPost hook
#   FIX-13 GPU emergency pauses llama processes instead of switching DPM under load
#   FIX-12 models.ini sed delimiter bug (upstream: "unknown option to s")
#   FIX-11 runtime-masked units (recovery boot) enabled via .wants symlink, not fatal
#   FIX-10 mbpfan (CPU-only, forces SMC manual mode) disabled unless --keep-mbpfan
#   FIX-9  fan mode verified by read-back; manual fallback; curve 55-70C (fan max 1900)
#   FIX-8  THP defrag 'defer+madvise' (avoid direct-compaction stalls)
# ==============================================================================

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LLAMA_REPO_URL="${LLAMA_REPO_URL:-https://github.com/ggml-org/llama.cpp.git}"
PINNED_LLAMA_COMMIT="0f35d6d7b"

MODEL_MODE="prompt"          # prompt | all | core | skip
PIN_LLAMA=0
ENABLE_SERVER_SERVICE=0
ASSUME_YES=0
NEEDS_REBOOT=0
PERF_PROFILE="balanced"      # conservative | balanced | max
BUILD_JOBS=""                # blank = half the physical cores
THERMAL_GUARD=1
BUILD_PAUSE_C=82
BUILD_RESUME_C=68
FAN_FLOOR=1300
KEEP_MBPFAN=0
HEADLESS_AI=0
HAS_D700=0

usage() {
    cat <<EOF
Usage: $(basename "$0") [OPTIONS]

Sets up a 2013 Mac Pro (MacPro6,1) with amdgpu Vulkan, Ivy Bridge llama.cpp,
thermal governor, performance profile, trash-top, trash-ai, and GGUF models.

Options:
  --all-models              Download all GGUF models (~39 GB)
  --core-models             Download core daily + vision models (~12 GB)
  --skip-models             Skip model downloads
  --pin-llama               Check out verified llama.cpp commit (${PINNED_LLAMA_COMMIT})
  --enable-server-service   Install/enable systemd router on port 8080 at boot
  --perf-profile P          conservative | balanced (default) | max
                              conservative: default governor, DPM auto, THP madvise
                              balanced:     performance governor, DPM auto, THP always
                              max:          balanced + DPM forced 'high' (upstream behaviour)
  --jobs N                  Build parallelism (default: half the physical cores)
  --no-thermal-guard        Build without temperature pause/resume
  --build-pause-temp C      Pause build at/above C (default ${BUILD_PAUSE_C})
  --build-resume-temp C     Resume build at/below C (default ${BUILD_RESUME_C})
  --fan-floor RPM           SMC fan floor (default ${FAN_FLOOR})
  --headless-ai             (with --enable-server-service) couple the router to the display
                            manager: router start stops GDM (frees ~1.2 GB VRAM on the
                            display GPU), deliberate router stop brings GDM back; boots
                            headless with the router. Switch with: trashcan-mode ai|desktop
  --keep-mbpfan             Leave mbpfan in charge of the fan (trashcan-thermal
                            runs FAN_MODE=off: GPU/CPU emergency demotion + log only)
  -y, --yes                 Non-interactive
  -h, --help                Show this help
EOF
}

need_arg() { [ -n "${2:-}" ] || { echo "[-] $1 requires a value" >&2; exit 1; }; }

parse_args() {
    while [ $# -gt 0 ]; do
        case "$1" in
            --all-models) MODEL_MODE="all" ;;
            --core-models) MODEL_MODE="core" ;;
            --skip-models) MODEL_MODE="skip" ;;
            --pin-llama) PIN_LLAMA=1 ;;
            --enable-server-service) ENABLE_SERVER_SERVICE=1 ;;
            --perf-profile) need_arg "$1" "${2:-}"; PERF_PROFILE="$2"; shift ;;
            --jobs) need_arg "$1" "${2:-}"; BUILD_JOBS="$2"; shift ;;
            --no-thermal-guard) THERMAL_GUARD=0 ;;
            --build-pause-temp) need_arg "$1" "${2:-}"; BUILD_PAUSE_C="$2"; shift ;;
            --build-resume-temp) need_arg "$1" "${2:-}"; BUILD_RESUME_C="$2"; shift ;;
            --fan-floor) need_arg "$1" "${2:-}"; FAN_FLOOR="$2"; shift ;;
            --keep-mbpfan) KEEP_MBPFAN=1 ;;
            --headless-ai) HEADLESS_AI=1 ;;
            -y|--yes) ASSUME_YES=1 ;;
            -h|--help) usage; exit 0 ;;
            *) echo "[-] Unknown option: $1" >&2; usage; exit 1 ;;
        esac
        shift
    done

    case "${PERF_PROFILE}" in conservative|balanced|max) ;; *)
        echo "[-] --perf-profile must be conservative|balanced|max" >&2; exit 1 ;; esac
    for v in BUILD_PAUSE_C BUILD_RESUME_C FAN_FLOOR; do
        [[ "${!v}" =~ ^[0-9]+$ ]] || { echo "[-] ${v} must be an integer" >&2; exit 1; }
    done
    if [ -n "${BUILD_JOBS}" ] && ! [[ "${BUILD_JOBS}" =~ ^[1-9][0-9]*$ ]]; then
        echo "[-] --jobs must be a positive integer" >&2; exit 1
    fi
    [ "${BUILD_RESUME_C}" -lt "${BUILD_PAUSE_C}" ] ||
        { echo "[-] resume temp must be below pause temp" >&2; exit 1; }
}

confirm() {
    [ "${ASSUME_YES}" -eq 1 ] && return 0
    local a; read -r -p "$1 [y/N] " a
    [[ "$a" =~ ^[Yy] ]]
}

verify_bundle() {
    local required=(
        "${SCRIPT_DIR}/dashboard.py"
        "${SCRIPT_DIR}/serve.sh"
        "${SCRIPT_DIR}/trash-ai"
        "${SCRIPT_DIR}/trashcan-models.ini"
        "${SCRIPT_DIR}/download-models.sh"
        "${SCRIPT_DIR}/trashcan-thermal"
    )
    [ "${ENABLE_SERVER_SERVICE}" -eq 1 ] && required+=( "${SCRIPT_DIR}/trashcan-mode" )
    for f in "${required[@]}"; do
        if [ ! -f "$f" ]; then
            echo "[-] Missing required repo file: $f" >&2
            echo "    Run this script from inside the cloned TrashCanAI repository." >&2
            exit 1
        fi
    done

    if [ "$(id -u)" -eq 0 ]; then
        echo "[-] Do not run directly as root (sudo is invoked only where needed)." >&2
        exit 1
    fi
}

inspect_hardware() {
    echo "[+] Checking CPU and GPU hardware..."
    CPU_MODEL=$(grep -m1 'model name' /proc/cpuinfo | cut -d: -f2 | xargs || echo "Unknown")
    echo "    CPU: ${CPU_MODEL}"
    if grep -qw "avx2" /proc/cpuinfo; then
        HAS_AVX2=1; echo "    AVX2: YES"
    else
        HAS_AVX2=0; echo "    AVX2: NO (Ivy Bridge AVX + F16C target)"
    fi

    lspci -nnk | grep -EA3 "VGA|3D" || true
    CURRENT_DRIVER=$(lspci -nnk | grep -A3 "VGA" | awk -F': ' '/Kernel driver in use/{print $2; exit}' || echo "unknown")
    echo "    Active GPU driver: ${CURRENT_DRIVER}"

    if lspci -nnk | grep -q "FirePro D700"; then
        HAS_D700=1
        echo "    [!] FirePro D700 detected (hotter than the D500s this setup was validated on)."
    fi

    PHYS_CORES=$(lscpu -p=CORE,SOCKET 2>/dev/null | grep -v '^#' | sort -u | wc -l)
    [ "${PHYS_CORES}" -ge 1 ] || PHYS_CORES=$(nproc)
    if [ -z "${BUILD_JOBS}" ]; then
        BUILD_JOBS=$(( PHYS_CORES / 2 )); [ "${BUILD_JOBS}" -ge 1 ] || BUILD_JOBS=1
    fi
    echo "    Physical cores: ${PHYS_CORES}  Build jobs: ${BUILD_JOBS}"
}

configure_amdgpu_kernel() {
    echo "[+] Configuring amdgpu Southern Islands support + groups..."
    local boot_changed=0

    if ! grep -q "amdgpu.si_support=1" /etc/default/grub || ! grep -q "radeon.si_support=0" /etc/default/grub; then
        sudo python3 - <<'PY'
import re
path = "/etc/default/grub"
with open(path) as f:
    text = f.read()

def patch_line(m):
    val = m.group(1)
    for flag in ("radeon.si_support=0", "amdgpu.si_support=1"):
        if flag not in val.split():
            val = f"{flag} {val}".strip()
    return f'GRUB_CMDLINE_LINUX_DEFAULT="{val}"'

new_text, count = re.subn(r'^GRUB_CMDLINE_LINUX_DEFAULT="(.*)"$', patch_line, text, flags=re.M)
if count == 0:
    new_text = text.rstrip() + '\nGRUB_CMDLINE_LINUX_DEFAULT="radeon.si_support=0 amdgpu.si_support=1"\n'
with open(path, "w") as f:
    f.write(new_text)
PY
        boot_changed=1
    fi

    local desired_modprobe=$'options amdgpu si_support=1\noptions radeon si_support=0'
    local current_modprobe=""
    [ -f /etc/modprobe.d/amdgpu.conf ] && current_modprobe=$(cat /etc/modprobe.d/amdgpu.conf)
    if [ "${current_modprobe}" != "${desired_modprobe}" ]; then
        printf '%s\n' "${desired_modprobe}" | sudo tee /etc/modprobe.d/amdgpu.conf >/dev/null
        boot_changed=1
    fi

    if [ -f /etc/modprobe.d/blacklist-framebuffer.conf ]; then
        if ! grep -Eq '^\s*blacklist\s+radeonfb\b' /etc/modprobe.d/blacklist-framebuffer.conf; then
            echo "blacklist radeonfb" | sudo tee -a /etc/modprobe.d/blacklist-framebuffer.conf >/dev/null
            boot_changed=1
        fi
    else
        echo "blacklist radeonfb" | sudo tee /etc/modprobe.d/blacklist-framebuffer.conf >/dev/null
        boot_changed=1
    fi

    if [ "${boot_changed}" -eq 1 ]; then
        echo "[+] Updating GRUB and initramfs..."
        sudo update-grub
        sudo update-initramfs -u
    fi

    if [ "${CURRENT_DRIVER}" != "amdgpu" ]; then
        NEEDS_REBOOT=1
        echo "[!] 'amdgpu' is not yet active (currently '${CURRENT_DRIVER}'). Reboot after setup completes."
    fi

    sudo usermod -aG video,render "$USER" || true
}

install_packages() {
    echo "[+] Installing required packages and Vulkan/monitoring tools..."
    sudo apt-get update
    sudo apt-get install -y \
        build-essential cmake git pkg-config \
        curl wget openssh-server htop nvtop radeontop lm-sensors stress-ng util-linux \
        vulkan-tools libvulkan-dev mesa-vulkan-drivers \
        glslc glslang-tools libshaderc-dev \
        libclblast-dev ocl-icd-opencl-dev \
        python3 python3-pip python3-venv python3-rich python3-psutil

    sudo systemctl enable --now ssh >/dev/null 2>&1 || true
}

# FIX-5: a hard power-off with a volatile journal destroys the evidence.
configure_persistent_journal() {
    echo "[+] Enabling persistent systemd journal..."
    sudo mkdir -p /var/log/journal /etc/systemd/journald.conf.d
    sudo systemd-tmpfiles --create --prefix /var/log/journal >/dev/null 2>&1 || true
    local want=$'[Journal]\nStorage=persistent\nSyncIntervalSec=5s'
    if [ "$(cat /etc/systemd/journald.conf.d/trashcan.conf 2>/dev/null)" != "${want}" ]; then
        printf '%s\n' "${want}" | sudo tee /etc/systemd/journald.conf.d/trashcan.conf >/dev/null
        sudo systemctl restart systemd-journald || true
    fi
}

profile_values() {
    # sets GOVERNOR GPU_DPM THP_ENABLED THP_DEFRAG for PERF_PROFILE
    case "${PERF_PROFILE}" in
        conservative) GOVERNOR="";            GPU_DPM="auto"; THP_ENABLED="madvise"; THP_DEFRAG="madvise" ;;
        balanced)     GOVERNOR="performance"; GPU_DPM="auto"; THP_ENABLED="always";  THP_DEFRAG="defer+madvise" ;;
        max)          GOVERNOR="performance"; GPU_DPM="high"; THP_ENABLED="always";  THP_DEFRAG="defer+madvise" ;;
    esac
}

resolve_profile() {
    if [ "${PERF_PROFILE}" = "max" ] && [ "${HAS_D700}" -eq 1 ]; then
        echo "[!] 'max' pins both D700s at top DPM clocks 24/7. On an aged thermal core this"
        echo "    is the most likely trigger for an SMC hard power-off. trashcan-thermal will"
        echo "    demote on emergency, but it cannot see every SMC trip sensor."
        confirm "    Continue with DPM high on D700?" || PERF_PROFILE="balanced"
    fi
    echo "[+] Performance profile: ${PERF_PROFILE}"
}

# Enable a unit even when it is runtime-masked (e.g. systemd.mask= on the
# kernel cmdline from a recovery boot). Falls back to creating the
# WantedBy symlink that 'systemctl enable' would create, so it starts on the
# next normal boot. Returns 0; sets UNIT_MASKED=1 when masked right now.
UNIT_MASKED=0
enable_unit() {
    local unit=$1 target=${2:-multi-user.target}
    UNIT_MASKED=0
    if sudo systemctl enable "$unit" >/dev/null 2>&1; then return 0; fi
    if [ "$(systemctl show -p LoadState --value "$unit" 2>/dev/null)" = "masked" ]; then
        UNIT_MASKED=1
        sudo mkdir -p "/etc/systemd/system/${target}.wants"
        sudo ln -sfn "/etc/systemd/system/${unit}" "/etc/systemd/system/${target}.wants/${unit}"
        echo "    [!] ${unit} is masked for this boot (kernel cmdline systemd.mask=)."
        echo "        Enabled via ${target}.wants symlink; it starts on the next normal boot."
        return 0
    fi
    echo "[-] Failed to enable ${unit}" >&2
    return 1
}

# FIX-1 / FIX-6
install_thermal_service() {
    echo "[+] Installing trashcan-thermal governor (fan curve, emergency demotion, thermal log)..."
    profile_values

    printf 'applesmc\ncoretemp\n' | sudo tee /etc/modules-load.d/trashcan.conf >/dev/null
    sudo modprobe applesmc 2>/dev/null || echo "    [!] applesmc failed to load — fan control unavailable"
    sudo modprobe coretemp 2>/dev/null || true

    sudo install -m 755 "${SCRIPT_DIR}/trashcan-thermal" /usr/local/bin/trashcan-thermal

    # FIX-10: mbpfan drives the fan from coretemp only and puts the SMC fan in
    # manual mode, so GPU heat never raises the fan. One fan writer only.
    local fan_mode=min u
    if [ "${KEEP_MBPFAN}" -eq 1 ]; then
        fan_mode=off
        echo "    --keep-mbpfan: trashcan-thermal will not touch the fan (GPU heat is NOT fan-driven)."
    else
        for u in mbpfan.service macfanctld.service; do
            if systemctl list-unit-files "$u" 2>/dev/null | grep -q "^$u"; then
                echo "    Disabling ${u} (superseded by trashcan-thermal; config left in place)"
                sudo systemctl disable --now "$u" >/dev/null 2>&1 || true
            fi
        done
    fi

    sudo tee /etc/default/trashcan-thermal >/dev/null <<EOF
# Managed by restore-trashcan.sh — overwritten on re-run.
# Put your overrides in /etc/default/trashcan-thermal.local
FAN_MODE=${fan_mode}
FAN_ALLOW_MANUAL=1
FAN_FLOOR=${FAN_FLOOR}
T_LOW=55
T_HIGH=70
GPU_EMERG=90
GPU_CLEAR=76
GPU_EMERG_ACTION=pause     # SIGSTOP llama processes on the hot GPU; DPM switches under load hang SI
EMERG_MIN_HOLD=30
DPM_RESTORE=${GPU_DPM}
INTERVAL=2
SMC_WATCH_SENSORS="Te0T TG0D TG1D TC0P TPCD Tp0T TH0V TM1a"
# SMC_DRIVE_SENSORS="Te0T:-15"   # let an SMC sensor (with offset) drive the curve
EOF

    sudo tee /etc/systemd/system/trashcan-thermal.service >/dev/null <<'EOF'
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

    sudo systemctl daemon-reload
    enable_unit trashcan-thermal.service
    if [ "${UNIT_MASKED}" -eq 0 ]; then
        sudo systemctl restart trashcan-thermal.service
    else
        echo "    [!] trashcan-thermal is masked this boot — build thermal guard still works (sensor reads),"
        echo "        but there is no fan curve until reboot. Reboot normally before building."
    fi
    sleep 3
    { trashcan-thermal --status 2>/dev/null || true; } | head -n 2 | sed 's/^/    /' || true
    echo "    Verify fan control once:  sudo trashcan-thermal --selftest"
}

# FIX-2
install_performance_service() {
    echo "[+] Installing performance profile '${PERF_PROFILE}'..."
    profile_values

    sudo tee /etc/default/trashcan-performance >/dev/null <<EOF
# Managed by restore-trashcan.sh (profile: ${PERF_PROFILE})
GOVERNOR="${GOVERNOR}"
GPU_DPM="${GPU_DPM}"
THP_ENABLED="${THP_ENABLED}"
THP_DEFRAG="${THP_DEFRAG}"
EOF

    sudo tee /usr/local/bin/trashcan-set-perf >/dev/null <<'EOF'
#!/usr/bin/env bash
# Applies /etc/default/trashcan-performance. Fan control is owned by trashcan-thermal.
CONF=/etc/default/trashcan-performance
[ -r "$CONF" ] && . "$CONF"
: "${GOVERNOR:=}" "${GPU_DPM:=auto}" "${THP_ENABLED:=always}" "${THP_DEFRAG:=defer+madvise}"

if [ -n "$GOVERNOR" ]; then
    for g in /sys/devices/system/cpu/cpu*/cpufreq/scaling_governor; do
        [ -e "$g" ] && echo "$GOVERNOR" > "$g" 2>/dev/null || true
    done
fi
for card in /sys/class/drm/card*; do
    [[ "${card##*/}" =~ ^card[0-9]+$ ]] || continue
    [ "$(cat "$card/device/vendor" 2>/dev/null)" = "0x1002" ] || continue
    [ -f "$card/device/power_dpm_force_performance_level" ] &&
        echo "$GPU_DPM" > "$card/device/power_dpm_force_performance_level" 2>/dev/null || true
done
echo "$THP_ENABLED" > /sys/kernel/mm/transparent_hugepage/enabled 2>/dev/null || true
echo "$THP_DEFRAG"  > /sys/kernel/mm/transparent_hugepage/defrag  2>/dev/null || true
EOF
    sudo chmod 755 /usr/local/bin/trashcan-set-perf

    sudo tee /etc/systemd/system/trashcan-performance.service >/dev/null <<'EOF'
[Unit]
Description=TrashCanAI performance profile (governor, GPU DPM, THP)
After=multi-user.target trashcan-thermal.service
Wants=trashcan-thermal.service

[Service]
Type=oneshot
ExecStart=/usr/local/bin/trashcan-set-perf
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
EOF

    sudo systemctl daemon-reload
    enable_unit trashcan-performance.service
    if [ "${UNIT_MASKED}" -eq 0 ]; then
        sudo systemctl restart trashcan-performance.service
    else
        echo "    Applying profile '${PERF_PROFILE}' directly for this boot..."
        sudo /usr/local/bin/trashcan-set-perf
    fi
}

current_temp() {
    local t; t=$(trashcan-thermal --read-max 2>/dev/null || echo 0)
    [[ "$t" =~ ^[0-9]+$ ]] || t=0
    echo "$t"
}

wait_until_cool() {
    [ "${THERMAL_GUARD}" -eq 1 ] || return 0
    local t; t=$(current_temp)
    while [ "$t" -gt "${BUILD_RESUME_C}" ]; do
        echo "    [thermal] ${t}°C > ${BUILD_RESUME_C}°C — waiting to cool before build..."
        sleep 10; t=$(current_temp)
    done
}

# FIX-3: run a command in its own process group; SIGSTOP the whole group when
# hot, SIGCONT when cool. Catches every compiler/glslc child regardless of -j.
run_thermal_guarded() {
    if [ "${THERMAL_GUARD}" -eq 0 ] || ! command -v trashcan-thermal >/dev/null 2>&1; then
        "$@"; return
    fi

    setsid "$@" &
    local pid=$! paused=0 t rc=0 tick=0
    # shellcheck disable=SC2064
    trap "kill -CONT -- -${pid} 2>/dev/null; kill -TERM -- -${pid} 2>/dev/null" INT TERM

    while kill -0 "${pid}" 2>/dev/null; do
        t=$(current_temp)
        if [ "${paused}" -eq 0 ] && [ "$t" -ge "${BUILD_PAUSE_C}" ]; then
            kill -STOP -- "-${pid}" 2>/dev/null || true
            paused=1
            echo "    [thermal] ${t}°C ≥ ${BUILD_PAUSE_C}°C — build PAUSED"
        elif [ "${paused}" -eq 1 ] && [ "$t" -le "${BUILD_RESUME_C}" ]; then
            kill -CONT -- "-${pid}" 2>/dev/null || true
            paused=0
            echo "    [thermal] ${t}°C ≤ ${BUILD_RESUME_C}°C — build resumed"
        fi
        tick=$(( tick + 1 ))
        [ $(( tick % 20 )) -eq 0 ] && echo "    [thermal] ${t}°C  paused=${paused}"
        sleep 3
    done

    wait "${pid}" || rc=$?
    trap - INT TERM
    return "${rc}"
}

build_llama_cpp() {
    local llama_dir="${HOME}/llama.cpp"
    echo "[+] Preparing llama.cpp in ${llama_dir}..."

    if [ ! -d "${llama_dir}/.git" ]; then
        git clone "${LLAMA_REPO_URL}" "${llama_dir}"
    else
        git -C "${llama_dir}" remote set-url origin "${LLAMA_REPO_URL}"
        git -C "${llama_dir}" fetch --all --tags
    fi

    if [ "${PIN_LLAMA}" -eq 1 ]; then
        echo "[+] Checking out verified commit ${PINNED_LLAMA_COMMIT}..."
        git -C "${llama_dir}" checkout "${PINNED_LLAMA_COMMIT}"
    else
        # FIX-7: leave a detached pin and return to the default branch
        local def
        def=$(git -C "${llama_dir}" symbolic-ref --short refs/remotes/origin/HEAD 2>/dev/null | sed 's|^origin/||' || true)
        [ -n "${def}" ] || def="master"
        git -C "${llama_dir}" checkout "${def}" 2>/dev/null || true
        git -C "${llama_dir}" pull --ff-only || true
    fi

    local cmake_args=( -DGGML_VULKAN=ON -DCMAKE_BUILD_TYPE=Release )
    if [ "${HAS_AVX2}" -eq 0 ]; then
        # FIX-4: with GGML_NATIVE=ON (default) the explicit ISA flags are ignored,
        # and with NATIVE=OFF every ISA defaults ON — so state all of them.
        cmake_args+=(
            -DGGML_NATIVE=OFF
            -DGGML_SSE42=ON -DGGML_AVX=ON -DGGML_F16C=ON
            -DGGML_AVX2=OFF -DGGML_FMA=OFF -DGGML_BMI2=OFF
            -DGGML_AVX512=OFF -DGGML_AVX_VNNI=OFF
        )
    fi

    cmake -S "${llama_dir}" -B "${llama_dir}/build" "${cmake_args[@]}"

    # One logical CPU per physical core, first BUILD_JOBS cores. Caps the
    # Vulkan shader generator too, which spawns its own threads irrespective of -j.
    local cpulist runner=( nice -n 10 )
    cpulist=$(lscpu -p=CPU,CORE,SOCKET 2>/dev/null | grep -v '^#' |
              sort -s -t, -k3,3n -k2,2n -u | head -n "${BUILD_JOBS}" | cut -d, -f1 | paste -sd, -)
    command -v ionice >/dev/null 2>&1 && runner+=( ionice -c2 -n7 )
    if [ -n "${cpulist}" ] && command -v taskset >/dev/null 2>&1; then
        runner+=( taskset -c "${cpulist}" )
        echo "    Build pinned to CPUs: ${cpulist}"
    fi

    wait_until_cool
    echo "[+] Building llama.cpp (-j${BUILD_JOBS}, guard ${BUILD_PAUSE_C}/${BUILD_RESUME_C}°C)..."
    run_thermal_guarded "${runner[@]}" cmake --build "${llama_dir}/build" --config Release -j"${BUILD_JOBS}"
}

install_user_tools() {
    echo "[+] Deploying trash-top, trash-ai, serve.sh router, and .trashcan-models.ini..."
    install -m 755 "${SCRIPT_DIR}/dashboard.py" "${HOME}/dashboard.py"
    sudo ln -sf "${HOME}/dashboard.py" /usr/local/bin/trash-top

    install -m 755 "${SCRIPT_DIR}/trash-ai" "${HOME}/trash-ai"
    sudo ln -sf "${HOME}/trash-ai" /usr/local/bin/trash-ai

    install -m 755 "${SCRIPT_DIR}/serve.sh" "${HOME}/serve.sh"

    # FIX-12: upstream used '|' as the s/// delimiter AND as regex alternation in
    # (model|mmproj) → "unknown option to s'". Use '#', escape $HOME for the
    # replacement, and write via temp file so a failure never leaves an empty ini.
    local home_esc tmp_ini
    home_esc=$(printf '%s' "${HOME}" | sed 's/[\\&#]/\\&/g')
    tmp_ini=$(mktemp "${HOME}/.trashcan-models.ini.XXXXXX")
    sed -E "s#^((model|mmproj)[[:space:]]*=[[:space:]]*).*(/models/)#\1${home_esc}\3#" \
        "${SCRIPT_DIR}/trashcan-models.ini" > "${tmp_ini}"
    mv -f "${tmp_ini}" "${HOME}/.trashcan-models.ini"
    mkdir -p "${HOME}/models"
}

install_optional_server_service() {
    [ "${ENABLE_SERVER_SERVICE}" -eq 1 ] || return 0

    # FIX-14: optional router ⟷ display-manager coupling
    local dm="" couple_unit="" couple_svc=""
    sudo install -m 755 "${SCRIPT_DIR}/trashcan-mode" /usr/local/bin/trashcan-mode
    if [ "${HEADLESS_AI}" -eq 1 ]; then
        dm=$(systemctl show -p Id --value display-manager.service 2>/dev/null)
        [ -n "${dm}" ] && [ "${dm}" != "display-manager.service" ] || dm=gdm.service
        couple_unit=$'\n'"Conflicts=${dm}"$'\n'"After=${dm}"
        couple_svc=$'\n'"ExecStopPost=+/usr/local/bin/trashcan-mode --on-llama-stop"
        echo "[+] Installing trashcan-llama.service coupled to ${dm} (headless AI mode)..."
    else
        echo "[+] Installing trashcan-llama.service (auto-start router on port 8080)..."
    fi
    sudo tee /etc/systemd/system/trashcan-llama.service >/dev/null <<EOF
[Unit]
Description=TrashCanAI OpenAI Model Router Server (port 8080)
After=network-online.target trashcan-performance.service trashcan-thermal.service
Wants=network-online.target trashcan-thermal.service${couple_unit}

[Service]
Type=simple
User=${USER}
WorkingDirectory=${HOME}
ExecStart=${HOME}/serve.sh ${HOME}/.trashcan-models.ini
Restart=on-failure
RestartSec=5${couple_svc}

[Install]
WantedBy=multi-user.target
EOF
    sudo systemctl daemon-reload

    if [ "${HEADLESS_AI}" -eq 1 ]; then
        sudo /usr/local/bin/trashcan-mode boot ai
        # Never switch modes from inside this run: starting the router now would
        # end the desktop session — and this script with it if run from GNOME.
        echo "    [!] Not switching now. When ready (safe from GNOME too — runs outside the session):"
        echo "          trashcan-mode ai          (already in AI mode? apply new config: trashcan-mode restart)"
        echo "        Takes effect automatically on next boot."
        return 0
    fi

    # Coupling removed (re-run without --headless-ai): restore desktop boot target
    if [ "$(systemctl get-default 2>/dev/null)" = "multi-user.target" ] && [ -n "$(systemctl show -p Id --value display-manager.service 2>/dev/null)" ]; then
        echo "    Coupling not requested; boot target left as $(systemctl get-default). Desktop boot: trashcan-mode boot desktop"
    fi
    enable_unit trashcan-llama.service
    if [ "${UNIT_MASKED}" -eq 0 ] && [ "${NEEDS_REBOOT}" -eq 0 ]; then
        sudo systemctl restart trashcan-llama.service || true
    fi
}

download_models() {
    case "${MODEL_MODE}" in
        all)  "${SCRIPT_DIR}/download-models.sh" --all ;;
        core) "${SCRIPT_DIR}/download-models.sh" --core ;;
        skip) echo "[+] Skipping model downloads (--skip-models)." ;;
        prompt)
            if [ "${ASSUME_YES}" -eq 1 ]; then
                echo "[+] Non-interactive default: skipping model downloads (pass --all-models or --core-models)."
            else
                "${SCRIPT_DIR}/download-models.sh"
            fi
            ;;
    esac
}

print_summary() {
    echo ""
    echo "======================================================================"
    echo "               TrashCanAI Setup Complete (profile: ${PERF_PROFILE})"
    echo "======================================================================"
    if [ "${NEEDS_REBOOT}" -eq 1 ]; then
        echo "[!] REBOOT REQUIRED: kernel parameters updated for amdgpu Vulkan."
        echo "    After reboot, verify dual GPUs with: vulkaninfo --summary"
    else
        echo "[+] Active Vulkan GPUs:"
        vulkaninfo --summary 2>/dev/null | grep -E "deviceName|driverName|driverInfo" || echo "    Run vulkaninfo --summary to inspect."
    fi
    echo "[+] llama-server version:"
    "${HOME}/llama.cpp/build/bin/llama-server" --version 2>&1 | head -n 3 || true
    echo "[+] Thermal: $(trashcan-thermal --status 2>/dev/null | head -n 1)"
    echo ""
    echo "Daily commands:"
    echo "  Start OpenAI router:   ~/serve.sh"
    echo "  Live power/GPU HUD:    sudo trash-top"
    echo "  Thermal status/log:    trashcan-thermal --status ; tail -f /var/log/trashcan-thermal.log"
    echo "  Local/LAN CLI test:    TRASH_AI_HOST=<macpro-ip> trash-ai status"
    echo "======================================================================"
}

main() {
    parse_args "$@"
    verify_bundle
    inspect_hardware
    resolve_profile
    configure_amdgpu_kernel
    install_packages
    configure_persistent_journal
    install_thermal_service
    install_performance_service
    build_llama_cpp
    install_user_tools
    install_optional_server_service
    download_models
    print_summary
}

main "$@"
