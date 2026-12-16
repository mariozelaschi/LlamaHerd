# LlamaHerd

A lightweight Windows system tray wrapper for `llama.cpp` (CUDA 13.5 version) in multi-model router mode, written in PowerShell. It scans your local GGUF directory, builds `presets.ini` automatically, manages the server lifecycle, and keeps your llama.cpp and CUDA libreries up to date.

## Requirements

- Windows
- PowerShell 7.0 or later
- NVIDIA GPU

## Features

- **System tray monitoring**: Color-coded status badge (Blue: idle/sleeping, Green: model loaded, Yellow: busy/loading/updating, Red: server stopped/error). Double-click to open the Web UI.
- **Automatic `presets.ini` generation**: Recursively scans your models folder for `.gguf` files (skipping `mmproj` and secondary split files) and merges global defaults, regex-based architecture profiles, and per-model overrides.
- **Router controls**: Unload active models to free VRAM, copy the LAN URL to the clipboard, reload config/models on the fly, or jump straight into logs and config files from the tray menu.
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

- `defaults`: Key-value pairs written under `[*]`.
- `architectureProfiles`: Array of `{ "pattern": "regex", "params": { ... } }` matched against the full file path (first match wins).
- `modelOverrides`: Object mapping a substring of the file path to specific parameter overrides (applied on top of architecture profiles).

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
3. Under **Triggers**, click **New** and set **Begin the task** to **At startup**.
4. Under **Actions**, click **New**:
   - **Program/script**: `pwsh.exe`
   - **Add arguments**: `-WindowStyle Hidden -File "C:\path\to\Start-LlamaHerd.ps1"`
   - **Start in**: `C:\path\to\`
5. Click **OK** to save the task.

## Files

- `Start-LlamaHerd.ps1` - Main script.
- `settings.json` / `models.json` - User configuration.
- `llamaherd.png` - Optional custom tray icon (falls back to a colored dot if missing).
- `llamaherd.log` / `llama-server.log` - Manager and server logs (auto-trimmed).
- `update.json` - Tracks installed version and CUDA runtime fingerprint.