# LlamaHerd

A lightweight Windows system tray wrapper for `llama.cpp` (latest CUDA build) in multi-model router mode, written in PowerShell. It scans your local GGUF directory, builds `presets.ini` automatically, manages the server lifecycle, and keeps your `llama.cpp` and CUDA libraries up to date.

> **Note:** The included `models.json` configuration is currently tailored for my specific setup, use case (storytelling) and models choice on an Intel i5-14400, 32 GB DDR5 RAM, nVidia GeForce RTX 2080 Ti (11 GB VRAM). Adjust `threads`, `ctx-size`, `fit-target`, `reasoning`, and sampling parameters to match your own hardware and workload.

## Requirements

- Windows
- PowerShell 7.0 or later
- NVIDIA GPU

## Features

- **System tray monitoring**: Color-coded status badge (Blue: idle/sleeping, Green: model loaded, Yellow: busy/loading/updating, Red: server stopped/error). Double-click to open the Web UI.
- **Automatic `presets.ini` generation**: Recursively scans your models folder for `.gguf` files (skipping `mmproj` and secondary split files) and merges global defaults, regex-based architecture profiles, and per-model overrides.
- **Router controls**: Unload active models to free VRAM, copy the LAN URL to the clipboard, reload config/models on the fly, or open config files directly from the tray menu.
- **Live log viewer**: Stream `llama-server.log` or `llamaherd.log` in real time in a dedicated PowerShell console window, or open either log in your configured text editor.
- **Auto-updater**: Pulls the latest Windows x64 CUDA build and `cudart` runtime from GitHub releases (tracking semantic tags via `nightly-tag.txt`).

## Configuration

Place `settings.json` and `models.json` in the same directory as `Start-LlamaHerd.ps1`.

### `settings.json`

| Key | Description |
| :--- | :--- |
| `llamaDir` | Path to the folder containing `llama-server.exe` (also where `presets.ini` is written). |
| `modelsDir` | Root directory to scan recursively for `.gguf` models. |
| `bindHost` | Interface to bind to (e.g., `0.0.0.0` or `127.0.0.1`). |
| `port` | Port for `llama-server`. |
| `modelsMax` | Maximum number of models kept loaded simultaneously (`--models-max`). |
| `sleepIdleSeconds` | Seconds of inactivity before putting a model to sleep (`--sleep-idle-seconds`). |
| `pollIntervalMs` | How often to poll `/models` for tray status updates. |
| `enableAutoUpdate` | `true` or `false`. Checks GitHub on startup. |
| `githubRepo` | Target repo for updates (e.g., `ggml-org/llama.cpp`). |
| `githubToken` | Optional GitHub PAT to avoid API rate limits. |
| `apiKey` | Optional API key passed to `--api-key`. |
| `corsOrigins` | Optional CORS origins passed to `--cors-origins`. |
| `editor` | Optional editor executable for opening configs and logs (defaults to `notepad.exe`). |

### `models.json`

Controls how `presets.ini` is generated:

- `defaults`: Key-value pairs written under `[*]` and inherited by all models. The included defaults set a 32k context window (`ctx-size: 32768`), automatic VRAM/RAM splitting (`fit: on`, `fit-target: 1024`), Flash Attention with `q8_0` KV cache quantization, 6 CPU threads (matching the i5-14400 P-cores), reasoning disabled by default (`reasoning: off`, still overridable from the Web UI), and storytelling-friendly sampling (`repeat-penalty: 1.0`, `min-p: 0.05`, `top-p: 0.95`).
- `architectureProfiles`: Array of `{ "pattern": "regex", "params": { ... } }` matched against the full file path (first match wins). Currently groups MoE models (matched first), 31B dense models, and 24B dense models.
- `modelOverrides`: Object mapping a substring of the file path to specific parameter overrides (applied on top of architecture profiles) for models that require non-default settings.

## Usage

Run the script with PowerShell 7:

```powershell
pwsh -WindowStyle Hidden -File .\Start-LlamaHerd.ps1
```

Only one instance can run at a time. Right-click the tray icon for controls, or double-click it to open `http://localhost:<port>`.

### Start with Windows

To launch LlamaHerd automatically with Windows, create a scheduled task in **Task Scheduler**:

1. Open **Task Scheduler** and click **Create Task**.
2. Under **General**, name the task (e.g., `LlamaHerd`) and check **Run with highest privileges**.
3. Under **Triggers**, click **New** and set **Begin the task** to **At log on**.
4. Under **Actions**, click **New**:
   - **Program/script**: `pwsh.exe`
   - **Add arguments**: `-WindowStyle Hidden -File "C:\path\to\Start-LlamaHerd.ps1"`
   - **Start in**: `C:\path\to\`
5. Click **OK** to save the task.

## Files

- `Start-LlamaHerd.ps1` - Main script.
- `settings.json` / `models.json` - User configuration.
- `llamaherd.png` - Optional custom tray icon (falls back to a colored dot if missing).
- `llamaherd.log` - Manager log (auto-trimmed).
- `llama-server.log` - Server log (reset on each server start).
- `update.json` - Tracks installed version and CUDA runtime fingerprint.