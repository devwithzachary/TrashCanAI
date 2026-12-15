# TrashAI: Reviving the 2013 Mac Pro ("Trash Can") as a Local AI Node

Turning an inexpensive 2013 Apple Mac Pro (`MacPro6,1`, dual FirePro D500 / 64 GB ECC DDR3) into an optimized, OpenAI-compatible local AI server, monitoring dashboard (`trash-top`), CLI workflow (`trash-ai`), and IDE coding assistant on Ubuntu Server.

---

## Hardware Architecture
* **System**: Apple Mac Pro Late 2013 (`MacPro6,1`)
* **CPU**: 12-Core / 24-Thread Intel Xeon E5-2697 v2 @ 2.7 GHz (Ivy Bridge-EP, 130 W TDP, 30 MB L3)
* **System RAM**: 64 GB Quad-Channel DDR3-1866 ECC (~45–55 GB/s sustained bandwidth)
* **GPUs**: Dual AMD FirePro D500 (Tahiti, GCN 1.0 / Southern Islands, 3 GB GDDR5 each = 6 GB total VRAM, ~240 GB/s per GPU)
* **Host OS**: Ubuntu Server (`24.04 LTS`+)

---

## Why Stock Tools Fail (And How This Setup Fixes It)

1. **No ROCm on GCN 1.0**: ROCm dropped Southern Islands (`gfx600`) years ago. Instead of ROCm, enabling Mesa's open-source **`RADV` Vulkan** driver provides full dual-GPU compute acceleration.
2. **Legacy `radeon` Kernel Driver Default**: Ubuntu binds Tahiti/GCN 1.0 GPUs to `radeon` by default, which has zero Vulkan support. Switching GRUB/modprobe to **`amdgpu.si_support=1 radeon.si_support=0`** unlocks dual-GPU Vulkan 1.3.
3. **Ivy Bridge `AVX2` Trap (`SIGILL`)**: The E5-2697 v2 supports **`AVX` + `F16C`** but **not** `AVX2` or `FMA3`. Prebuilt x86-64-v3 binaries crash with `Illegal instruction (core dumped)`. Compiling `llama.cpp` with explicit Ivy Bridge + Vulkan flags resolves this completely.
4. **System Performance Bottlenecks**: Setting CPU cores to `performance`, forcing AMD DPM `high`, enabling Linux **Transparent Huge Pages (`always`)** (which alone lifted Pure CPU 14B generation by +60%), and setting a `1500 RPM` fan floor (`applesmc`) keep sustained performance deterministic.

---

## Quick Start (Fresh Ubuntu 24.04+)

Clone this repository on your 2013 Mac Pro and run the all-in-one setup script as your regular `sudo`-capable user (not as `root`):

```bash
git clone https://github.com/devwithzachary/TrashCanAI.git ~/TrashCanAI
cd ~/TrashCanAI
./scripts/restore-trashcan.sh --part2-models --enable-server-service
sudo reboot
```

After reboot, verify everything in one command:
```bash
trash-ai doctor
```

Options:
* `--part2-models`: Download Part 2 models (`Qwen 3.5 0.8B/2B/4B/9B`, `Gemma 4 E2B/E4B/26B-A4B`, `Qwen 3.6 35B-A3B`, `Maple Preview 20B`)
* `--moe-models`: Download only the 64 GB ECC MoE models (`Gemma 4 26B-A4B` + `Qwen 3.6 35B-A3B`)
* `--all-models`: Download all 7 Part 1 GGUF models (~39 GB total)
* `--core-models`: Download Part 1 core 1.5B, 3B, 7B, and Moondream2 Vision weights (~12 GB)
* `--skip-models`: Skip model downloads
* `--fan-rpm <rpm>`: Set `applesmc` minimum fan floor (default: `1500` RPM)
* `--pin-llama`: Pin `llama.cpp` to Part 1 commit `0f35d6d7b` (leave unset for Part 2 MoE / Qwen 3.5 / Gemma 4)
* `--enable-server-service`: Install/enable a boot-time systemd service for port `8080`

---

## Included Tools & Workflows

### 1. Model Router Server ([`scripts/serve.sh`](scripts/serve.sh) & [`scripts/trashcan-models.ini`](scripts/trashcan-models.ini))
Runs `llama-server --models-preset ~/.trashcan-models.active.ini --models-max 1` on port `8080`, automatically filtering to only the GGUFs you have downloaded and swapping each task's tuned GPU/CPU split:

| Preset Name | Model | Hardware Strategy | Speed (`pp512 / tg128`) |
| :--- | :--- | :--- | :--- |
| `trash-qwen35-fast` | Qwen 3.5 2B (`Q4_K_M`) | Dual D500 Tensor Split (`-sm tensor`, no-think) | **656.4 / 38.1 tok/s** |
| `trash-qwen35-code` | Qwen 3.5 4B (`Q4_K_M`) | Dual D500 Tensor Split (`-sm tensor`, no-think) | **225.6 / 22.0 tok/s** |
| `trash-qwen35-9b` | Qwen 3.5 9B (`Q4_K_M`) | 100% Dual D500 Tensor Split (`-sm tensor`) | **112.7 / 14.5 tok/s** |
| `trash-gemma4-e2b` | Gemma 4 E2B (`Q4_K_M`) | Dual D500 Tensor Split (`-sm tensor`) | **844.9 / 15.1 tok/s** |
| `trash-gemma4-e4b` | Gemma 4 E4B (`Q4_K_M`) | Dual D500 Tensor Split (`-sm tensor`) | **339.0 / 13.3 tok/s** |
| `trash-maple` | Maple Preview 20B (`TQ1_0`) | Dual D500 Tensor Split (`-sm tensor`) | **343.7 / 27.4 tok/s** |
| `trash-moe-gemma` | Gemma 4 26B-A4B (`UD-Q4_K_M`) | 64 GB ECC Pure CPU (`-ngl 0 -t 12` THP) | **59.9 / 11.3 tok/s** |
| `trash-moe-qwen` | Qwen 3.6 35B-A3B (`UD-Q4_K_M`) | 64 GB ECC Pure CPU (`-ngl 0 -t 12` THP) | **62.3 / 12.0 tok/s** |
| `trash-code` | Qwen 2.5 Coder 7B (`Q4_K_M`) | Dual D500 28/28L Tensor Split (`-sm tensor`) | **111.2 / 17.7 tok/s** |
| `trash-vision` | Moondream2 (`F16` + `mmproj`) | Dual D500 Vulkan + Vicuna template | **1.75s ViT** (~7.8s total) |

Manage the router on the Mac Pro:
```bash
~/serve.sh --daemon   # Start in background & wait until ready
~/serve.sh --status   # Show PID & active /v1/models
~/serve.sh --stop     # Stop background router
```

### 2. Live Telemetry HUD (`trash-top` / [`scripts/dashboard.py`](scripts/dashboard.py))
Monitors Xeon cores, 64 GB DDR3, dual FirePro D500 load/VRAM/clocks (`radeontop`), loaded router model/slot `/metrics`, and **live hardware wattage + efficiency (`tok/s/W`, `J/tok`)** via **Intel RAPL** and **Apple SMC** (`sudo` required by Linux sysfs):
```bash
sudo trash-top
# Optional raw rail inspection:
sudo trash-top --probe-power
```

### 3. CLI Task Helper (`trash-ai` / [`scripts/trash-ai`](scripts/trash-ai))
Zero-dependency Python CLI routing everyday tasks cleanly to your Mac Pro router. Save your Mac Pro IP once (no need to export `TRASH_AI_HOST` every shell):
```bash
trash-ai config --host <mac-pro-ip>   # optional: --ssh user@<mac-pro-ip>

trash-ai doctor
trash-ai status
trash-ai ask "Explain Transparent Huge Pages in 3 bullet points"
trash-ai spellcheck "their are too many cable on teh desk"
trash-ai hashtag --caption "Reviving a 2013 Mac Pro for local AI"
trash-ai code --file src/Main.kt --lines 10-65 "Review this Compose layout"
trash-ai alt-text --html screenshot.jpg
```
*(If a default preset isn't downloaded yet, `trash-ai` automatically falls back to the best available model on your router.)*

---

## Gotchas

* **Presets register at startup only.** `serve.sh` filters `~/.trashcan-models.ini` to the GGUFs that exist when it launches. Downloading a model afterwards does not make it available — restart the router (`~/serve.sh --stop && ~/serve.sh --daemon`).
* **Missing model files are skipped silently.** The active preset file just omits them. `trash-ai doctor` is the way to see what is actually live.

## Documentation
* [`docs/hardware-and-driver-setup.md`](docs/hardware-and-driver-setup.md): Step-by-step `amdgpu` GRUB/modprobe, Vulkan `RADV`, and Ivy Bridge `llama.cpp` manual setup.
* [`docs/model-strategy.md`](docs/model-strategy.md): 3-Tier model selection strategy across Dual 3 GB VRAM and 64 GB DDR3 RAM.
* [`docs/benchmarks.md`](docs/benchmarks.md): Standardized speed, multimodal vision, and power-efficiency measurements.
* [`docs/benchmark-setup-guide.md`](docs/benchmark-setup-guide.md): Reproducible multi-platform benchmarking methodology.

---

## v2 / Part 2 Updates
* **Zero-Config `serve.sh` & Daemon Mode**: Automatically filters `~/.trashcan-models.ini` to only downloaded GGUFs, switches Dual-D500 presets to `-sm tensor` (`+33%` gen / `+51%` prefill on `7B`), and adds `--daemon`, `--status`, and `--stop`.
* **MoE & Modern Model Presets (`scripts/trashcan-models.ini`, `scripts/download-models.sh`)**: Added `--moe` and `--part2` bundles for **Gemma 4 26B-A4B**, **Qwen 3.6 35B-A3B**, **Qwen 3.5 (0.8B/2B/4B/9B)**, **Gemma 4 (E2B/E4B)**, and **Maple Preview 20B**, with `reasoning-budget = 0` on fast presets.
* **Thermal Safeguard (`scripts/restore-trashcan.sh`)**: Raised the default `applesmc` minimum fan floor from `1300` to **`1500` RPM** (configurable via `--fan-rpm <rpm>`) and enabled `-DGGML_LTO=ON`.
* **Easier `trash-ai` CLI (`scripts/trash-ai`)**: Added `trash-ai config --host <ip>`, `trash-ai doctor`, `trash-ai ask`, local `~/serve.sh --daemon` auto-start, smart preset fallback, and `TRASH_AI_HOST` / HTTP 400 fixes.


