param(
    [switch]$NoBrowser,
    [int]$HttpPort = 8080,
    [int]$HttpsPort = 8443,
    [string]$OllamaUrl = ""
)

$ErrorActionPreference = "Continue"
$rootDir = $PSScriptRoot
$serveScript = Join-Path $rootDir "webui\serve-ui.ps1"

# Recommended Ollama tuning for responsive single-user local inference
$env:OLLAMA_HOST = "127.0.0.1:11434"
$env:OLLAMA_NUM_PARALLEL = "1"
$env:OLLAMA_ORIGINS = "http://127.0.0.1:$HttpPort,http://localhost:$HttpPort,https://127.0.0.1:$HttpsPort,https://localhost:$HttpsPort"

# Sweep any orphaned Onyx-owned headless Edge/Chrome PDF workers from an earlier crash
try {
    Get-CimInstance Win32_Process -Filter "Name='msedge.exe' OR Name='chrome.exe'" -ErrorAction SilentlyContinue |
        Where-Object { $_.CommandLine -and ($_.CommandLine -match '--user-data-dir=.*onyx_pdf_') } |
        ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }
} catch {}

# Enable Flash Attention & quantized KV cache + optional remote Ollama URL (reads user overrides from webui\data\settings.json)
$flashAttnVal = "1"
$kvCacheVal = "q8_0"
$effectiveOllamaUrl = if (-not [string]::IsNullOrWhiteSpace($OllamaUrl)) { $OllamaUrl.Trim() } elseif (-not [string]::IsNullOrWhiteSpace($env:ONYX_OLLAMA_URL)) { $env:ONYX_OLLAMA_URL.Trim() } else { "" }
$settingsPath = Join-Path $rootDir "webui\data\settings.json"
if (Test-Path -LiteralPath $settingsPath) {
    try {
        $rawCfg = ([System.IO.File]::ReadAllText($settingsPath, [System.Text.Encoding]::UTF8) -replace "^\uFEFF", "").Trim()
        if ($rawCfg) {
            $parsedCfg = $rawCfg | ConvertFrom-Json
            if ($parsedCfg -and $parsedCfg.runtimeOpts) {
                if ($null -ne $parsedCfg.runtimeOpts.ollamaFlashAttn) {
                    $flashAttnVal = if ([bool]$parsedCfg.runtimeOpts.ollamaFlashAttn) { "1" } else { "0" }
                }
                if ($parsedCfg.runtimeOpts.ollamaKvCacheType -in @("f16", "q8_0", "q4_0")) {
                    $kvCacheVal = [string]$parsedCfg.runtimeOpts.ollamaKvCacheType
                }
            }
            if (-not $effectiveOllamaUrl -and $parsedCfg -and $parsedCfg.ollamaUrl) {
                $effectiveOllamaUrl = ([string]$parsedCfg.ollamaUrl).Trim()
            }
        }
    } catch {}
}
$isRemoteOllama = $false
if ($effectiveOllamaUrl) {
    $normOl = $effectiveOllamaUrl
    if ($normOl -notmatch '^https?://') { $normOl = "http://$normOl" }
    $olUri = $null
    if ([System.Uri]::TryCreate($normOl, [System.UriKind]::Absolute, [ref]$olUri) -and $olUri.Scheme -in @("http","https") -and $olUri.Host) {
        $hLow = $olUri.Host.ToLowerInvariant()
        if ($hLow -notin @("127.0.0.1","localhost","::1","0.0.0.0")) {
            $isRemoteOllama = $true
        }
        $env:ONYX_OLLAMA_URL = $normOl.TrimEnd('/')
    }
}
$hasNvidia = [bool](Get-Command nvidia-smi -ErrorAction SilentlyContinue)
if ($hasNvidia) {
    $env:OLLAMA_FLASH_ATTENTION = $flashAttnVal
    $env:OLLAMA_KV_CACHE_TYPE = $kvCacheVal
}

function Find-OllamaExe {
    $cmd = Get-Command ollama -ErrorAction SilentlyContinue
    if ($cmd -and $cmd.Source -and (Test-Path $cmd.Source)) { return $cmd.Source }
    $candidates = @(
        (Join-Path $env:LOCALAPPDATA "Programs\Ollama\ollama.exe"),
        (Join-Path $env:ProgramFiles "Ollama\ollama.exe"),
        (Join-Path ${env:ProgramFiles(x86)} "Ollama\ollama.exe")
    )
    foreach ($c in $candidates) {
        if ($c -and (Test-Path $c)) { return $c }
    }
    return $null
}

# Start local Ollama only when configured for localhost (skip auto-start when pointing at a remote/Tailscale box)
if ($isRemoteOllama) {
    if (-not $NoBrowser) {
        Write-Host "Using remote Ollama server: $($env:ONYX_OLLAMA_URL)"
    }
} else {
    $ollamaListening = Get-NetTCPConnection -LocalPort 11434 -State Listen -ErrorAction SilentlyContinue
    if (-not $ollamaListening) {
        $ollamaExe = Find-OllamaExe
        if ($ollamaExe) {
            Start-Process -FilePath $ollamaExe -ArgumentList "serve" -WindowStyle Hidden
            for ($i = 0; $i -lt 25; $i++) {
                Start-Sleep -Milliseconds 300
                if (Get-NetTCPConnection -LocalPort 11434 -State Listen -ErrorAction SilentlyContinue) { break }
            }
        } elseif (-not $NoBrowser) {
            Write-Warning "Ollama was not found. Install it from https://ollama.com/download or set a remote Ollama URL in Settings > System & GPU."
        }
    }
}

# Start Onyx Multi-Threaded Web UI Server
$uiListening = Get-NetTCPConnection -LocalPort $HttpPort -State Listen -ErrorAction SilentlyContinue
if (-not $uiListening) {
    $argList = @(
        "-NoProfile", "-ExecutionPolicy", "Bypass", "-WindowStyle", "Hidden",
        "-File", "`"$serveScript`"",
        "-HttpPort", "$HttpPort",
        "-HttpsPort", "$HttpsPort"
    )
    Start-Process -FilePath "powershell.exe" -ArgumentList $argList -WindowStyle Hidden
    for ($i = 0; $i -lt 25; $i++) {
        Start-Sleep -Milliseconds 250
        if (Get-NetTCPConnection -LocalPort $HttpPort -State Listen -ErrorAction SilentlyContinue) { break }
    }
}

if (-not $NoBrowser) {
    Start-Process "http://127.0.0.1:$HttpPort/"
}
