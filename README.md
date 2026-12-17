# LlamaHerd

A lightweight Windows system tray wrapper for `llama.cpp` in multi-model router mode, written in PowerShell. It scans your local GGUF directory, builds `presets.ini` automatically, manages the server lifecycle, and keeps your `llama.cpp` binaries up to date.

## Requirements

- Windows
- PowerShell 7.0 or later (`winget install Microsoft.PowerShell`)
- Supported GPU or CPU (`llama.cpp` Windows release target)

## Features

- **System tray monitoring**: Color-coded status badge (Blue: idle/sleeping, Green: model loaded, Yellow: busy/loading/updating, Red: server stopped/error). Double-click to open the Web UI.
- **Automatic `presets.ini` generation**: Recursively scans your models folder for `.gguf` files (skipping `mmproj` and secondary split files) and merges global defaults, regex-based architecture profiles, and per-model overrides on every start and reload.
- **Router controls**: Unload active models to free VRAM, copy the LAN URL to the clipboard, reload config/models on the fly, edit configs, or open live streaming log consoles (`llama-server` and `LlamaHerd`) from the tray menu.
- **Auto-updater**: Pulls the latest Windows build matching your configured `buildTarget` (and matching `cudart` runtime package for CUDA builds) from GitHub releases on startup.

## First-Run Setup

1. Copy (or rename) the example config templates in the LlamaHerd folder:
   - `settings.example.json` -> `settings.json`
   - `models.example.json` -> `models.json`
2. Edit `settings.json` to set your `buildTarget` (e.g., `cuda-13.5-x64`, `vulkan-x64`, `cpu-x64`) and `modelsDir`. Optionally tune `threads` in `models.json`.
3. Launch LlamaHerd:

```powershell
pwsh -ExecutionPolicy Bypass -WindowStyle Hidden -File .\Start-LlamaHerd.ps1
```

On startup, LlamaHerd downloads the matching `llama.cpp` binaries, builds `presets.ini`, and starts `llama-server`. If `settings.json` or `models.json` is missing, contains invalid JSON, or lacks a valid `buildTarget`, LlamaHerd displays an error dialog and exits.

## Configuration

`settings.json` and `models.json` are gitignored so your local paths, tokens, and model tuning stay private.

### `settings.json`

| Key | Description |
| :--- | :--- |
| `llamaDir` | Folder for `llama-server.exe` and its DLLs. Leave `""` to default to `%LOCALAPPDATA%\llama.cpp\bin`. |
| `modelsDir` | Root directory scanned recursively for `.gguf` models. Leave `""` to default to `%LOCALAPPDATA%\llama.cpp` (created automatically if missing). |
| `buildTarget` | Windows release architecture to download (without the `win-` prefix; defaults to `cpu-x64`). See [Supported `buildTarget` Values](#supported-buildtarget-values) below. |
| `editor` | Editor executable for opening configs and logs (defaults to `notepad.exe`). |
| `bindHost` | Interface to bind to (defaults to `127.0.0.1` for local-only access). Set to `0.0.0.0` for LAN access—if exposing on a LAN, setting `apiKey` is strongly recommended. |
| `port` | Port for `llama-server` (defaults to `8080`). |
| `modelsMax` | Maximum number of models kept loaded simultaneously (`--models-max`). |
| `sleepIdleSeconds` | Seconds of inactivity before putting a model to sleep (`--sleep-idle-seconds`). |
| `pollIntervalMs` | How often to poll `/models` for tray status updates. |
| `apiKey` | Optional API key passed to `--api-key` (also used automatically by LlamaHerd for status polling and model unloading). |
| `corsOrigins` | Optional CORS origins passed to `--cors-origins`. |
| `enableAutoUpdate` | `true` or `false`. Checks GitHub on startup. |
| `githubRepo` | Target repo for updates (e.g., `ggml-org/llama.cpp`). |
| `githubToken` | Optional GitHub PAT to avoid unauthenticated API rate limits (60 req/hr). |

#### Supported `buildTarget` Values

Use the exact Windows target suffix from the `llama.cpp` GitHub release assets (omitting `win-`). For CUDA targets, the matching `cudart` DLL package is downloaded automatically.

| Hardware | `buildTarget` |
| :--- | :--- |
| CPU (x64 / ARM64) | `cpu-x64`, `cpu-arm64` |
| NVIDIA CUDA 13.5 (x64 / ARM64) | `cuda-13.5-x64`, `cuda-13.5-arm64` |
| NVIDIA CUDA 12.4 (older drivers) | `cuda-12.4-x64` |
| Vulkan (x64 / ARM64) | `vulkan-x64`, `vulkan-arm64` |
| AMD ROCm | `rocm-10.0-x64` |
| Intel SYCL | `sycl-x64` |
| Intel OpenVINO | `openvino-2026.5.1-x64` |
| Qualcomm Adreno OpenCL | `opencl-adreno-arm64` |

> **Note:** When `llama.cpp` bumps a toolkit version (for example, CUDA or ROCm), update `buildTarget` in `settings.json` to match the new release asset name.

### `models.json`

Controls how `presets.ini` is regenerated on each startup and reload:

- `defaults`: Key-value pairs written under `[*]`. Ships with `ctx-size = 32768`, `fit = on`, `fit-target = 1024`, `flash-attn = on`, `q8_0` KV cache, `threads = -1`, `jinja = true`, and `reasoning = off`.
- `architectureProfiles`: Array of `{ "pattern": "regex", "params": { ... } }` matched against the full file path (first match wins). Includes a default MoE pattern (`-A\d+B`, `NxMB`, `MoE`).
- `modelOverrides`: Object mapping a substring of the file path to model-specific parameter overrides (applied on top of `architectureProfiles`).

#### Configuring CPU `threads`

When running models on CPU or partially offloaded to system RAM, setting `threads` in `models.json` (`defaults`) properly makes a noticeable difference in generation speed.

1. Press `Ctrl + Shift + Esc` to open **Task Manager**.
2. Go to **Performance** -> **CPU**.
3. Note your **CPU model name** (top right), **Cores**, and **Logical processors** (bottom right).

Choose your `threads` value based on your CPU architecture:

- **Standard CPUs (no E-cores — e.g., desktop AMD Ryzen, older Intel):** Set `threads` to your **Cores** count (physical cores), not **Logical processors**. Hyper-Threading / SMT threads share the same physical core and memory channels and typically reduce token generation speed. Leaving `"threads": -1` is also fine here.
- **Hybrid CPUs (P-cores + E-cores — e.g., Intel 12th–15th Gen, Core Ultra, AMD Zen 4c/5c):** Task Manager adds P-cores and E-cores together under **Cores**. Set `threads` to your **P-core count only**, ignoring both E-cores and Hyper-Threading. Including slower E-cores creates synchronization bottlenecks during memory-bound inference.
  - **Finding your P-core count:** Look up your CPU model name in a CPU database such as [TechPowerUp CPU Database](https://www.techpowerup.com/cpu-specs/) (or Intel ARK / AMD specs) and check the **P-cores** (Performance-cores) count.
  - **Quick check for Intel 12th–14th Gen (with Hyper-Threading on P-cores):** `P-cores = Logical processors - Cores` (for example, an i5-14400 shows 10 Cores and 16 Logical processors, giving `16 - 10 = 6` P-cores). Intel Core Ultra 200S desktop CPUs do not use Hyper-Threading (`Cores == Logical processors`), so check a CPU database for those.

Example of adding a custom family profile, model override, and multimodal (`mmproj`) projector:

```json
"architectureProfiles": [
  {
    "pattern": "(?i)24B",
    "params": {
      "temp": 0.8,
      "min-p": 0.08
    }
  }
],
"modelOverrides": {
  "My-Favorite-Model": {
    "top-p": 0.92
  },
  "My-Vision-Model": {
    "mmproj": "C:\\Models\\My-Vision-Model\\mmproj-F16.gguf"
  }
}
```

## Usage

Run the script with PowerShell 7:

```powershell
pwsh -ExecutionPolicy Bypass -WindowStyle Hidden -File .\Start-LlamaHerd.ps1
```

Only one instance can run at a time. Right-click the tray icon for controls, or double-click it to open the Web UI.

### Start with Windows

After completing the [First-Run Setup](#first-run-setup), create a scheduled task in **Task Scheduler**:

1. Open **Task Scheduler** and click **Create Task**.
2. Under **General**, name the task (e.g., `LlamaHerd`). Check **Run with highest privileges** only if `llamaDir` is in a protected folder such as `C:\Program Files`.
3. Under **Triggers**, click **New** and set **Begin the task** to **At log on**.
4. Under **Actions**, click **New**:
   - **Program/script**: `pwsh.exe`
   - **Add arguments**: `-ExecutionPolicy Bypass -WindowStyle Hidden -File "C:\path\to\Start-LlamaHerd.ps1"`
   - **Start in**: `C:\path\to\`
5. Click **OK** to save the task.

## Troubleshooting & Changing Configuration

- **Switching `buildTarget` / GPU architecture:** After changing `buildTarget` in `settings.json`, click **Check for Updates** from the tray menu. LlamaHerd automatically clears old `.dll` and `.exe` files from `llamaDir` when the target changes; if you still encounter backend or DLL errors, exit LlamaHerd, manually empty `llamaDir`, delete `update.json`, and relaunch.
- **Changing `llamaDir` or missing `llama-server.exe`:** If you move `llamaDir` or delete files inside it, click **Check for Updates** (or delete `update.json` and click **Reload Models & Config**) to re-download the binaries cleanly.
- **Tray icon pauses during updates:** Downloads and `.zip` extraction run synchronously on the tray thread, so the tray menu will briefly stop responding while a new `llama.cpp` release is downloading or extracting.
- **Red tray icon:** Indicates `llama-server.exe` stopped or failed to start. Open **Open Logs -> llama-server Log (Editor)** to see the server error.

## Files

- `Start-LlamaHerd.ps1` - Main script.
- `settings.example.json` / `models.example.json` - Configuration templates (committed).
- `settings.json` / `models.json` - Local configuration created from the templates (gitignored).
- `presets.ini` - Generated `llama-server` router presets (gitignored).
- `llamaherd.png` - Optional custom tray icon (falls back to a colored dot if missing).
- `llamaherd.log` - Manager log (auto-trimmed at startup when exceeding 512 KB).
- `llama-server.log` - Server log (reset on each server start).
- `update.json` - Tracks installed version, target, and runtime fingerprint.