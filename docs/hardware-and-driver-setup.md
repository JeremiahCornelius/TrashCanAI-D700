# Hardware & Driver Setup Guide: Dual FirePro D700 on Debian / Ubuntu Server

This guide details the manual steps required to unlock Vulkan compute on AMD FirePro D700 GPUs (GCN 1.0 / Southern Islands / Tahiti XT, 6 GB each; the same steps apply to the D300/D500) and compile an optimized inference engine that avoids Ivy Bridge `Illegal instruction` crashes. It also covers keeping the shared thermal core under control during sustained inference. *(For automated provisioning, use [`scripts/restore-trashcan.sh`](../scripts/restore-trashcan.sh).)*

---

## Step 1: Switch from Legacy `radeon` to Modern `amdgpu` Kernel Driver

By default, the Linux kernel binds GCN 1.0 (Southern Islands) hardware to the legacy `radeon` driver, which lacks Vulkan support. Configure the kernel to bind Tahiti GPUs to `amdgpu` instead.

### 1.1 Edit GRUB Defaults
Edit `/etc/default/grub`:
```bash
sudo nano /etc/default/grub
```

Find `GRUB_CMDLINE_LINUX_DEFAULT` and add `radeon.si_support=0 amdgpu.si_support=1`:
```bash
GRUB_CMDLINE_LINUX_DEFAULT="radeon.si_support=0 amdgpu.si_support=1"
```

Create `/etc/modprobe.d/amdgpu.conf` so modules load with the same flags inside initramfs:
```bash
sudo tee /etc/modprobe.d/amdgpu.conf > /dev/null <<EOF
options amdgpu si_support=1
options radeon si_support=0
EOF
```

Add your user to the `video` and `render` groups:
```bash
sudo usermod -aG video,render "$USER"
```

### 1.2 Update Bootloader and Reboot
```bash
sudo update-grub
sudo update-initramfs -u
sudo reboot
```

---

## Step 2: Verify GPU Driver and Vulkan Support

After rebooting, verify `amdgpu` and Mesa RADV Vulkan.

### 2.1 Check Kernel Driver in Use
```bash
lspci -nnk | grep -EA3 "VGA|3D"
```
Both AMD FirePro D700 cards should display:
```text
Subsystem: Apple Inc. FirePro D700 [106b:0127]   (and [106b:0128] on the second card)
Kernel driver in use: amdgpu
Kernel modules: radeon, amdgpu
```

### 2.2 Install Mesa Vulkan, Monitoring Tools, and Build Essentials
```bash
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
    radeontop \
    python3-rich \
    python3-psutil \
    htop \
    nvtop \
    lm-sensors \
    stress-ng \
    util-linux
```
*(On Debian 13+/Forky every package installs under the same name.)*

### 2.3 Verify Vulkan Detection
```bash
vulkaninfo --summary
```
Verify that **two Vulkan discrete devices** (`RADV TAHITI`) are reported with Vulkan 1.3 support.

Note the enumeration order: Vulkan device order is not DRM card order. On MacPro6,1, `Vulkan0` is usually the display GPU (`06:00.0`, `card1`):
```bash
vulkaninfo | grep -E 'deviceName|pciBus'
```

---

## Step 3: Compiling `llama.cpp` for Ivy Bridge + Vulkan

### 3.1 The Ivy Bridge Instruction Trap
The Intel Xeon E5-2697 v2 is based on Ivy Bridge:
* **Supported**: SSE4.1, SSE4.2, AVX, F16C.
* **Not Supported**: AVX2, FMA3, BMI2, AVX-512.

Prebuilt x86-64-v3 binaries crash immediately with:
```text
Illegal instruction (core dumped)
```

### 3.2 Building from Source
```bash
cd ~
git clone https://github.com/ggml-org/llama.cpp.git
cd llama.cpp
mkdir build && cd build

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

cmake --build . --config Release -j6
```
*`GGML_NATIVE` defaults to `ON`, which ignores the explicit ISA flags. With `NATIVE=OFF`, every ISA defaults to `ON` (including AVX2, FMA and BMI2), so state them all.*

*Use `-j6` (half the physical cores), not `-j"$(nproc)"`. The Vulkan shader generator spawns its own threads regardless of `-j`, and a 24-thread build on the single shared thermal core runs hot. `restore-trashcan.sh` pins the build to one logical CPU per physical core with `taskset`, and pauses it (SIGSTOP) at 82 °C and resumes it at 68 °C (`--jobs`, `--build-pause-temp`, `--build-resume-temp`).*

### 3.3 Boot-Time Performance Tuning
To keep clocks, Transparent Huge Pages (THP), and cooling deterministic across reboots:
* CPU governor: `performance`
* AMD GPU DPM level: `auto` (`/sys/class/drm/card*/device/power_dpm_force_performance_level`). Forcing `high` pins both D700s at 850 MHz core / 1370 MHz memory even at idle and adds substantial heat to the shared thermal core, with no inference gain.
* Transparent Huge Pages: `/sys/kernel/mm/transparent_hugepage/enabled` = `always` and `defrag` = `defer+madvise` (+60% Pure CPU throughput on 14B, without direct-compaction stalls)
* Apple SMC cooling: owned by `trashcan-thermal` *(Step 3.5)*, which raises the `fan1_min` floor. On kernel 7.x the applesmc attributes live under `/sys/devices/platform/applesmc.768/hwmon/hwmonN/` (`fan1_min`, `fan1_target`; no `fan1_manual`). The governor discovers the path.

[`scripts/restore-trashcan.sh`](../scripts/restore-trashcan.sh) installs `/usr/local/bin/trashcan-set-perf` and `trashcan-performance.service` automatically. Choose the profile with `--perf-profile conservative|balanced|max` (default `balanced`; `max` restores DPM `high`).

### 3.4 Verify Multi-GPU Vulkan Execution
```bash
GGML_VK_MAX_NODES_PER_SUBMIT=10 \
~/llama.cpp/build/bin/llama-cli \
    -m ~/models/qwen2.5-coder-1.5b-instruct-q8_0.gguf \
    -p "Hello, world!" \
    -ngl 99 \
    --split-mode layer \
    --tensor-split 1,1 \
    -fa off
```
Look for two Vulkan devices (`AMD RADV TAHITI`) in startup logs.

*On Southern Islands, dual-GPU layer split needs `GGML_VK_MAX_NODES_PER_SUBMIT=10`. Without it, submissions exceed amdgpu's 10 s gfx job timeout, and the kernel logs `ring gfx timeout` and the process dies with `vk::DeviceLostError` (ggml-org/llama.cpp#21724). For the router, set it in a systemd drop-in: `sudo systemctl edit trashcan-llama`, then `Environment=GGML_VK_MAX_NODES_PER_SUBMIT=10`. Single-GPU runs (`--split-mode none --main-gpu 0`) don't need it.*

### 3.5 Thermal Governor (`trashcan-thermal`)
The CPU and both GPUs share one heatsink and one fan (max 1900 rpm). [`scripts/trashcan-thermal`](../scripts/trashcan-thermal), installed as `trashcan-thermal.service`:
* **Fan curve:** drives the SMC `fan1_min` floor from the hottest CPU package or GPU die: 1300 rpm at or below 55 °C, rising linearly to 1900 rpm at 70 °C. It rises immediately and steps down only after 20 s, and the SMC keeps automatic control above the floor.
* **GPU emergency (≥ 90 °C):** pauses the `llama-*` processes holding that GPU open (SIGSTOP) and resumes them once the GPU is ≤ 76 °C, after at least 30 s. *Do not switch DPM levels under load: on SI, forcing DPM `low` mid-job collapses clocks and triggers a ring timeout.*
* **CPU emergency:** caps `intel_pstate` `max_perf_pct` at coretemp `high` + 6 °C (85 °C on the E5-2697 v2).
* **Logging:** writes one fsync'd line every 2 s to `/var/log/trashcan-thermal.log`, so the readings before a hard power-off survive it.
* **Other fan daemons:** stops conflicting fan daemons (`mbpfan`, `macfanctld`). `mbpfan` drives the fan from coretemp only and ignores GPU heat.

```bash
sudo trashcan-thermal --selftest     # proves fan1_min actually moves the fan
trashcan-thermal --status            # live readings + every valid SMC sensor
```
Overrides go in `/etc/default/trashcan-thermal.local` (for example `T_HIGH=70`, `GPU_EMERG=90`, `FAN_FLOOR=1300`).

### 3.6 AI / Desktop Mode Switching (`trashcan-mode`)
Running headless while serving frees ~1.2 GB VRAM on the display GPU and removes compositor contention on its gfx ring: 7B generation rises from 16.6 to 21.4 tok/s. [`scripts/trashcan-mode`](../scripts/trashcan-mode), installed with `restore-trashcan.sh --enable-server-service --headless-ai`, couples the router to the display manager (`Conflicts=`/`After=`, plus an `ExecStopPost=` hook that restores the desktop after a deliberate stop):
```bash
trashcan-mode ai              # stop GDM, (re)start the router with VRAM free
trashcan-mode desktop         # stop the router, start GDM
trashcan-mode restart         # restart the router without bringing the desktop back
trashcan-mode status          # mode, boot target, coupling, per-GPU VRAM
trashcan-mode boot ai|desktop # default mode at boot
```
Switches run as a transient systemd unit, so they're safe to issue from inside the GNOME session they end.

