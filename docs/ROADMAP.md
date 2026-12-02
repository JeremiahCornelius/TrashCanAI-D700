# TrashCanAI-D700 roadmap

Fork: github.com/JeremiahCornelius/TrashCanAI-D700 (GPL-3.0). Milestones run in order; each closes on its own success criteria before the next opens. Tag names for unreleased milestones are proposed.

## Hardware

- **Production node:** Mac Pro 6,1, Xeon E5-2697 v2, 2x FirePro D700 6 GB. Stays in a working state; it receives only released milestones.
- **Lab node:** a second Mac Pro 6,1 with D700s (arriving). Hardware milestones and other experiments run here first. A change is promoted to production only after it passes on the lab node.

## Released

- `v0.1-d700`: first D700 working state.
- `v0.2-d700`: first D700 milestone; README milestone.
- `v0.2.1-d700`: README thermal-warning note.

## 1. Interim revision (proposed tag `v0.3-d700`)

Scope is fixed to the 8 review findings already agreed (trash-ai SSH auto-start via `trashcan-mode`, benchmark.py defaults, remote-setup alignment or retirement, atomic and SHA-256-verified downloads, README, CodeQL plus ShellCheck workflow, license, trash-ai model table and API key), plus the adopted mnejmantowicz items (per-preset samplers, Qwen3-8B preset, MoE experiment, verified model entries).

No optimization work is in this milestone.

## 2. System-management profile (proposed tag `v0.4-d700`)

Moves from a home-directory layout to an administered system layout.

| What | Location |
|---|---|
| llama.cpp source and build tree | `<projectdir>/build/` in the user's clone (git-ignored, persistent) |
| llama.cpp binaries, libraries, examples | **`/opt/llama.cpp`** (custom system package, per FHS/LSB `/opt/<package>`), `root:root`, read-only to the service |
| Config (`models.ini`, `api-key`) | **`/etc/opt/trashcan/`** (FHS `/etc/opt/<package>`) |
| Models | `/var/lib/llm/models` (2775 `llm:llm`, setgid) |
| Utilities (`trash-serve`, `trash-models`, `trash-top`, `gpu-matrix`, ...) | `/usr/local/bin`, without `.py`/`.sh` suffixes; the shebang does the invocation |

Decided:

- **Build and install ownership.** The logged-in user runs the installer and the build, with `sudo` only for privileged steps. llama.cpp is cloned and built under `<projectdir>/build/`, then installed with `sudo cmake --install` into `/opt/llama.cpp`, owned `root:root`. The `llm` service account runs the binaries but can't modify them.
  - Not `/tmp`: on Debian 13 and later `/tmp` is a RAM-backed tmpfs, emptied at reboot and aged out by systemd, so a failed or paused build couldn't be inspected or resumed. A persistent tree in the project directory lets a re-run continue the incremental build.
  - `build/` is added to `.gitignore`.
  - The thermal-guarded build (job cap, `taskset`, pause/resume) is unchanged; it runs as the user.
  - Shared libraries are kept (not a static build), so `libllama`/`libggml*` stay separately inspectable, replaceable and debuggable. Installed binaries find them through the install RPATH: `-DCMAKE_INSTALL_RPATH='$ORIGIN/../lib'` (relative, so the tree is relocatable; no `ld.so.conf.d` entry). The installer verifies with `ldd` that no `/opt/llama.cpp/bin` binary has a `not found` library and that none resolves into the build tree.
- **Config in `/etc/opt/trashcan`.** Kept separate from `/etc` proper, per FHS for `/opt` packages. `api-key` is `root:llm 0640`; `models.ini` is `root:llm 0644` (approved).
- **Models stay in `/var/lib/llm/models`,** not `/var/opt/trashcan`. The model store is meant to be shared with other applications and containers on the host, so it is not owned by this package's namespace. `/opt/var/lib/llm` was considered and rejected: non-standard, and `/opt` is often on a smaller partition than `/var`.

Also in this milestone:

- `llm` system service account and group own `/var/lib/llm` and run the router service. The polkit rule grants the `llm` group `start` on `trashcan-llama.service`; restore adds the installing user to `llm`.
- `trash-models` re-execs as `llm` for downloads (atomic `.part`, resumable, size check).
- Migration is automatic, with no manual steps: `~/models` is moved (not re-downloaded), `/etc/trashcan` or `~/.trashcan-models.ini` / `~/.trashcan-api-key` move to `/etc/opt/trashcan`, and llama.cpp is rebuilt and installed to `/opt/llama.cpp`.
- Docs (hardware guide Step 1, benchmark guide, model strategy) change in the same commit as the scripts. This includes the `trashcan-mode hold/resume` replacement for the marker-file router stop/start.

## 3. Optimization plan (proposed tag `v0.5-d700`)

Starts only after `v0.4-d700` ships. Basis: [engine-evaluation-radiance-basalt.md](engine-evaluation-radiance-basalt.md) (Radiance and Basalt-AMD can't use GFX6; llama.cpp + Vulkan stays the engine). No fork of llama.cpp; everything is configuration plus a harness.

Expected outcome, unverified until measured: roughly 1.3–2x decode on code and structured workloads via speculative decoding, close to 1x on others.

1. **Roofline baseline first.** For each model, efficiency ≈ tok/s × (bytes read per token) ÷ 264 GB/s per D700. At or above about 60%, kernel work is off the table. Well below 50%, profile the specific Vulkan shaders and pursue fixes upstream in ggml-vulkan, not in a fork.
2. **Draft-on-second-card presets.** Target on card 0 (`-dev Vulkan0 -sm none`); same-tokenizer draft model on card 1 (`-md ... --device-draft Vulkan1 --draft-max 8 --draft-min 1`). Measure acceptance rate per workload.
3. **MTP presets** for models that ship MTP heads (the pinned build supports them).
4. **MoE placement presets.** Attention and shared weights on card 0; some layers' experts on card 1 via `-ot`; the rest on the CPU via `--n-cpu-moe`. CPU settings: `--threads 12`, `--threads-batch 24`, `--mlock`.
5. **KV and prefix reuse.** `-ctk/-ctv q8_0`, `--cache-reuse`, slot save/restore for agent workloads.
6. **`trash-tune` harness** (idempotent, re-runnable, installs to `/usr/local/bin`). Per model, it sweeps draft on/off, `--draft-max`, the `-ot` and `--n-cpu-moe` splits, and KV type with `llama-bench` / `llama-speculative`. It records tok/s and acceptance, then writes the winning settings into `/etc/opt/trashcan/models.ini`.
7. **Workload routing.** Speculative presets for code and structured output, plain presets for creative chat, through the llama-server router.

Optional, bounded: a Radiance `--no-hip` CPU-only benchmark against trash-heavy's 2.5 tok/s CPU baseline. Adopt only on a clear win.

Deferred, not scheduled: a fork-level adaptive per-expert VRAM cache. Revisit only if `trash-tune` shows MoE models are the bottleneck worth paying for.

## 4. Blackmagic eGPU on the lab node (proposed tag `v0.6-d700`)

Starts after `v0.5-d700`, on the lab node. Hardware: Blackmagic eGPU (Radeon Pro 580, Polaris/gfx803, 8 GB, 36 CUs, 5.5 TFLOPS, own PSU and cooling), connected through Apple's Thunderbolt 3 to Thunderbolt 2 adapter. Units are available used for around 150 USD.

Rationale:
- 8 GB of VRAM, 2 GB more than a D700.
- A third, independent device for a draft model or a separate always-on model.
- Its heat stays outside the Mac Pro's shared thermal core.

Not expected: a per-byte speed change. It's the same shader class as the D700s (no packed FP16, no integer dot products, no matrix cores), and it doesn't reopen Radiance or Basalt (they need RDNA3/4; ROCm has dropped gfx803).

Bring-up and acceptance:
1. Connect before boot; authorize with `boltctl`; confirm amdgpu initializes cleanly and RADV lists the card, with no "gpu post error"-class failures across repeated cold boots.
2. Device selection by PCI address (`GGML_VK_VISIBLE_DEVICES` or per-preset `-dev`), so the eGPU can never renumber the D700s.
3. `trashcan-thermal` and `trash-top`: exclude the eGPU from the D700 thermal-core logic and give it its own sensor entry.
4. Presets, measured with `trash-tune`:
   - a single-card `-sm none` preset on the eGPU;
   - the eGPU as `--device-draft` for the v0.5 speculative presets, freeing D700 #2 for a second model.
5. Measure model-load time over Thunderbolt 2, and decode on eGPU-resident models, against the D700 baselines.
6. Stability soak under sustained load before anything is promoted to production.

Known risks:
- Blackmagic doesn't support Thunderbolt 2 hosts or the adapter.
- Linux Thunderbolt hot-plug on Mac firmware is unreliable.
- Splitting a single model's layers between the eGPU and the D700s isn't a goal (it adds per-token latency over the Thunderbolt link).

## 5. Modern Radeon eGPU (prospective, unscheduled)

A later candidate: an RDNA3/4 card in a Thunderbolt 3 enclosure on the lab node. It brings packed FP16, integer dot products and cooperative-matrix support in llama.cpp Vulkan, and likely 16 GB or more of VRAM. It also partly reopens the engine evaluation: Radiance's GPU path (ROCm/HIP) could apply to that card alone.

Open questions before scheduling:
- Does ROCm work over Thunderbolt here (PCIe atomics)?
- Can the firmware map a large card's memory window without Above 4G decoding or Resizable BAR (`pci=realloc` / `hpmemsize`)?
- Basalt-AMD stays excluded: it requires gfx1201 and AVX2.
