# TrashCanAI-D700: Reviving the 2013 Mac Pro ("Trash Can") as a Local AI Node

Turning an inexpensive 2013 Apple Mac Pro (`MacPro6,1`, dual FirePro D700 / 64 GB ECC DDR3) into an optimized, OpenAI-compatible local AI server, monitoring dashboard (`trash-top`), CLI workflow (`trash-ai`), and IDE coding assistant on Debian or Ubuntu Server.

> **Credit:** This is a fork of Zachary Powell's [**TrashCanAI**](https://github.com/devwithzachary/TrashCanAI). The driver path, the Ivy Bridge build approach, the model router, `trash-top`, `trash-ai` and the benchmark methodology are his work. Many thanks to Zachary for publishing it, and for permission to release this fork under the GPL.

---

## Why This Fork

The upstream project targets the **FirePro D500** (3 GB per GPU). On **FirePro D700** machines (Tahiti XT, 6 GB per GPU) the same setup ran into heat, multi-GPU stability and hard-coded hardware assumptions. This fork keeps the upstream design and adds what a D700 node needs to run sustained inference reliably:

* **Thermal governor (`trashcan-thermal`)**: drives the shared fan from CPU *and* GPU temperatures, pauses GPU jobs instead of switching clocks under load, and keeps a crash-survivable thermal log.
* **Headless AI / desktop modes (`trashcan-mode`)**: stops the desktop while serving (+29% generation on 7B, ~1.2 GB VRAM freed) and brings it back on demand.
* **Southern Islands fixes**: correct Ivy Bridge ISA flags (`GGML_NATIVE=OFF`), GPU DPM `auto` by default, the dual-GPU submission workaround (`GGML_VK_MAX_NODES_PER_SUBMIT`), and flash attention off.
* **Hardware-aware `trash-top`**: detects the GPU model, VRAM and Vulkan order instead of assuming D500s, and adds a thermal & mode panel.
* **Hardened router (`serve.sh`)**: no longer truncates its preset file, refuses to start on an empty preset, and supports an optional API key (yet untested).
* **Safer provisioning (`restore-trashcan.sh`)**: thermal-guarded build, selectable performance profiles, persistent journal, `mbpfan` handling, and idempotent re-runs.

**Tested on Debian 13+ (Forky)**, kernel 7.3, Mesa 26.2 RADV. Ubuntu Server 24.04 LTS+ uses the same packages and systemd layout and is expected to behave identically, but is **untested**.

---

## Hardware Architecture
* **System**: Apple Mac Pro Late 2013 (`MacPro6,1`)
* **CPU**: 12-Core / 24-Thread Intel Xeon E5-2697 v2 @ 2.7 GHz (Ivy Bridge-EP, 130 W TDP, 30 MB L3)
* **System RAM**: 64 GB Quad-Channel DDR3-1866 ECC (~45–55 GB/s sustained bandwidth)
* **GPUs**: Dual AMD FirePro D700 (Tahiti XT, GCN 1.0 / Southern Islands, 6 GB GDDR5 each = 12 GB total VRAM, ~264 GB/s per GPU). D300/D500 machines use the same driver path.
* **Cooling**: One shared thermal core, one fan (max 1900 rpm) for the CPU and both GPUs
* **Host OS**: Debian 13+ (Forky), tested; Ubuntu Server (`24.04 LTS`+), expected equivalent but untested

---

## Why Stock Tools Fail (And How This Setup Fixes It)

1. **No ROCm on GCN 1.0**: ROCm dropped Southern Islands (`gfx600`) years ago. Instead of ROCm, enabling Mesa's open-source **`RADV` Vulkan** driver provides full dual-GPU compute acceleration.
2. **Legacy `radeon` Kernel Driver Default**: Debian and Ubuntu bind Tahiti/GCN 1.0 GPUs to `radeon` by default, which has zero Vulkan support. Switching GRUB/modprobe to **`amdgpu.si_support=1 radeon.si_support=0`** unlocks dual-GPU Vulkan 1.3.
3. **Ivy Bridge `AVX2` Trap (`SIGILL`)**: The E5-2697 v2 supports **`AVX` + `F16C`** but **not** `AVX2`, `FMA3` or `BMI2`. Prebuilt x86-64-v3 binaries crash with `Illegal instruction (core dumped)`. Compiling `llama.cpp` with explicit Ivy Bridge + Vulkan flags **and `GGML_NATIVE=OFF`** resolves this completely. *(With the default `GGML_NATIVE=ON`, the explicit flags are silently ignored.)*
4. **System Performance Bottlenecks**: Setting CPU cores to `performance`, leaving AMD DPM on `auto`, and enabling Linux **Transparent Huge Pages (`always`)** (which alone lifted Pure CPU 14B generation by +60%) keep sustained performance deterministic. Forcing DPM `high` pins both GPUs at full clocks even at idle and overloads the shared thermal core.
5. **One Fan, Three Heat Sources**: Generic Mac fan daemons such as `mbpfan` steer the fan from CPU temperature only, so GPU load never raises it. `trashcan-thermal` drives the SMC fan floor from the hottest CPU or GPU reading.
6. **Southern Islands Multi-GPU Timeouts**: A dual-GPU layer split can exceed amdgpu's 10 s job timeout (`ring gfx timeout` → `vk::DeviceLostError`). `GGML_VK_MAX_NODES_PER_SUBMIT=10` keeps submissions short. Models that fit one 6 GB card run single-GPU by default.

---

## Quick Start (Fresh Debian 13+ / Ubuntu 24.04+)

Clone this repository on your 2013 Mac Pro and run the all-in-one restore script as your regular `sudo`-capable user (not as `root`):

```bash
git clone https://github.com/JeremiahCornelius/TrashCanAI-D700.git ~/TrashCanAI-D700
cd ~/TrashCanAI-D700
./scripts/restore-trashcan.sh --all-models --pin-llama
sudo reboot
```

Options:
* `--all-models`: Download all 7 curated GGUF models (~39 GB total)
* `--core-models`: Download core 1.5B, 3B, 7B, and Moondream2 Vision weights (~12 GB)
* `--skip-models`: Skip model downloads
* `--pin-llama`: Pin `llama.cpp` to verified commit `0f35d6d7b`
* `--enable-server-service`: Install/enable a boot-time systemd service for port `8080`
* `--headless-ai`: With `--enable-server-service`, couple the router to the display manager and boot headless *(see [Startup Modes](#startup-modes-ai-node-or-desktop))*
* `--perf-profile conservative|balanced|max`: Boot-time tuning (default `balanced`: `performance` governor, DPM `auto`, THP `always`; `max` restores upstream DPM `high`)
* `--jobs N`: Build parallelism (default: half the physical cores)
* `--build-pause-temp C` / `--build-resume-temp C`: Thermal guard for the build (default pause at 82 °C, resume at 68 °C); `--no-thermal-guard` disables it
* `--fan-floor RPM`: SMC fan floor used by `trashcan-thermal` (default `1300`)
* `--keep-mbpfan`: Leave `mbpfan` in charge of the fan (governor keeps emergency protection and logging only)
* `-y, --yes`: Non-interactive

---

## Startup Modes (AI Node or Desktop)

The Mac Pro can serve models with or without its desktop running. The display GPU also drives GNOME, so running headless frees ~1.2 GB of its VRAM and removes compositor contention (7B: **21.4 vs 16.6 tok/s** generation).

| Install | At boot | Switch at any time |
| :--- | :--- | :--- |
| `--enable-server-service` | Desktop **and** router run together | `sudo systemctl stop/start trashcan-llama` |
| `--enable-server-service --headless-ai` | Headless: router up, display manager off | `trashcan-mode desktop` / `trashcan-mode ai` |

With `--headless-ai`, `trashcan-llama.service` and the display manager exclude each other: starting either stops the other, and a deliberate router stop brings the desktop back. Router crashes and system shutdowns never bounce the desktop.

```bash
trashcan-mode ai              # stop the desktop, (re)start the router with VRAM free
trashcan-mode desktop         # stop the router, start the desktop
trashcan-mode restart         # restart the router without bringing the desktop back
trashcan-mode status          # current mode, boot target, coupling, per-GPU VRAM
trashcan-mode boot ai         # boot headless with the router (default with --headless-ai)
trashcan-mode boot desktop    # boot to the desktop, router on demand
```
Switches run outside your login session, so they're safe to issue from a terminal inside the GNOME session they end.

---

## Included Tools & Workflows

### 1. Model Router Server ([`scripts/serve.sh`](scripts/serve.sh) & [`scripts/trashcan-models.ini`](scripts/trashcan-models.ini))
Runs `llama-server --models-preset ~/.trashcan-models.ini --models-max 1` on port `8080`, automatically loading and swapping each task's tuned GPU/CPU split:

| Preset Name | Model | Hardware Strategy | Speed (`pp512 / tg128`) |
| :--- | :--- | :--- | :--- |
| `trash-fast` | Qwen 2.5 Coder 1.5B (`Q8_0`) | 100% single D700 Vulkan | *not yet measured* |
| `trash-social` | Qwen 2.5 3B (`Q4_K_M`) | 100% single D700 Vulkan | *not yet measured* |
| `trash-code` | Qwen 2.5 Coder 7B (`Q4_K_M`) | 100% single D700 28/28L, FA off | **159.6 / 21.4 tok/s** (headless) |
| `trash-deep` | Qwen 2.5 Coder 14B (`Q4_K_M`) | Hybrid ~20L single D700 + Xeon THP *(dual-D700 full offload documented in the preset file)* | *not yet measured* |
| `trash-heavy` | Qwen 2.5 Coder 32B (`Q4_K_M`) | 64 GB ECC Pure CPU (`-ngl 0 -t 12` THP) | **9.06 / 2.53 tok/s** |
| `trash-vision` | Moondream2 (`F16` + `mmproj`) | Single D700 Vulkan + Vicuna template | *not yet measured* |

*Upstream D500 figures for every preset are kept in [`docs/benchmarks.md`](docs/benchmarks.md) for reference.*

Start on the Mac Pro:
```bash
~/serve.sh
```
*(Or, with the service installed: `trashcan-mode ai`.)* To require an API key, create `~/.trashcan-api-key` (`umask 077; openssl rand -hex 32 > ~/.trashcan-api-key`) and restart the router; the startup banner shows the auth state. Either way, restrict port `8080` to your LAN.

### 2. Live Telemetry HUD (`trash-top` / [`scripts/dashboard.py`](scripts/dashboard.py))
Monitors Xeon cores, 64 GB DDR3, both FirePro GPUs' load/VRAM/clocks (`radeontop`), loaded router model/slot `/metrics`, and **live hardware wattage + efficiency (`tok/s/W`, `J/tok`)** via **Intel RAPL** and **Apple SMC** (`sudo` required by Linux sysfs). In this fork, nothing is hard-coded:
* **GPU detection**: model name (D300/D500/D700) from the PCI subsystem, VRAM size from sysfs, and **Vulkan index from `vulkaninfo`**. Panels are ordered and labelled by Vulkan index (on MacPro6,1, `Vulkan0` is usually `card1`), with DRM card, PCI address, display/headless role and DPM level.
* **Model placement in plain terms**: "all layers on single GPU Vulkan0 (card1)", "layer split (1,1) over 2 GPUs", "hybrid", or "Pure CPU", including `GGML_VK_VISIBLE_DEVICES` and `GGML_VK_MAX_NODES_PER_SUBMIT` read from the process environment.
* **Thermal Governor & Mode panel**: fan rpm, floor and SMC target; governor and emergency state, with any paused processes flagged in red; the hottest SMC sensor; and AI vs desktop mode.
* **Discovered, not assumed**: radeontop buses, router port, RAM size, and the SMC key directory (platform or hwmon, which varies by kernel).
```bash
sudo trash-top
# Optional raw rail inspection:
sudo trash-top --probe-power
```

### 3. CLI Task Helper (`trash-ai` / [`scripts/trash-ai`](scripts/trash-ai))
Zero-dependency Python CLI routing everyday tasks cleanly to your Mac Pro router:
```bash
export TRASH_AI_HOST=<mac-pro-ip>

trash-ai status
trash-ai spellcheck "their are too many cable on teh desk"
trash-ai hashtag --caption "Reviving a 2013 Mac Pro for local AI"
trash-ai code --file src/Main.kt --lines 10-65 "Review this Compose layout"
trash-ai alt-text --html screenshot.jpg
```
*(Optional: set `TRASH_AI_SSH_TARGET=user@<mac-pro-ip>` to let `trash-ai` start `trashcan-llama.service` over SSH if the router isn't running yet. The node's own presets are used; nothing is copied from the workstation. The SSH user needs a polkit or sudoers rule allowing `start` on that one unit (see the `trash-ai` docstring). With the headless coupling installed, this stops the desktop, as `trashcan-mode ai` does. `trash-ai` does not send an API key yet.)*

### 4. Thermal Governor (`trashcan-thermal` / [`scripts/trashcan-thermal`](scripts/trashcan-thermal))
> **NOTE:** Upstream's defaults (GPU DPM forced high on both cards) do not account for GPU heat in fan control. On D700 machines, especially with a CPU-only fan daemon such as `mbpfan`, this WILL CAUSE SMC-triggered thermal shutdowns. Sustained operation near thermal limits can damage GPU adhesion to heat-sinks and also shorten hardware life.

Installed as `trashcan-thermal.service`:
* **Fan curve:** raises the SMC fan floor from the hottest CPU package or GPU die, from 1300 rpm at 55 °C to 1900 rpm at 70 °C.
* **GPU emergency (90 °C):** pauses the `llama-*` processes holding the hot GPU open, rather than switching DPM under load (which hangs Southern Islands), and resumes them once it has cooled.
* **CPU emergency:** caps the CPU's `intel_pstate` frequency.
* **Logging:** writes a crash-survivable log, `/var/log/trashcan-thermal.log`.

```bash
sudo trashcan-thermal --selftest     # prove the fan responds
trashcan-thermal --status            # live readings + all valid SMC sensors
```

### 5. Recovery & Validation
* [`scripts/trashcan-recover.sh`](scripts/trashcan-recover.sh): stabilises a node that powers off under load. It disables the performance and server services, sets DPM back to `auto`, runs the fans at max, makes the journal persistent, installs the governor, and writes a diagnostic report saying whether the last boot ended in a hard power cut.
* [`scripts/gpu-matrix.sh`](scripts/gpu-matrix.sh): one-variable-per-test Vulkan matrix covering each GPU alone, flash attention, DPM and split settings. It reports the Vulkan ↔ PCI ↔ card mapping, kernel ring-timeout messages and peak temperatures. Run it after any driver, Mesa or `llama.cpp` change.

---

## Documentation
* [`docs/hardware-and-driver-setup.md`](docs/hardware-and-driver-setup.md): Step-by-step `amdgpu` GRUB/modprobe, Vulkan `RADV`, and Ivy Bridge `llama.cpp` manual setup, plus the thermal governor and AI/desktop modes.
* [`docs/model-strategy.md`](docs/model-strategy.md): 3-Tier model selection strategy across Dual 6 GB VRAM and 64 GB DDR3 RAM.
* [`docs/benchmarks.md`](docs/benchmarks.md): Standardized speed, multimodal vision, and power-efficiency measurements (D700, with upstream D500 reference).
* [`docs/benchmark-setup-guide.md`](docs/benchmark-setup-guide.md): Reproducible multi-platform benchmarking methodology.
* [`docs/android-studio-setup.md`](docs/android-studio-setup.md): Connecting Android Studio / JetBrains IDEs over LAN.

---

## License
Released under the [GNU General Public License v3.0](LICENSE), with the permission of the upstream author. Upstream: [devwithzachary/TrashCanAI](https://github.com/devwithzachary/TrashCanAI).
