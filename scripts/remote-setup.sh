#!/usr/bin/env bash
# ==============================================================================
# TrashCanAI: Minimal Driver + llama.cpp Setup Script for 2013 Mac Pro (MacPro6,1)
# For full one-command setup including systemd tuning, trash-top, serve.sh,
# trash-ai, and GGUF models, see scripts/restore-trashcan.sh.
#
# TrashCanAI-D700 (interim revision): aligned with restore-trashcan.sh so this
# minimal path cannot reintroduce the conditions behind SMC thermal shutdowns
# or a mis-targeted build:
#   * build capped at half the physical cores, niced, pinned one logical CPU
#     per core (was -j$(nproc): 24 threads on the single shared thermal core)
#   * refuses to build without the trashcan-thermal governor running unless
#     TRASHCAN_ALLOW_UNGUARDED=1 (or interactive confirmation)
#   * GGML_NATIVE=OFF with every ISA stated (with the default NATIVE=ON the
#     explicit Ivy Bridge flags are ignored)
#   * ggml-org repository URL; a pinned (detached) checkout is left as is
# ==============================================================================

set -euo pipefail

echo "======================================================================"
echo "          TrashCanAI: 2013 Mac Pro Driver & Compiler Setup            "
echo "======================================================================"

# 1. Hardware Inspection
echo "[+] Checking CPU capabilities..."
CPU_MODEL=$(grep -m1 'model name' /proc/cpuinfo | cut -d: -f2 | xargs)
echo "    CPU Detected: $CPU_MODEL"
if grep -q "avx2" /proc/cpuinfo; then
    echo "    AVX2 Support: YES"
    HAS_AVX2=1
else
    echo "    AVX2 Support: NO (Ivy Bridge detected - custom compile required)"
    HAS_AVX2=0
fi

echo "[+] Checking GPU hardware..."
lspci -nnk | grep -EA3 "VGA|3D" || true

CURRENT_DRIVER=$(lspci -nnk | grep -A2 "VGA" | grep "Kernel driver in use" | head -n1 | awk '{print $5}' || echo "unknown")
echo "    Current Kernel Driver: $CURRENT_DRIVER"

# 2. Kernel Parameter Configuration for amdgpu
if [ "$CURRENT_DRIVER" != "amdgpu" ]; then
    echo ""
    echo "[!] GPUs are currently running on '$CURRENT_DRIVER', not 'amdgpu'."
    echo "[!] Southern Islands (GCN 1.0 / Tahiti) requires enabling amdgpu.si_support=1."
    read -p "    Do you want to apply the kernel parameters and reboot? [y/N]: " -r APPLY_KERNEL
    if [[ "$APPLY_KERNEL" =~ ^[Yy]$ ]]; then
        echo "[+] Updating /etc/default/grub..."
        if ! grep -q "amdgpu.si_support=1" /etc/default/grub; then
            sudo sed -i 's/GRUB_CMDLINE_LINUX_DEFAULT="/GRUB_CMDLINE_LINUX_DEFAULT="radeon.si_support=0 amdgpu.si_support=1 /' /etc/default/grub
        fi

        echo "[+] Creating /etc/modprobe.d/amdgpu.conf..."
        sudo tee /etc/modprobe.d/amdgpu.conf > /dev/null <<EOF
options amdgpu si_support=1
options radeon si_support=0
EOF

        echo "[+] Updating GRUB and initramfs..."
        sudo update-grub
        sudo update-initramfs -u

        echo "[+] Done. System must be rebooted to take effect."
        read -p "    Reboot now? [y/N]: " -r REBOOT_NOW
        if [[ "$REBOOT_NOW" =~ ^[Yy]$ ]]; then
            sudo reboot
        else
            echo "Please reboot manually and re-run this script."
            exit 0
        fi
    else
        echo "Skipping kernel modification. Note: Vulkan will not work under legacy 'radeon' driver."
    fi
fi

# 3. System Dependencies
echo ""
echo "[+] Installing system dependencies and Mesa Vulkan drivers..."
sudo apt update
sudo apt install -y \
    build-essential \
    cmake \
    git \
    pkg-config \
    vulkan-tools \
    libvulkan-dev \
    mesa-vulkan-drivers \
    glslc \
    glslang-tools \
    libshaderc-dev \
    libclblast-dev \
    ocl-icd-opencl-dev \
    curl \
    wget \
    htop \
    nvtop \
    radeontop \
    python3 \
    python3-pip \
    python3-rich \
    python3-psutil

# 4. Vulkan Verification
echo ""
echo "[+] Verifying Vulkan installation..."
if command -v vulkaninfo >/dev/null 2>&1; then
    vulkaninfo --summary || true
else
    echo "[-] vulkaninfo not found or failed."
fi

# 5. Build llama.cpp
echo ""
LLAMA_DIR="$HOME/llama.cpp"
if [ ! -d "$LLAMA_DIR" ]; then
    echo "[+] Cloning llama.cpp into $LLAMA_DIR..."
    git clone https://github.com/ggml-org/llama.cpp.git "$LLAMA_DIR"   # D700: was ggerganov (redirect)
else
    echo "[+] Updating llama.cpp in $LLAMA_DIR..."
    # D700: 'git pull' fails on a pinned (detached) checkout and set -e aborted the run
    cd "$LLAMA_DIR"
    if git symbolic-ref -q HEAD >/dev/null; then
        git pull --ff-only || echo "[!] git pull failed; building the current checkout"
    else
        echo "[+] Pinned checkout ($(git rev-parse --short HEAD)); not pulling"
    fi
fi

cd "$LLAMA_DIR"
mkdir -p build && cd build

echo "[+] Configuring CMake for Ivy Bridge AVX + Vulkan Dual-GPU..."
if [ "$HAS_AVX2" -eq 0 ]; then
    # D700: GGML_NATIVE=OFF so these flags apply; with NATIVE=OFF every ISA
    # defaults ON, so BMI2/AVX512 must be stated too (Ivy Bridge has neither).
    cmake .. \
        -DGGML_VULKAN=ON \
        -DGGML_NATIVE=OFF \
        -DGGML_SSE42=ON \
        -DGGML_AVX=ON \
        -DGGML_AVX2=OFF \
        -DGGML_FMA=OFF \
        -DGGML_F16C=ON \
        -DGGML_BMI2=OFF \
        -DGGML_AVX512=OFF \
        -DCMAKE_BUILD_TYPE=Release
else
    cmake .. \
        -DGGML_VULKAN=ON \
        -DCMAKE_BUILD_TYPE=Release
fi

# D700: thermal preflight. The CPU and both GPUs share one heatsink and fan; an
# all-core build without the governor is the load that triggered SMC shutdowns.
if ! systemctl is-active --quiet trashcan-thermal 2>/dev/null; then
    echo "[!] trashcan-thermal is not running: the fan will not follow build heat."
    if systemctl is-active --quiet mbpfan 2>/dev/null; then
        echo "[!] mbpfan is active and steers the fan from CPU temperature only."
    fi
    echo "    Install it with scripts/restore-trashcan.sh, or scripts/trashcan-recover.sh."
    if [ "${TRASHCAN_ALLOW_UNGUARDED:-0}" != "1" ]; then
        read -p "    Build anyway at reduced parallelism? [y/N]: " -r BUILD_ANYWAY || BUILD_ANYWAY=""
        [[ "$BUILD_ANYWAY" =~ ^[Yy]$ ]] || { echo "Aborting build."; exit 1; }
    fi
fi

# D700: half the physical cores, one logical CPU per core, low priority
# (the Vulkan shader generator spawns its own threads regardless of -j)
PHYS_CORES=$(lscpu -p=CORE,SOCKET 2>/dev/null | grep -v '^#' | sort -u | wc -l || true)   # || true: set -o pipefail
[ "${PHYS_CORES:-0}" -ge 1 ] || PHYS_CORES=$(nproc)
JOBS="${JOBS:-$(( PHYS_CORES / 2 > 0 ? PHYS_CORES / 2 : 1 ))}"
CPULIST=$(lscpu -p=CPU,CORE,SOCKET 2>/dev/null | grep -v '^#' | sort -s -t, -k3,3n -k2,2n -u | head -n "$JOBS" | cut -d, -f1 | paste -sd, - || true)
RUNNER=(nice -n 10)
[ -n "$CPULIST" ] && command -v taskset >/dev/null 2>&1 && RUNNER+=(taskset -c "$CPULIST")

echo "[+] Compiling llama.cpp with -j${JOBS}${CPULIST:+ on CPUs $CPULIST} (was -j$(nproc))..."
"${RUNNER[@]}" cmake --build . --config Release -j"$JOBS"

echo ""
echo "======================================================================"
echo "[✓] Build complete! Executables available in: $LLAMA_DIR/build/bin/"
echo "======================================================================"
"$LLAMA_DIR/build/bin/llama-cli" --version || true

