# TrashCanAI-D700 roadmap

Fork: github.com/JeremiahCornelius/TrashCanAI-D700 (GPL-3.0). Milestones run in order; each closes on its own success criteria before the next opens. Tag names for unreleased milestones are proposed.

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
| llama.cpp binaries, examples, build artifacts | **`/opt/llama.cpp`** (custom system package, per FHS/LSB `/opt/<package>`) |
| Models | `/var/lib/llm/models` (2775 `llm:llm`, setgid) |
| Config (`models.ini`, `api-key`) | `/etc/trashcan/` |
| Utilities (`trash-serve`, `trash-models`, `trash-top`, `gpu-matrix`, ...) | `/usr/local/bin`, without `.py`/`.sh` suffixes; the shebang does the invocation |

- `llm` system service account and group own `/var/lib/llm` and run the router service. The polkit rule grants the `llm` group `start` on `trashcan-llama.service`; restore adds the installing user to `llm`.
- `trash-models` re-execs as `llm` for downloads (atomic `.part`, resumable, size check).
- Migration is automatic, with no manual steps: `~/models` is moved (not re-downloaded) and llama.cpp is rebuilt for `/opt/llama.cpp`.
- Docs (hardware guide Step 1, benchmark guide, model strategy) change in the same commit as the scripts. This includes the `trashcan-mode hold/resume` replacement for the marker-file router stop/start.

Open decisions for this milestone:

- **Build and install ownership under `/opt`.** The earlier plan built llama.cpp in place as `llm`. As a system package, the conventional pattern is: build unprivileged in a staging tree, then `cmake --install` into `/opt/llama.cpp`, owned `root:root` and read-only to the service. `llm` executes the binaries but can't modify them.
- **Strict FHS placement.** Strict FHS puts config for an `/opt` package in `/etc/opt/<pkg>` and its variable data in `/var/opt/<pkg>`. The chosen `/etc/trashcan` + `/var/lib/llm` split is a common Debian-style practice. Keep it unless strict compliance matters.

## 3. Optimization plan (proposed tag `v0.5-d700`)

Starts only after `v0.4-d700` ships. Basis: [engine-evaluation-radiance-basalt.md](engine-evaluation-radiance-basalt.md) (Radiance and Basalt-AMD can't use GFX6; llama.cpp + Vulkan stays the engine). No fork of llama.cpp; everything is configuration plus a harness.

Expected outcome, unverified until measured: roughly 1.3–2x decode on code and structured workloads via speculative decoding, close to 1x on others.

1. **Roofline baseline first.** For each model, efficiency ≈ tok/s × (bytes read per token) ÷ 264 GB/s per D700. At or above about 60%, kernel work is off the table. Well below 50%, profile the specific Vulkan shaders and pursue fixes upstream in ggml-vulkan, not in a fork.
2. **Draft-on-second-card presets.** Target on card 0 (`-dev Vulkan0 -sm none`); same-tokenizer draft model on card 1 (`-md ... --device-draft Vulkan1 --draft-max 8 --draft-min 1`). Measure acceptance rate per workload.
3. **MTP presets** for models that ship MTP heads (the pinned build supports them).
4. **MoE placement presets.** Attention and shared weights on card 0; some layers' experts on card 1 via `-ot`; the rest on the CPU via `--n-cpu-moe`. CPU settings: `--threads 12`, `--threads-batch 24`, `--mlock`.
5. **KV and prefix reuse.** `-ctk/-ctv q8_0`, `--cache-reuse`, slot save/restore for agent workloads.
6. **`trash-tune` harness** (idempotent, re-runnable, installs to `/usr/local/bin`). Per model, it sweeps draft on/off, `--draft-max`, the `-ot` and `--n-cpu-moe` splits, and KV type with `llama-bench` / `llama-speculative`. It records tok/s and acceptance, then writes the winning settings into `/etc/trashcan/models.ini`.
7. **Workload routing.** Speculative presets for code and structured output, plain presets for creative chat, through the llama-server router.

Optional, bounded: a Radiance `--no-hip` CPU-only benchmark against trash-heavy's 2.5 tok/s CPU baseline. Adopt only on a clear win.

Deferred, not scheduled: a fork-level adaptive per-expert VRAM cache. Revisit only if `trash-tune` shows MoE models are the bottleneck worth paying for.
