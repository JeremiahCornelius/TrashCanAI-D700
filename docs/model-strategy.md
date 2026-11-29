# Model Selection & Tier Strategy for the 2013 Mac Pro

To extract maximum performance from the Mac Pro's hardware profile (Dual 6 GB FirePro D700 GPUs + 64 GB Quad-Channel DDR3 RAM + 12-Core Xeon), workloads are divided into three distinct tiers matching [`scripts/trashcan-models.ini`](../scripts/trashcan-models.ini).

All GPU tiers assume headless AI mode (`trashcan-mode ai`). With the desktop running, the display GPU (`Vulkan0`) has ~4.9 GB free instead of ~6.1 GB, and generation drops by roughly a quarter.

---

## Tier Summary Matrix

| Tier | Target Workload | Model Examples | Quantization | Memory Target | Measured Speed |
| :--- | :--- | :--- | :--- | :--- | :--- |
| **Tier 1: Single-GPU Resident** | Spell check, grammar, social tags, alt-text, fast edits | Qwen 2.5 Coder 1.5B, Qwen 2.5 3B, Moondream2 | Q8_0 / Q4_K_M / F16 | 100% VRAM on one D700 (~1.6–3.7 GB of 6 GB) | *Not yet measured on D700* (D500 dual: 22 – 37+ tok/s) |
| **Tier 2: Full 7B VRAM** | Day-to-day Android (Kotlin/Compose), Linux scripting | Qwen 2.5 Coder 7B | Q4_K_M | Single D700, 28/28 layers (4.4 GB) | **~21.4 tok/s** (159.6 tok/s prefill) |
| **Tier 3: Heavy RAM Workhorse** | Large multi-file refactoring, deep architecture | Qwen 2.5 Coder 14B / 32B | Q4_K_M | Dual D700 split, 48/48L (14B) or Pure 64 GB DDR3 RAM (32B) | 14B: *not yet measured*; 32B: **2.5 tok/s** |

---

## Tier 1: Single-GPU Resident (Interactive & Instant)
* **Hardware path**: 100% VRAM offload on one FirePro D700 (`--split-mode none --main-gpu 0 -ngl 99 -fa off`).
* **Why it shines**: D700 GDDR5 (~264 GB/s, 384-bit) bypasses system DDR3 entirely. On D700 these models fit one card, so there is no layer split and no cross-GPU synchronization.

### Recommended Models:
1. **Qwen 2.5 Coder 1.5B-Instruct** (`qwen2.5-coder-1.5b-instruct-q8_0.gguf` ~1.8 GB) — *Preset: `trash-fast`*
2. **Qwen 2.5 3B-Instruct** (`qwen2.5-3b-instruct-q4_k_m.gguf` ~2.0 GB) — *Preset: `trash-social`*
3. **Moondream2** (`moondream2-text-model-f16.gguf` + `moondream2-mmproj-f16.gguf`, Vicuna chat template) — *Preset: `trash-vision`*

---

## Tier 2: The Daily Coder (7B on a Single D700)
* **Hardware path**: Qwen 2.5 Coder 7B fits all 28/28 transformer layers on one 6 GB D700 (`-ngl 99 --split-mode none --main-gpu 0 -fa off`), yielding **~159.6 tok/s prompt prefill / ~21.4 tok/s generation** headless (153.3 / 16.6 with a desktop session on the same GPU).
* **Flash attention**: off. Tahiti has no fp16, so `-fa on` measured slower (15.0 vs 16.6 tok/s generation).
* **Dual-GPU alternative**: a layer split (`--tensor-split 1,1`, `GGML_VK_MAX_NODES_PER_SUBMIT=10`) measured 61 tok/s prefill / 20.9 tok/s generation with a desktop session running. It trades prefill for generation, and only pays off for models that need more than one card.
* **Preset**: `trash-code` (loaded on startup in [`scripts/trashcan-models.ini`](../scripts/trashcan-models.ini)).

---

## Tier 3: 64 GB Quad-Channel RAM Heavyweight (14B & 32B)
* **Why it shines**: Modern 8 GB laptops OOM completely on 14B and 32B models. The Mac Pro's 64 GB Quad-Channel ECC DDR3 handles them reliably, especially with Linux Transparent Huge Pages (`always`) enabled and physical core count `-t 12` (avoiding hyperthread cache contention).
* **14B Full GPU (`trash-deep`)**: 8.4 GiB fits the D700 pair's 12 GB, so all 48/48 layers go on the GPUs (`-ngl 99 --split-mode layer --tensor-split 1,1`, with `GGML_VK_MAX_NODES_PER_SUBMIT=10` in the router environment). *Not yet benchmarked on D700.* Single-GPU fallback: hybrid with ~20 layers on `Vulkan0` plus the Xeon (raise `n-gpu-layers` until load fails, then back off by 2).
* **32B Pure CPU (`trash-heavy`)**: Pure CPU (`-ngl 0 -t 12`) avoids PCIe activation bounce overhead and runs steadily in quad-channel ECC RAM (**9.06 tok/s prefill / 2.53 tok/s generation**). *With 12 GB of D700 VRAM, a hybrid with ~30 of 64 layers on the GPUs is worth testing against this baseline.*

