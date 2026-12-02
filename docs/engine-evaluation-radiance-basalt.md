# Engine evaluation: Radiance and Basalt-AMD on Mac Pro 6,1 (D700)

Date: 2026-12-01
Hardware: Xeon E5-2697 v2 (Ivy Bridge-EP: AVX, F16C; no AVX2/FMA/BMI2), 2x FirePro D700 6 GB (Tahiti, GCN 1.0 / GFX6), Debian Forky.

## Verdict

Neither engine can use the D700s. Keep llama.cpp + Vulkan (RADV) as the GPU engine. Drop Basalt. Radiance CPU-only is an optional, bounded benchmark experiment.

## Hard blocker: no ROCm/HIP on GFX6

- Both engines' GPU paths are ROCm/HIP, which needs the amdkfd compute driver (`/dev/kfd`).
- Mainline `drivers/gpu/drm/amd/amdkfd/kfd_device.c` starts at Kaveri/Hawaii (GFX7). Tahiti and the other Southern Islands chips are absent; no ROCm release has supported GFX6.
- GFX6 is supported for graphics/Vulkan only: Mesa RADV has conformant Vulkan 1.3 on GFX6/GFX7. That's why llama.cpp Vulkan is the right engine for these cards.

## Basalt (github.com/markldn/basalt-amd)

- `main` is unmodified upstream Basalt (NVIDIA Blackwell sm_120 only; upstream CONTRIBUTING closes AMD/ROCm PRs).
- AMD work is on branch `amd/rocm-port` (3 commits, 2026-11-21, ~6.5k lines, labelled experimental "HIP M1").
- Gotchas:
  - Hard-gated to `gfx1201` (RDNA4) in `device.hip.cpp` / `gpu_select.cpp`; single device, multi-GPU off.
  - Kernels written for 32-wide wavefronts (`kWarp = 32`, xor-16 shuffle reductions). GCN is always 64-wide, so every reduction needs rewriting.
  - Only Inkling 2 Mini is ported: ~16 GiB on one card (1.10 GiB dense + 14.71 GiB NVFP4 experts). Doesn't fit a 6 GB D700, and the branch can't split across cards.
  - CPU side requires AVX2 (docs; `native_expert.cpp` calls `quantize_q8_K_avx2` unconditionally). An AVX1 fallback exists only for the router dot (`kq_avx1.cpp`).

## Radiance (codeberg.org/StillDeadcode/radiance)

Assessed from the README and community write-ups; Codeberg blocked a code audit.

- GPU: RDNA4 (`libr4d`) and RDNA3/3.5 (`libhalo` WMMA, `libr3d`) only, via ROCm/HIP 10.1 or 7.2. Same `/dev/kfd` wall, and GCN has no WMMA.
- CPU: `libavx` serves all models with AVX-512, AVX2+FMA, AVX and scalar paths; built with `--no-hip`. If the AVX path is complete, Ivy Bridge-EP needs no instruction patch.
- Model format: `.rad` containers or plain Hugging Face checkpoints. `rad-convert` packs GGUF into `.rad`, so the existing GGUF library would need converting.

## Patchability (compared with the llama.cpp AVX2 fix)

- Basalt CPU kernels: patchable (AVX1/no-FMA fallbacks), but pointless because Basalt has no CPU-only main path.
- GPU side, either engine: not realistic. It would take:
  - adding GFX6 support to amdkfd (AMD never did);
  - working around GFX6's lack of flat addressing (added in GFX7), which the HIP/HSA code model assumes;
  - rewriting kernels for wave64, and Radiance's WMMA kernels with plain vector instructions.
  That amounts to writing a new GCN1 backend, which llama.cpp's Vulkan backend already is.

## Actions

1. Keep llama.cpp + Vulkan. The gains are in the existing plan: repaste, single-card `-sm none` presets, MoE `n-cpu-moe` experiment.
2. Optional Radiance CPU-only test:
   - build `--no-hip` on Forky and confirm at runtime that it picks the AVX path, not scalar;
   - convert one model with `rad-convert`;
   - benchmark against trash-heavy's 2.5 tok/s llama.cpp CPU baseline, and adopt only on a clear win. Quad-channel DDR3 bandwidth is the likely limit, so expect parity at best.
3. Drop Basalt.
