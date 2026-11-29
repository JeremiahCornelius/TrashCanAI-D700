# Benchmark Environment & Fairness Setup Guide

To ensure benchmark numbers are reproducible and scientifically fair across heterogeneous hardware architectures, all test machines use controlled OS power settings and the exact same quantized `.gguf` weights.

---

## The 6 Rules of Benchmark Fairness

1. **Exact Same GGUF Files**: Run the identical `.gguf` files across all machines.
2. **Identical Engine & Git Commit**: Pin the same release or git commit of `llama.cpp` (`0f35d6d7b`).
3. **Identical Context Window**: Fixed context size (`-c 4096`).
4. **AC Power & Performance Governors**: Connect laptops to wall power and disable low-power throttling.
5. **Thermal Consistency (Warm-up + Steady State)**: 1 unrecorded warm-up run followed by 3 timed test runs (`-r 3`). On the Mac Pro, confirm steady state in `/var/log/trashcan-thermal.log` (GPU and fan readings flat) before recording.
6. **Two-Tier Measurement (Hardware-Accelerated vs. Pure CPU)**:
   * **Tier 1 (Native Best GPU/Accelerator)**: Vulkan on Mac Pro & x86 iGPUs (`-DGGML_VULKAN=ON`), Metal on Apple Silicon (`-DGGML_METAL=ON`).
   * **Tier 2 (Pure CPU `-ngl 0`)**: Isolates CPU IPC, cache hierarchy, and DRAM bandwidth.

---

## Platform Notes

### 1. 2013 Mac Pro (Debian 13+ / Ubuntu Server 24.04 LTS, Dual FirePro D700)
* Verify `amdgpu` active via `lspci -nnk | grep -EA3 "VGA|3D"`.
* Enable `trashcan-performance.service` with the `balanced` profile (CPU `performance`, GPU DPM `auto`, THP `always` with defrag `defer+madvise`) and `trashcan-thermal.service` (fan curve + emergency pause). Disable `mbpfan` if installed: it drives the fan from CPU temperature only and ignores GPU load.
* Run headless: `trashcan-mode ai` stops the display manager. On the display GPU this frees ~1.2 GB VRAM and lifts 7B generation from 16.6 to 21.4 tok/s; benchmarks taken with a desktop session running are not comparable.
* Compile `llama.cpp` with `-DGGML_VULKAN=ON -DGGML_NATIVE=OFF -DGGML_SSE42=ON -DGGML_AVX=ON -DGGML_F16C=ON -DGGML_AVX2=OFF -DGGML_FMA=OFF -DGGML_BMI2=OFF -DGGML_AVX512=OFF -DCMAKE_BUILD_TYPE=Release`. *(With the default `GGML_NATIVE=ON` the explicit ISA flags are ignored; with `NATIVE=OFF` every ISA defaults to ON, so all must be stated.)*
* Use forward slash `-ts 1/1` in `llama-bench` (commas in `llama-bench` act as parameter sweep separators).
* Vulkan device order is not DRM card order: on MacPro6,1, `Vulkan0` is usually the display GPU (`06:00.0`, `card1`). Map them with `vulkaninfo | grep pciBus` or the GPU panel titles in `sudo trash-top`, and select a card with `GGML_VK_VISIBLE_DEVICES=<n>`.
* Southern Islands (GCN 1.0) specifics on RADV:
  * Use `-fa 0`. Tahiti has no fp16, so flash attention brings no gain (7B `tg128`: 15.0 with `-fa 1` vs 16.6 with `-fa 0`).
  * Dual-GPU layer split needs `GGML_VK_MAX_NODES_PER_SUBMIT=10`. Without it, submissions exceed amdgpu's 10 s gfx job timeout (`ring gfx timeout` → `vk::DeviceLostError`); see ggml-org/llama.cpp#21724.
* Stop the router before GPU runs (`trash-code` holds 4.4 GB on `Vulkan0`) without bringing the desktop back:
  ```bash
  sudo touch /run/trashcan-mode.switching && sudo systemctl stop trashcan-llama
  # ... llama-bench runs ...
  sudo systemctl start trashcan-llama && sudo rm -f /run/trashcan-mode.switching
  ```

### 2. Modern x86 Laptop (Core Ultra 5 125H / Intel Arc iGPU, CachyOS Linux)
* Compile `llama.cpp` at commit `0f35d6d7b` with `-DGGML_VULKAN=ON -DGGML_NATIVE=ON -DGGML_LTO=ON`.
* **Crucial UMA note**: For Pure CPU runs (`-ngl 0`), pass `-dev none --no-host 1` so weights allocate in cached host DRAM instead of uncached GPU shared buffers (`anon_inode:i915.gem`).

### 3. Portable Apple Silicon (`MacBook Neo` / A18 Pro, 8 GB Unified Memory)
* Compile with `-DGGML_METAL=ON -DGGML_LTO=ON` at commit `0f35d6d7b`. Run on AC power under `caffeinate -dimsu`.
* For 6-core `2P+4E` CPU-only runs without SMT, keep `-t <= 6` (use `-t 2` for P-cores only or `-t 6` physical cores).

### 4. Apple M4 Max Studio (36 GB Unified Memory, 410 GB/s)
* Compile with `-DGGML_METAL=ON -DGGML_LTO=ON` at commit `0f35d6d7b`.
* For `10P+4E` Pure CPU runs, pass `-dev none` and `-t 8` or `-t 10` (P-cores only).

---

## Standardized `llama-bench` Commands

### Accelerated GPU Run
```bash
./build/bin/llama-bench \
    -m /path/to/qwen2.5-coder-1.5b-instruct-q8_0.gguf \
    -n 128 -p 512 -ngl 99 -fa 1 -r 3 -o md
```
*(On the Mac Pro, use `-fa 0` and add `-sm none -mg 0 -t 12` for a single D700, or prefix `GGML_VK_MAX_NODES_PER_SUBMIT=10` and add `-sm layer -ts 1/1 -t 12` for dual-GPU layer split.)*

### Pure CPU Baseline Run
```bash
./build/bin/llama-bench \
    -m /path/to/qwen2.5-coder-1.5b-instruct-q8_0.gguf \
    -n 128 -p 512 -ngl 0 -t 8 -r 3 -o md
```

### Mac Pro: Vulkan Multi-GPU Validation Matrix
[`scripts/gpu-matrix.sh`](../scripts/gpu-matrix.sh) runs a one-variable-per-test matrix (each GPU alone, flash attention on/off, DPM `high`, split with and without `GGML_VK_MAX_NODES_PER_SUBMIT`). It records the Vulkan ↔ PCI ↔ DRM card mapping, kernel ring-timeout messages and the peak temperature per test. Run it as your normal user after a driver, Mesa or `llama.cpp` change, before recording numbers:
```bash
./scripts/gpu-matrix.sh                  # base set T1–T7
./scripts/gpu-matrix.sh --set followup   # split + flash-attention follow-up F1–F4
```

