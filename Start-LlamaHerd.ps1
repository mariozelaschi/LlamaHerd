#Requires -Version 7.0

# --- Paths ---
$SettingsPath  = Join-Path $PSScriptRoot "settings.json"
$ModelsCfgPath = Join-Path $PSScriptRoot "models.json"
$PresetsPath   = Join-Path $PSScriptRoot "presets.ini"
$UpdatePath    = Join-Path $PSScriptRoot "update.json"
$LogPath       = Join-Path $PSScriptRoot "llamaherd.log"
$ServerLogPath = Join-Path $PSScriptRoot "llama-server.log"
$IconPath      = Join-Path $PSScriptRoot "llamaherd.png"

# --- Initialization ---
$ErrorActionPreference = "Stop"
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
Add-Type -AssemblyName System.Net.Http
Add-Type -Namespace NativeMethods -Name User32 -MemberDefinition '[DllImport("user32.dll")] public static extern bool DestroyIcon(IntPtr hIcon);'
[System.Windows.Forms.Application]::EnableVisualStyles()

$script:Mutex         = $null
$script:MutexOwned    = $false
$script:ApiHeaders    = @{ "User-Agent" = "LlamaHerd" }
$script:Settings      = $null
$script:ServerProcess = $null
$script:LoadedModels  = @()
$script:IsBusy        = $false
$script:ExitRequested = $false
$script:LastTrayKey   = ""
$script:Icons         = @{}
$script:NotifyIcon    = $null
$script:HttpClient    = [System.Net.Http.HttpClient]::new()
$script:HttpClient.Timeout = [TimeSpan]::FromSeconds(15)

function Trim-LogFile {
    if ((Test-Path $LogPath) -and ((Get-Item $LogPath).Length -gt 524288)) {
        $tail = Get-Content -Path $LogPath -Tail 200
        Set-Content -Path $LogPath -Value $tail
    }
}

function Write-Log {
    param([string]$Message)
    $line = "[{0}] {1}" -f (Get-Date -Format "yyyy-MM-dd HH:mm:ss"), $Message
    Write-Host $line
    Add-Content -Path $LogPath -Value $line
}

function Load-Settings {
    $missing = @()
    if (-not (Test-Path $SettingsPath))  { $missing += "settings.json" }
    if (-not (Test-Path $ModelsCfgPath)) { $missing += "models.json" }
    if ($missing.Count -gt 0) {
        throw "Missing configuration file(s): $($missing -join ', '). Copy or rename settings.example.json and models.example.json, edit them, and run LlamaHerd again."
    }

    try {
        $cfg = Get-Content $SettingsPath -Raw | ConvertFrom-Json
    }
    catch {
        throw "Invalid JSON in settings.json: $($_.Exception.Message)"
    }

    try {
        $null = Get-Content $ModelsCfgPath -Raw | ConvertFrom-Json
    }
    catch {
        throw "Invalid JSON in models.json: $($_.Exception.Message)"
    }

    if ([string]::IsNullOrWhiteSpace($cfg.buildTarget)) {
        throw "settings.json is missing a valid 'buildTarget'."
    }

    $defaultCacheDir = Join-Path $env:LOCALAPPDATA "llama.cpp"
    if ([string]::IsNullOrWhiteSpace($cfg.modelsDir)) {
        $cfg | Add-Member -NotePropertyName modelsDir -NotePropertyValue $defaultCacheDir -Force
    }
    if ([string]::IsNullOrWhiteSpace($cfg.llamaDir)) {
        $cfg | Add-Member -NotePropertyName llamaDir -NotePropertyValue (Join-Path $defaultCacheDir "bin") -Force
    }

    $script:Settings = $cfg

    $script:ApiHeaders = @{ "User-Agent" = "LlamaHerd" }
    if ($script:Settings.githubToken) {
        $script:ApiHeaders["Authorization"] = "Bearer $($script:Settings.githubToken)"
    }

    if ($script:Settings.apiKey) {
        $script:HttpClient.DefaultRequestHeaders.Authorization =
            [System.Net.Http.Headers.AuthenticationHeaderValue]::new("Bearer", $script:Settings.apiKey)
    }
    else {
        $script:HttpClient.DefaultRequestHeaders.Authorization = $null
    }
}

function Get-LocalHost {
    $h = $script:Settings.bindHost
    if ([string]::IsNullOrWhiteSpace($h) -or $h -in @("0.0.0.0", "*")) { return "127.0.0.1" }
    return $h
}

function Get-LanIp {
    $route = Get-NetRoute -DestinationPrefix "0.0.0.0/0" -ErrorAction SilentlyContinue |
        Sort-Object RouteMetric, InterfaceMetric |
        Select-Object -First 1

    if ($route) {
        $ip = (Get-NetIPAddress -InterfaceIndex $route.InterfaceIndex -AddressFamily IPv4 -ErrorAction SilentlyContinue |
            Where-Object { $_.IPAddress -notlike "127.*" -and $_.IPAddress -notlike "169.254.*" } |
            Select-Object -First 1).IPAddress
        if ($ip) { return $ip }
    }

    $fallback = (Get-NetIPAddress -AddressFamily IPv4 -ErrorAction SilentlyContinue |
        Where-Object { $_.IPAddress -notlike "127.*" -and $_.IPAddress -notlike "169.254.*" -and $_.PrefixOrigin -ne "WellKnown" } |
        Select-Object -First 1).IPAddress
    return $fallback ?? "127.0.0.1"
}

function Open-WithEditor {
    param([string]$FilePath)
    if (-not (Test-Path $FilePath)) {
        Show-Balloon "LlamaHerd" "File not found: $(Split-Path $FilePath -Leaf)" ([System.Windows.Forms.ToolTipIcon]::Warning)
        return
    }
    $editor = $script:Settings.editor
    try {
        Start-Process -FilePath $editor -ArgumentList "`"$FilePath`""
    }
    catch {
        Write-Log "Failed to open $FilePath with '$editor': $($_.Exception.Message)"
        Show-Balloon "LlamaHerd" "Could not launch editor '$editor'. Check settings.json." ([System.Windows.Forms.ToolTipIcon]::Error)
    }
}

function Open-LiveLog {
    param(
        [string]$FilePath,
        [string]$Title = "LlamaHerd Live Log"
    )
    if (-not (Test-Path $FilePath)) {
        Show-Balloon "LlamaHerd" "Log file not found: $(Split-Path $FilePath -Leaf)" ([System.Windows.Forms.ToolTipIcon]::Warning)
        return
    }

    $escapedPath  = $FilePath.Replace("'", "''")
    $escapedTitle = $Title.Replace("'", "''")
    $cmd = "`$Host.UI.RawUI.WindowTitle = '$escapedTitle'; " +
           "Write-Host 'Streaming: $escapedPath (Ctrl+C to stop)' -ForegroundColor Cyan; " +
           "Get-Content -Path '$escapedPath' -Tail 100 -Wait"

    try {
        Start-Process -FilePath "pwsh.exe" -ArgumentList @("-NoLogo", "-NoExit", "-Command", $cmd)
    }
    catch {
        Write-Log "Failed to open live console for '$FilePath': $($_.Exception.Message)"
        Show-Balloon "LlamaHerd" "Could not launch PowerShell 7 console." ([System.Windows.Forms.ToolTipIcon]::Error)
    }
}

# --- Tray Icons ---
function New-StatusIcon {
    param([System.Drawing.Color]$BadgeColor)
    $size = 32
    $bmp = [System.Drawing.Bitmap]::new($size, $size)
    $g = [System.Drawing.Graphics]::FromImage($bmp)
    $g.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
    $g.InterpolationMode = [System.Drawing.Drawing2D.InterpolationMode]::HighQualityBicubic
    $g.Clear([System.Drawing.Color]::Transparent)

    $loadedCustom = $false
    if (Test-Path $IconPath) {
        try {
            $bytes = [System.IO.File]::ReadAllBytes($IconPath)
            $ms = [System.IO.MemoryStream]::new($bytes)
            $src = [System.Drawing.Image]::FromStream($ms)
            $g.DrawImage($src, 0, 0, $size, $size)
            $src.Dispose()
            $ms.Dispose()
            $loadedCustom = $true
        }
        catch {
            Write-Log "Could not load icon '$IconPath' (using fallback dot): $($_.Exception.Message)"
        }
    }

    $brush = [System.Drawing.SolidBrush]::new($BadgeColor)
    if ($loadedCustom) {
        $pen = [System.Drawing.Pen]::new([System.Drawing.Color]::FromArgb(230, 15, 15, 15), 2)
        $g.FillEllipse($brush, 15, 15, 15, 15)
        $g.DrawEllipse($pen, 15, 15, 15, 15)
    }
    else {
        $pen = [System.Drawing.Pen]::new([System.Drawing.Color]::FromArgb(180, 20, 20, 20), 2)
        $g.FillEllipse($brush, 4, 4, 24, 24)
        $g.DrawEllipse($pen, 4, 4, 24, 24)
    }
    $pen.Dispose(); $brush.Dispose(); $g.Dispose()

    $hIcon = $bmp.GetHicon()
    try {
        $tempIcon = [System.Drawing.Icon]::FromHandle($hIcon)
        return [System.Drawing.Icon]$tempIcon.Clone()
    }
    finally {
        $null = [NativeMethods.User32]::DestroyIcon($hIcon)
        $bmp.Dispose()
    }
}

function Initialize-TrayIcons {
    $script:Icons = @{
        Idle   = New-StatusIcon ([System.Drawing.Color]::FromArgb(25, 100, 220))
        Active = New-StatusIcon ([System.Drawing.Color]::FromArgb(46, 204, 113))
        Busy   = New-StatusIcon ([System.Drawing.Color]::FromArgb(241, 196, 15))
        Error  = New-StatusIcon ([System.Drawing.Color]::FromArgb(231, 76, 60))
    }
}

function Set-TrayState {
    param([string]$State, [string]$Tooltip, [string]$MenuLabel)
    $key = "$State|$Tooltip|$MenuLabel"
    if ($key -eq $script:LastTrayKey) { return }
    $script:LastTrayKey = $key

    if ($script:NotifyIcon -and $script:Icons.ContainsKey($State)) {
        $script:NotifyIcon.Icon = $script:Icons[$State]
        $script:NotifyIcon.Text = $Tooltip.Length -gt 63 ? $Tooltip.Substring(0, 60) + "..." : $Tooltip
    }
    if ($script:MiStatus) {
        $script:MiStatus.Text = $MenuLabel
    }
}

function Show-Balloon {
    param([string]$Title, [string]$Text, [System.Windows.Forms.ToolTipIcon]$Icon = [System.Windows.Forms.ToolTipIcon]::Info)
    if ($script:NotifyIcon) {
        $script:NotifyIcon.ShowBalloonTip(3000, $Title, $Text, $Icon)
    }
}

# --- Auto-Update (Semantic Release -> Build -> Exact Windows Target) ---
function Get-AssetFingerprint {
    param($Asset)
    return $Asset.digest ? [string]$Asset.digest : "$($Asset.size)_$($Asset.updated_at)"
}

function Get-LocalUpdateState {
    if (-not (Test-Path $UpdatePath)) { return $null }
    try {
        return Get-Content $UpdatePath -Raw | ConvertFrom-Json
    }
    catch {
        Write-Log "Ignoring unreadable update.json: $($_.Exception.Message)"
        return $null
    }
}

function Update-LlamaBinaries {
    param(
        [switch]$NotifyIfCurrent,
        [switch]$Internal
    )
    if (-not $Internal) {
        if ($script:IsBusy) { return $false }
        $script:IsBusy = $true
    }
    Set-TrayState -State "Busy" -Tooltip "LlamaHerd: Checking updates..." -MenuLabel "Status: Checking GitHub updates..."

    $downloadedFiles = [System.Collections.Generic.List[string]]::new()
    try {
        $repo   = $script:Settings.githubRepo
        $target = $script:Settings.buildTarget.Trim() -replace '^win-', ''

        $refs = @(Invoke-RestMethod -Uri "https://api.github.com/repos/$repo/git/matching-refs/tags/v" -Headers $script:ApiHeaders -TimeoutSec 20)
        $semverTags = @($refs |
            ForEach-Object { $_.ref -replace '^refs/tags/', '' } |
            Where-Object { $_ -match '^v\d+\.\d+\.\d+$' } |
            Sort-Object { [version]($_.TrimStart('v')) } -Descending)

        if ($semverTags.Count -eq 0) {
            Write-Log "No semantic release tags found. Skipping update."
            return $false
        }

        $semanticRelease = $null
        $nightlyAsset = $null
        foreach ($tag in ($semverTags | Select-Object -First 5)) {
            try {
                $rel = Invoke-RestMethod -Uri "https://api.github.com/repos/$repo/releases/tags/$tag" -Headers $script:ApiHeaders -TimeoutSec 20
                if (-not $rel.draft -and -not $rel.prerelease) {
                    $asset = $rel.assets | Where-Object { $_.name -eq "nightly-tag.txt" } | Select-Object -First 1
                    if ($asset) {
                        $semanticRelease = $rel
                        $nightlyAsset = $asset
                        break
                    }
                }
            }
            catch { continue }
        }

        if (-not $semanticRelease) {
            Write-Log "No published semantic release with nightly-tag.txt found. Skipping update."
            return $false
        }

        $semanticTag  = $semanticRelease.tag_name
        $buildTag     = (Invoke-RestMethod -Uri $nightlyAsset.browser_download_url -Headers $script:ApiHeaders -TimeoutSec 20).Trim()
        $buildRelease = Invoke-RestMethod -Uri "https://api.github.com/repos/$repo/releases/tags/$buildTag" -Headers $script:ApiHeaders -TimeoutSec 20

        $llamaAsset = $buildRelease.assets | Where-Object {
            $_.name -match "^llama-.*-bin-win-$([regex]::Escape($target))\.zip$"
        } | Select-Object -First 1

        if (-not $llamaAsset) {
            Write-Log "No Windows asset matching buildTarget '$target' found in build $buildTag."
            if ($NotifyIfCurrent) { Show-Balloon "LlamaHerd" "No asset found for buildTarget '$target'." ([System.Windows.Forms.ToolTipIcon]::Warning) }
            return $false
        }

        $runtimeAsset = $buildRelease.assets | Where-Object {
            $_.name -match "^cudart-llama-bin-win-$([regex]::Escape($target))\.zip$"
        } | Select-Object -First 1
        $remoteRuntimeFp = $runtimeAsset ? (Get-AssetFingerprint $runtimeAsset) : ""

        $localState       = Get-LocalUpdateState
        $serverExeMissing = -not (Test-Path (Join-Path $script:Settings.llamaDir "llama-server.exe"))
        $targetChanged    = ($null -ne $localState) -and ($localState.build_target -ne $target)

        $needLlama   = $serverExeMissing -or (-not $localState) -or ($localState.semantic_version -ne $semanticTag) -or ($localState.build_tag -ne $buildTag) -or $targetChanged
        $needRuntime = ($null -ne $runtimeAsset) -and ($serverExeMissing -or (-not $localState) -or $targetChanged -or ($localState.runtime_fingerprint -ne $remoteRuntimeFp))

        if (-not $needLlama -and -not $needRuntime) {
            Write-Log "Up to date: $semanticTag ($buildTag, $target)."
            if ($NotifyIfCurrent) { Show-Balloon "LlamaHerd" "Already up to date: $semanticTag ($target)" }
            return $false
        }

        Write-Log "Updating to $semanticTag ($buildTag, $target)..."
        Set-TrayState -State "Busy" -Tooltip "LlamaHerd: Downloading $semanticTag..." -MenuLabel "Status: Downloading $semanticTag..."

        if ($needRuntime) {
            $zipPath = Join-Path $env:TEMP $runtimeAsset.name
            Write-Log "Downloading $($runtimeAsset.name)..."
            Invoke-WebRequest -Uri $runtimeAsset.browser_download_url -OutFile $zipPath -Headers $script:ApiHeaders
            $downloadedFiles.Add($zipPath)
        }
        if ($needLlama) {
            $zipPath = Join-Path $env:TEMP $llamaAsset.name
            Write-Log "Downloading $($llamaAsset.name)..."
            Invoke-WebRequest -Uri $llamaAsset.browser_download_url -OutFile $zipPath -Headers $script:ApiHeaders
            $downloadedFiles.Add($zipPath)
        }

        Set-TrayState -State "Busy" -Tooltip "LlamaHerd: Installing $semanticTag..." -MenuLabel "Status: Installing $semanticTag..."
        Stop-ExistingServer

        if (-not (Test-Path $script:Settings.llamaDir)) {
            New-Item -Path $script:Settings.llamaDir -ItemType Directory -Force | Out-Null
        }
        elseif ($targetChanged -or (-not $localState)) {
            Write-Log "Cleaning old binaries in $($script:Settings.llamaDir) before extracting '$target'..."
            Get-ChildItem -Path $script:Settings.llamaDir -File -ErrorAction SilentlyContinue |
                Where-Object { $_.Extension -in ".dll", ".exe" } |
                Remove-Item -Force -ErrorAction SilentlyContinue
        }

        foreach ($zipPath in $downloadedFiles) {
            Write-Log "Extracting $(Split-Path $zipPath -Leaf) to $($script:Settings.llamaDir)..."
            Expand-Archive -Path $zipPath -DestinationPath $script:Settings.llamaDir -Force
        }

        [ordered]@{
            semantic_version    = $semanticTag
            build_tag           = $buildTag
            build_target        = $target
            runtime_fingerprint = $remoteRuntimeFp
            updated_at          = (Get-Date -Format "o")
        } | ConvertTo-Json | Set-Content -Path $UpdatePath

        Write-Log "Update completed successfully."
        Show-Balloon "LlamaHerd Updated" "Installed $semanticTag ($target)."
        return $true
    }
    catch {
        Write-Log "Update check failed: $($_.Exception.Message)"
        if ($NotifyIfCurrent) { Show-Balloon "LlamaHerd" "Update failed. Check llamaherd.log." ([System.Windows.Forms.ToolTipIcon]::Error) }
        return $false
    }
    finally {
        foreach ($zipPath in $downloadedFiles) {
            if (Test-Path $zipPath) { Remove-Item $zipPath -Force -ErrorAction SilentlyContinue }
        }
        if (-not $Internal) { $script:IsBusy = $false }
    }
}

# --- Generate Presets INI ---
function Build-PresetsIni {
    if (-not (Test-Path $ModelsCfgPath)) { throw "Models config not found: $ModelsCfgPath" }
    if (-not (Test-Path $script:Settings.modelsDir)) {
        New-Item -Path $script:Settings.modelsDir -ItemType Directory -Force | Out-Null
        Write-Log "Created models directory: $($script:Settings.modelsDir)"
    }

    $config = Get-Content $ModelsCfgPath -Raw | ConvertFrom-Json
    $lines = [System.Collections.Generic.List[string]]::new()

    $lines.Add("[*]")
    if ($config.defaults) {
        foreach ($prop in $config.defaults.PSObject.Properties) {
            $lines.Add("$($prop.Name) = $($prop.Value)")
        }
    }
    $lines.Add("")

    $ggufFiles = Get-ChildItem -Path $script:Settings.modelsDir -Filter "*.gguf" -Recurse -File | Where-Object {
        $name = $_.Name
        if ($name -match '(?i)mmproj') { return $false }
        if ($name -match '-\d{5}-of-\d{5}\.gguf$' -and $name -notmatch '-00001-of-\d{5}\.gguf$') { return $false }
        return $true
    } | Sort-Object FullName

    $usedNames = @{}
    foreach ($file in $ggufFiles) {
        $baseName = $file.BaseName -replace '-00001-of-\d{5}$', ''
        $modelName = $baseName
        if ($usedNames.ContainsKey($modelName)) { $modelName = "$($file.Directory.Name)-$baseName" }
        $suffix = 2
        while ($usedNames.ContainsKey($modelName)) {
            $modelName = "$($file.Directory.Name)-$baseName-$suffix"
            $suffix++
        }
        $usedNames[$modelName] = $true

        $mergedParams = [ordered]@{}
        if ($config.architectureProfiles) {
            foreach ($profile in $config.architectureProfiles) {
                if ($profile.pattern -and ($file.FullName -match $profile.pattern)) {
                    if ($profile.params) {
                        foreach ($prop in $profile.params.PSObject.Properties) {
                            $mergedParams[$prop.Name] = $prop.Value
                        }
                    }
                    break
                }
            }
        }
        if ($config.modelOverrides) {
            foreach ($override in $config.modelOverrides.PSObject.Properties) {
                if ($file.FullName -match [regex]::Escape($override.Name)) {
                    foreach ($prop in $override.Value.PSObject.Properties) {
                        $mergedParams[$prop.Name] = $prop.Value
                    }
                }
            }
        }

        $lines.Add("[$modelName]")
        $lines.Add("model = $($file.FullName)")
        foreach ($key in $mergedParams.Keys) { $lines.Add("$key = $($mergedParams[$key])") }
        $lines.Add("")
    }

    Set-Content -Path $PresetsPath -Value $lines
    Write-Log "Generated presets.ini with $($ggufFiles.Count) model(s)."
}

# --- Server Lifecycle & Router API ---
function Stop-ExistingServer {
    if ($script:ServerProcess -and -not $script:ServerProcess.HasExited) {
        try { $script:ServerProcess.Kill($true) } catch {}
        $script:ServerProcess = $null
    }
    if ($script:Settings -and $script:Settings.llamaDir) {
        $serverExe = Join-Path $script:Settings.llamaDir "llama-server.exe"
        $procs = Get-Process -Name "llama-server" -ErrorAction SilentlyContinue | Where-Object { $_.Path -eq $serverExe }
        if ($procs) {
            Write-Log "Stopping llama-server process(es) from $($script:Settings.llamaDir)..."
            $procs | Stop-Process -Force -ErrorAction SilentlyContinue
            Start-Sleep -Seconds 1
        }
    }
}

function Start-Server {
    $serverExe = Join-Path $script:Settings.llamaDir "llama-server.exe"
    if (-not (Test-Path $serverExe)) {
        throw "llama-server.exe not found at $serverExe. Verify 'buildTarget' in settings.json and check llamaherd.log."
    }

    Stop-ExistingServer
    if (Test-Path $ServerLogPath) { Remove-Item $ServerLogPath -Force -ErrorAction SilentlyContinue }

    $lanIp = Get-LanIp
    $port = $script:Settings.port
    Write-Log "Starting llama-server on http://$($script:Settings.bindHost):${port} (LAN: http://${lanIp}:${port})"

    $serverArgs = [System.Collections.Generic.List[string]]@(
        "--host", $script:Settings.bindHost,
        "--port", "$port",
        "--models-preset", "`"$PresetsPath`"",
        "--models-max", "$($script:Settings.modelsMax)",
        "--sleep-idle-seconds", "$($script:Settings.sleepIdleSeconds)",
        "--log-colors", "off",
        "--log-file", "`"$ServerLogPath`""
    )

    if ($script:Settings.apiKey) {
        $serverArgs.Add("--api-key")
        $serverArgs.Add("`"$($script:Settings.apiKey)`"")
    }
    if ($script:Settings.corsOrigins) {
        $serverArgs.Add("--cors-origins")
        $serverArgs.Add("`"$($script:Settings.corsOrigins)`"")
    }

    $script:ServerProcess = Start-Process -FilePath $serverExe `
        -ArgumentList $serverArgs `
        -WorkingDirectory $script:Settings.llamaDir `
        -NoNewWindow `
        -PassThru

    Set-TrayState -State "Idle" -Tooltip "LlamaHerd: Idle (0 models)" -MenuLabel "Status: Idle (0 models loaded)"
}

function Get-ModelStatusValue {
    param($Item)
    if ($null -eq $Item.status) { return "unloaded" }
    return ($Item.status -is [string]) ? $Item.status : [string]($Item.status.value ?? "unloaded")
}

function Sync-ServerStatus {
    if ($script:IsBusy) { return }

    if ($null -eq $script:ServerProcess -or $script:ServerProcess.HasExited) {
        $script:LoadedModels = @()
        $script:MiUnload.Enabled = $false
        Set-TrayState -State "Error" -Tooltip "LlamaHerd: Server stopped" -MenuLabel "Status: Error (check llama-server.log)"
        return
    }

    $cts = [System.Threading.CancellationTokenSource]::new(500)
    try {
        $raw = $script:HttpClient.GetStringAsync("http://$(Get-LocalHost):$($script:Settings.port)/models", $cts.Token).GetAwaiter().GetResult()
        $data = ($raw | ConvertFrom-Json).data

        $loading  = @($data | Where-Object { (Get-ModelStatusValue $_) -in @("loading", "downloading") })
        $loaded   = @($data | Where-Object { (Get-ModelStatusValue $_) -eq "loaded" })
        $sleeping = @($data | Where-Object { (Get-ModelStatusValue $_) -eq "sleeping" })

        $script:LoadedModels = @($loaded + $sleeping | ForEach-Object { $_.id })
        $script:MiUnload.Enabled = ($script:LoadedModels.Count -gt 0)

        if ($loading.Count -gt 0) {
            $name = $loading[0].id
            Set-TrayState -State "Busy" -Tooltip "LlamaHerd: Loading $name" -MenuLabel "Status: Loading $name"
        }
        elseif ($loaded.Count -gt 0) {
            $names = ($loaded | ForEach-Object { $_.id }) -join ", "
            Set-TrayState -State "Active" -Tooltip "LlamaHerd: $names" -MenuLabel "Active: $names"
        }
        elseif ($sleeping.Count -gt 0) {
            $name = $sleeping[0].id
            Set-TrayState -State "Idle" -Tooltip "LlamaHerd: Sleeping ($name)" -MenuLabel "Status: Sleeping ($name)"
        }
        else {
            Set-TrayState -State "Idle" -Tooltip "LlamaHerd: Idle (0 models)" -MenuLabel "Status: Idle (0 models loaded)"
        }
    }
    catch {
        Set-TrayState -State "Busy" -Tooltip "LlamaHerd: Starting router..." -MenuLabel "Status: Waiting for router API..."
    }
    finally {
        $cts.Dispose()
    }
}

function Invoke-UnloadModels {
    if ($script:IsBusy -or $script:LoadedModels.Count -eq 0) { return }
    $script:IsBusy = $true
    Set-TrayState -State "Busy" -Tooltip "LlamaHerd: Unloading model..." -MenuLabel "Status: Unloading model..."
    try {
        foreach ($id in $script:LoadedModels) {
            $payload = @{ model = $id } | ConvertTo-Json -Compress
            $content = [System.Net.Http.StringContent]::new($payload, [System.Text.Encoding]::UTF8, "application/json")
            try {
                $resp = $script:HttpClient.PostAsync("http://$(Get-LocalHost):$($script:Settings.port)/models/unload", $content).GetAwaiter().GetResult()
                try {
                    if (-not $resp.IsSuccessStatusCode) {
                        throw "HTTP $([int]$resp.StatusCode) ($($resp.ReasonPhrase))"
                    }
                }
                finally { $resp.Dispose() }
            }
            finally { $content.Dispose() }
            Write-Log "Unloaded model: $id"
        }
        Show-Balloon "LlamaHerd" "Model unloaded and VRAM freed."
    }
    catch {
        Write-Log "Unload failed: $($_.Exception.Message)"
        Show-Balloon "LlamaHerd" "Failed to unload model. Check llamaherd.log." ([System.Windows.Forms.ToolTipIcon]::Error)
    }
    finally {
        $script:IsBusy = $false
        Sync-ServerStatus
    }
}

function Invoke-ReloadAll {
    if ($script:IsBusy) { return }
    $script:IsBusy = $true
    Set-TrayState -State "Busy" -Tooltip "LlamaHerd: Reloading..." -MenuLabel "Status: Reloading config & models..."
    try {
        Load-Settings
        if (-not (Test-Path $script:Settings.llamaDir)) {
            New-Item -Path $script:Settings.llamaDir -ItemType Directory -Force | Out-Null
        }
        $serverExe     = Join-Path $script:Settings.llamaDir "llama-server.exe"
        $target        = $script:Settings.buildTarget.Trim() -replace '^win-', ''
        $localState    = Get-LocalUpdateState
        $targetChanged = (-not $localState) -or ($localState.build_target -ne $target)
        if (($targetChanged -or -not (Test-Path $serverExe)) -and $script:Settings.enableAutoUpdate) {
            $null = Update-LlamaBinaries -Internal
        }
        Build-PresetsIni
        Start-Server
        Show-Balloon "LlamaHerd" "Config and models reloaded."
    }
    catch {
        Write-Log "Reload failed: $($_.Exception.Message)"
        Show-Balloon "LlamaHerd" "Reload failed. Check llamaherd.log." ([System.Windows.Forms.ToolTipIcon]::Error)
    }
    finally {
        $script:IsBusy = $false
        Sync-ServerStatus
    }
}

# --- Tray UI Setup ---
function Initialize-TrayUi {
    $script:NotifyIcon = [System.Windows.Forms.NotifyIcon]::new()
    $script:NotifyIcon.Icon = $script:Icons.Busy
    $script:NotifyIcon.Text = "LlamaHerd: Starting..."
    $script:NotifyIcon.Visible = $true

    $menu = [System.Windows.Forms.ContextMenuStrip]::new()

    $script:MiStatus = [System.Windows.Forms.ToolStripMenuItem]::new("Status: Starting...")
    $script:MiStatus.Enabled = $false

    $miOpenUi = [System.Windows.Forms.ToolStripMenuItem]::new("Open Web UI")
    $miOpenUi.Add_Click({ Start-Process "http://$(Get-LocalHost):$($script:Settings.port)" })

    $miCopyLan = [System.Windows.Forms.ToolStripMenuItem]::new("Copy LAN URL")
    $miCopyLan.Add_Click({
        $url = "http://$(Get-LanIp):$($script:Settings.port)"
        Set-Clipboard -Value $url
        Show-Balloon "LlamaHerd" "Copied to clipboard: $url"
    })

    $script:MiUnload = [System.Windows.Forms.ToolStripMenuItem]::new("Unload Model")
    $script:MiUnload.Enabled = $false
    $script:MiUnload.Add_Click({ Invoke-UnloadModels })

    $miReload = [System.Windows.Forms.ToolStripMenuItem]::new("Reload Models && Config")
    $miReload.Add_Click({ Invoke-ReloadAll })

    $miEditSettings = [System.Windows.Forms.ToolStripMenuItem]::new("Edit settings.json")
    $miEditSettings.Add_Click({ Open-WithEditor $SettingsPath })

    $miEditModels = [System.Windows.Forms.ToolStripMenuItem]::new("Edit models.json")
    $miEditModels.Add_Click({ Open-WithEditor $ModelsCfgPath })

    $miUpdate = [System.Windows.Forms.ToolStripMenuItem]::new("Check for Updates")
    $miUpdate.Add_Click({
        if ($script:IsBusy) { return }
        try {
            Load-Settings
            $updated = Update-LlamaBinaries -NotifyIfCurrent
            if ($updated -or $null -eq $script:ServerProcess -or $script:ServerProcess.HasExited) {
                Build-PresetsIni
                Start-Server
            }
        }
        catch {
            Write-Log "Update action failed: $($_.Exception.Message)"
            Show-Balloon "LlamaHerd" "Update failed. Check llamaherd.log." ([System.Windows.Forms.ToolTipIcon]::Error)
        }
        finally {
            Sync-ServerStatus
        }
    })

    $miLogs = [System.Windows.Forms.ToolStripMenuItem]::new("Open Logs")

    $miLiveServer = [System.Windows.Forms.ToolStripMenuItem]::new("Live Console: llama-server")
    $miLiveServer.Add_Click({ Open-LiveLog -FilePath $ServerLogPath -Title "llama-server Live Log" })

    $miLiveManager = [System.Windows.Forms.ToolStripMenuItem]::new("Live Console: LlamaHerd")
    $miLiveManager.Add_Click({ Open-LiveLog -FilePath $LogPath -Title "LlamaHerd Live Log" })

    $miLogManager = [System.Windows.Forms.ToolStripMenuItem]::new("LlamaHerd Log (Editor)")
    $miLogManager.Add_Click({ Open-WithEditor $LogPath })

    $miLogServer = [System.Windows.Forms.ToolStripMenuItem]::new("llama-server Log (Editor)")
    $miLogServer.Add_Click({ Open-WithEditor $ServerLogPath })

    $null = $miLogs.DropDownItems.Add($miLiveServer)
    $null = $miLogs.DropDownItems.Add($miLiveManager)
    $null = $miLogs.DropDownItems.Add([System.Windows.Forms.ToolStripSeparator]::new())
    $null = $miLogs.DropDownItems.Add($miLogManager)
    $null = $miLogs.DropDownItems.Add($miLogServer)

    $miExit = [System.Windows.Forms.ToolStripMenuItem]::new("Exit")
    $miExit.Add_Click({ $script:ExitRequested = $true })

    $menu.Items.AddRange([System.Windows.Forms.ToolStripItem[]]@(
        $script:MiStatus,
        [System.Windows.Forms.ToolStripSeparator]::new(),
        $miOpenUi,
        $miCopyLan,
        $script:MiUnload,
        [System.Windows.Forms.ToolStripSeparator]::new(),
        $miReload,
        $miEditSettings,
        $miEditModels,
        $miUpdate,
        $miLogs,
        [System.Windows.Forms.ToolStripSeparator]::new(),
        $miExit
    ))

    $script:NotifyIcon.ContextMenuStrip = $menu
    $script:NotifyIcon.Add_DoubleClick({ Start-Process "http://$(Get-LocalHost):$($script:Settings.port)" })
}

# --- Main ---
try {
    $script:Mutex = [System.Threading.Mutex]::new($false, "Local\LlamaHerd_SingleInstance")
    $script:MutexOwned = $script:Mutex.WaitOne(0, $false)
    if (-not $script:MutexOwned) {
        Write-Host "LlamaHerd is already running."
        return
    }

    Trim-LogFile
    Load-Settings
    Initialize-TrayIcons
    Initialize-TrayUi

    if (-not (Test-Path $script:Settings.llamaDir)) { New-Item -Path $script:Settings.llamaDir -ItemType Directory -Force | Out-Null }
    if ($script:Settings.enableAutoUpdate) { $null = Update-LlamaBinaries }
    Build-PresetsIni
    Start-Server
    Sync-ServerStatus

    $lastPoll = [datetime]::UtcNow
    while (-not $script:ExitRequested) {
        [System.Windows.Forms.Application]::DoEvents()
        if (([datetime]::UtcNow - $lastPoll).TotalMilliseconds -ge $script:Settings.pollIntervalMs) {
            Sync-ServerStatus
            $lastPoll = [datetime]::UtcNow
        }
        Start-Sleep -Milliseconds 50
    }
}
catch {
    Write-Log "Fatal error: $($_.Exception.Message)"
    [void][System.Windows.Forms.MessageBox]::Show(
        "$($_.Exception.Message)`n`nCheck llamaherd.log for details.",
        "LlamaHerd - Startup Error",
        [System.Windows.Forms.MessageBoxButtons]::OK,
        [System.Windows.Forms.MessageBoxIcon]::Error
    )
    exit 1
}
finally {
    if ($script:MutexOwned) {
        Stop-ExistingServer
    }
    if ($script:NotifyIcon) {
        $script:NotifyIcon.Visible = $false
        $script:NotifyIcon.Dispose()
    }
    foreach ($icon in $script:Icons.Values) {
        if ($icon) { $icon.Dispose() }
    }
    if ($script:HttpClient) {
        $script:HttpClient.Dispose()
    }
    if ($script:Mutex) {
        if ($script:MutexOwned) { $script:Mutex.ReleaseMutex() }
        $script:Mutex.Dispose()
    }
}
