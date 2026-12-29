# Onyx — Portable Multi-Threaded Server Worker Library
# Executed inside RunspacePool worker threads; all functions use global: scope so each Runspace caches them once.

function global:ConvertFrom-JsonLarge {
    param([string]$JsonText)
    if ([string]::IsNullOrWhiteSpace($JsonText)) { return $null }
    Add-Type -AssemblyName System.Web.Extensions -ErrorAction SilentlyContinue
    $ser = New-Object System.Web.Script.Serialization.JavaScriptSerializer
    $ser.MaxJsonLength = 67108864
    $ser.RecursionLimit = 100
    return ,$ser.DeserializeObject($JsonText)
}

function global:ConvertTo-JsonLarge {
    param($InputObject)
    Add-Type -AssemblyName System.Web.Extensions -ErrorAction SilentlyContinue
    $ser = New-Object System.Web.Script.Serialization.JavaScriptSerializer
    $ser.MaxJsonLength = 67108864
    $ser.RecursionLimit = 100
    return $ser.Serialize($InputObject)
}

function global:Get-FlatChatsList {
    param($Node)
    $flat = New-Object System.Collections.ArrayList
    function Add-ChatNode($n) {
        if ($null -eq $n) { return }
        if ($n -is [System.Collections.IDictionary]) {
            if ($n.ContainsKey("id") -and $n.ContainsKey("messages")) {
                [void]$flat.Add($n)
            } elseif ($n.ContainsKey("value") -and $n.ContainsKey("Count")) {
                Add-ChatNode $n["value"]
            }
            return
        }
        if ($n -is [System.Collections.IEnumerable] -and -not ($n -is [string])) {
            foreach ($item in $n) { Add-ChatNode $item }
            return
        }
        if ($null -ne $n.id -and $null -ne $n.messages) {
            [void]$flat.Add($n)
        }
    }
    Add-ChatNode $Node
    return $flat
}

function global:Set-JsonProp {
    param($Obj, [string]$Key, $Value)
    if ($null -eq $Obj) { return }
    if ($Obj -is [System.Collections.IDictionary]) {
        $Obj[$Key] = $Value
    } else {
        $Obj | Add-Member -NotePropertyName $Key -NotePropertyValue $Value -Force
    }
}

function global:Get-WebExceptionDetails {
    param($Exception)
    $webEx = $null
    $cur = $Exception
    $depth = 0
    while ($cur -and $depth -lt 8) {
        if ($cur -is [System.Net.WebException]) { $webEx = $cur; break }
        $cur = $cur.InnerException
        $depth++
    }
    $msg = if ($Exception) { [string]$Exception.Message } else { "Unknown error" }
    $statusCode = 0
    if ($webEx) {
        $msg = [string]$webEx.Message
        if ($webEx.Response) {
            try {
                if ($webEx.Response -is [System.Net.HttpWebResponse]) {
                    $statusCode = [int]$webEx.Response.StatusCode
                }
                $errSr = New-Object System.IO.StreamReader($webEx.Response.GetResponseStream(), [System.Text.Encoding]::UTF8)
                $errBody = $errSr.ReadToEnd()
                $errSr.Close()
                if ($errBody) {
                    try {
                        $ej = $errBody | ConvertFrom-Json
                        if ($ej.error) { $msg = [string]$ej.error } else { $msg = $errBody }
                    } catch { $msg = $errBody }
                }
            } catch {}
        }
    }
    return @{ Message = $msg; StatusCode = $statusCode; IsWebException = ($null -ne $webEx) }
}

function global:Find-TailscaleExePath {
    $cmd = Get-Command tailscale -ErrorAction SilentlyContinue
    if ($cmd -and $cmd.Source -and (Test-Path $cmd.Source)) { return $cmd.Source }
    $fallback = Join-Path $env:ProgramFiles "Tailscale\tailscale.exe"
    if ($fallback -and (Test-Path $fallback)) { return $fallback }
    return $null
}

# ==============================================================================
# AUTHENTICATION, SESSIONS, GUEST RBAC & AUDIT LOG
# ==============================================================================
function global:Get-StudioPin {
    param($State)
    [System.Threading.Monitor]::Enter($State.PinLock)
    try {
        if (-not (Test-Path $State.PinFile)) {
            $rng = [System.Security.Cryptography.RNGCryptoServiceProvider]::new()
            $bytes = New-Object byte[] 6
            $rng.GetBytes($bytes)
            $rng.Dispose()
            $genPin = -join (0..5 | ForEach-Object { [char]([int][char]'0' + ($bytes[$_] % 10)) })
            [System.IO.File]::WriteAllText($State.PinFile, $genPin, (New-Object System.Text.UTF8Encoding($false)))
        }
        $raw = [System.IO.File]::ReadAllText($State.PinFile, [System.Text.Encoding]::UTF8)
        $clean = ($raw -replace "^\uFEFF", "").Trim()
        return $clean
    } finally {
        [System.Threading.Monitor]::Exit($State.PinLock)
    }
}

function global:Set-StudioPin {
    param($State, [string]$NewPin)
    $clean = ($NewPin -replace "^\uFEFF", "").Trim()
    [System.Threading.Monitor]::Enter($State.PinLock)
    try {
        [System.IO.File]::WriteAllText($State.PinFile, $clean, (New-Object System.Text.UTF8Encoding($false)))
    } finally {
        [System.Threading.Monitor]::Exit($State.PinLock)
    }
}

function global:Get-GuestConfig {
    param($State)
    $def = @{ enabled = $false; pin = ""; allowUncensored = $false; allowWebSearch = $false }
    if (-not $State.GuestConfigFile -or -not (Test-Path $State.GuestConfigFile)) { return $def }
    [System.Threading.Monitor]::Enter($State.GuestLock)
    try {
        $raw = [System.IO.File]::ReadAllText($State.GuestConfigFile, [System.Text.Encoding]::UTF8)
        $clean = ($raw -replace "^\uFEFF", "").Trim()
        if ([string]::IsNullOrWhiteSpace($clean)) { return $def }
        $p = $clean | ConvertFrom-Json
        $pinStr = if ($p.pin) { ([string]$p.pin).Trim() } else { "" }
        $isEnabled = [bool]$p.enabled -and ($pinStr.Length -ge 4)
        return @{
            enabled = $isEnabled
            pin = $pinStr
            allowUncensored = [bool]$p.allowUncensored
            allowWebSearch = [bool]$p.allowWebSearch
        }
    } catch {
        return $def
    } finally {
        [System.Threading.Monitor]::Exit($State.GuestLock)
    }
}

function global:Set-GuestConfig {
    param($State, [bool]$Enabled, [string]$Pin, [bool]$AllowUncensored, [bool]$AllowWebSearch)
    $cleanPin = if ($Pin) { ($Pin -replace "^\uFEFF", "").Trim() } else { "" }
    $obj = @{
        enabled = ($Enabled -and $cleanPin.Length -ge 4)
        pin = $cleanPin
        allowUncensored = $AllowUncensored
        allowWebSearch = $AllowWebSearch
    }
    $json = $obj | ConvertTo-Json -Compress
    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    [System.Threading.Monitor]::Enter($State.GuestLock)
    try {
        [System.IO.File]::WriteAllText($State.GuestConfigFile, $json, $utf8NoBom)
    } finally {
        [System.Threading.Monitor]::Exit($State.GuestLock)
    }
    return $obj
}

function global:Revoke-GuestSessions {
    param($State)
    [System.Threading.Monitor]::Enter($State.AuthLock)
    try {
        $toRemove = @()
        foreach ($k in $State.Sessions.Keys) {
            if ($State.Sessions[$k].Role -eq "guest") { $toRemove += $k }
        }
        foreach ($k in $toRemove) { $State.Sessions.Remove($k) | Out-Null }
    } finally {
        [System.Threading.Monitor]::Exit($State.AuthLock)
    }
}

function global:Revoke-AdminSessions {
    param($State, [string]$ExceptToken = "")
    [System.Threading.Monitor]::Enter($State.AuthLock)
    try {
        $toRemove = @()
        foreach ($k in $State.Sessions.Keys) {
            if ($State.Sessions[$k].Role -eq "admin" -and $k -ne $ExceptToken) { $toRemove += $k }
        }
        foreach ($k in $toRemove) { $State.Sessions.Remove($k) | Out-Null }
    } finally {
        [System.Threading.Monitor]::Exit($State.AuthLock)
    }
}

function global:Get-RecentAuditLog {
    param($State, [int]$Limit = 80)
    $entries = New-Object System.Collections.ArrayList
    [System.Threading.Monitor]::Enter($State.LogLock)
    try {
        if (-not $State.AuditLogFile -or -not (Test-Path $State.AuditLogFile)) { return @() }
        $lines = [System.IO.File]::ReadAllLines($State.AuditLogFile, [System.Text.Encoding]::UTF8)
        for ($i = $lines.Length - 1; $i -ge 0 -and $entries.Count -lt $Limit; $i--) {
            $ln = $lines[$i].Trim()
            if (-not $ln) { continue }
            if ($ln -match '^([^|]+)\|\s*IP=([^|]*)\|\s*ACTION=([^|]*)\|\s*OK=([^|]*)\|\s*TARGET=(.*)$') {
                [void]$entries.Add(@{
                    timestamp = $Matches[1].Trim()
                    ip = $Matches[2].Trim()
                    action = $Matches[3].Trim()
                    ok = ($Matches[4].Trim() -ieq "True")
                    target = $Matches[5].Trim()
                })
            } else {
                [void]$entries.Add(@{ timestamp = ""; ip = ""; action = "LOG"; ok = $true; target = $ln })
            }
        }
    } catch {
        return @()
    } finally {
        [System.Threading.Monitor]::Exit($State.LogLock)
    }
    return @($entries.ToArray())
}

function global:Write-AgentAuditLog {
    param($State, [string]$RemoteIp, [string]$Action, [string]$Target, [bool]$Ok)
    try {
        $ts = (Get-Date).ToString("yyyy-MM-dd HH:mm:ss")
        $safeTarget = ($Target -replace "`r|`n", " ")
        if ($safeTarget.Length -gt 240) { $safeTarget = $safeTarget.Substring(0, 240) + "..." }
        $line = "$ts | IP=$RemoteIp | ACTION=$Action | OK=$Ok | TARGET=$safeTarget`r`n"
        [System.Threading.Monitor]::Enter($State.LogLock)
        try {
            [System.IO.File]::AppendAllText($State.AuditLogFile, $line, (New-Object System.Text.UTF8Encoding($false)))
        } finally {
            [System.Threading.Monitor]::Exit($State.LogLock)
        }
    } catch {}
}

function global:Test-RemoteLockout {
    param($State, [string]$RemoteIp)
    [System.Threading.Monitor]::Enter($State.AuthLock)
    try {
        if ($State.AuthFailures.ContainsKey($RemoteIp)) {
            $rec = $State.AuthFailures[$RemoteIp]
            if ($rec.LockUntil -gt [DateTime]::UtcNow) {
                $secs = [int][Math]::Ceiling(($rec.LockUntil - [DateTime]::UtcNow).TotalSeconds)
                return [Math]::Max(1, $secs)
            } elseif ($rec.Count -ge 5) {
                $State.AuthFailures.Remove($RemoteIp) | Out-Null
            }
        }
        return 0
    } finally {
        [System.Threading.Monitor]::Exit($State.AuthLock)
    }
}

function global:Register-AuthAttempt {
    param($State, [string]$RemoteIp, [bool]$Success)
    [System.Threading.Monitor]::Enter($State.AuthLock)
    try {
        $now = [DateTime]::UtcNow
        $staleKeys = @()
        foreach ($fk in $State.AuthFailures.Keys) {
            $frec = $State.AuthFailures[$fk]
            if ($frec.Count -ge 5 -and $frec.LockUntil -lt $now) { $staleKeys += $fk }
        }
        foreach ($sk in $staleKeys) { $State.AuthFailures.Remove($sk) | Out-Null }
        if ($State.AuthFailures.Count -gt 200) {
            $extraKeys = @($State.AuthFailures.Keys | Where-Object { $State.AuthFailures[$_].LockUntil -lt $now } | Select-Object -First 50)
            foreach ($ek in $extraKeys) { $State.AuthFailures.Remove($ek) | Out-Null }
        }
        if ($Success) {
            if ($State.AuthFailures.ContainsKey($RemoteIp)) { $State.AuthFailures.Remove($RemoteIp) | Out-Null }
            return 0
        }
        $rec = if ($State.AuthFailures.ContainsKey($RemoteIp)) { $State.AuthFailures[$RemoteIp] } else { @{ Count = 0; LockUntil = [DateTime]::MinValue } }
        $rec.Count = [int]$rec.Count + 1
        if ($rec.Count -ge 5) { $rec.LockUntil = $now.AddSeconds(60) }
        $State.AuthFailures[$RemoteIp] = $rec
        return $rec.Count
    } finally {
        [System.Threading.Monitor]::Exit($State.AuthLock)
    }
}

function global:New-StudioSessionToken {
    param($State, [string]$RemoteIp, [string]$Role = "admin")
    $bytes = New-Object byte[] 32
    $rng = [System.Security.Cryptography.RNGCryptoServiceProvider]::new()
    $rng.GetBytes($bytes)
    $rng.Dispose()
    $token = ([System.BitConverter]::ToString($bytes)).Replace("-", "").ToLowerInvariant()
    $normRole = if ($Role -eq "guest") { "guest" } else { "admin" }

    [System.Threading.Monitor]::Enter($State.AuthLock)
    try {
        $now = [DateTime]::UtcNow
        $expired = @()
        foreach ($k in $State.Sessions.Keys) {
            if ($State.Sessions[$k].Expires -lt $now) { $expired += $k }
        }
        foreach ($k in $expired) { $State.Sessions.Remove($k) | Out-Null }
        $State.Sessions[$token] = @{
            Ip = $RemoteIp
            Role = $normRole
            Created = $now
            Expires = if ($normRole -eq "guest") { $now.AddHours(24) } else { $now.AddDays(7) }
        }
    } finally {
        [System.Threading.Monitor]::Exit($State.AuthLock)
    }
    return $token
}

function global:Get-StudioSession {
    param($State, [string]$Token)
    if ([string]::IsNullOrWhiteSpace($Token)) { return @{ Valid = $false; Role = "" } }
    [System.Threading.Monitor]::Enter($State.AuthLock)
    try {
        if ($State.Sessions.ContainsKey($Token)) {
            $s = $State.Sessions[$Token]
            if ($s.Expires -gt [DateTime]::UtcNow) {
                $r = if ($s.Role) { [string]$s.Role } else { "admin" }
                return @{ Valid = $true; Role = $r }
            }
            $State.Sessions.Remove($Token) | Out-Null
        }
        return @{ Valid = $false; Role = "" }
    } finally {
        [System.Threading.Monitor]::Exit($State.AuthLock)
    }
}

function global:Remove-StudioSession {
    param($State, [string]$Token)
    if ([string]::IsNullOrWhiteSpace($Token)) { return }
    [System.Threading.Monitor]::Enter($State.AuthLock)
    try {
        if ($State.Sessions.ContainsKey($Token)) { $State.Sessions.Remove($Token) | Out-Null }
    } finally {
        [System.Threading.Monitor]::Exit($State.AuthLock)
    }
}

# ==============================================================================
# UNIVERSAL HARDWARE DETECTION & TIERED OLLAMA MODEL RECOMMENDATIONS
# ==============================================================================
function global:Get-RecommendedModelsForTier {
    param([string]$Tier = "mid")
    switch ($Tier) {
        "ultra" {
            return @(
                @{ id = "qwen3:32b"; shortName = "Qwen 3 32B"; reason = "(Flagship Reasoning)"; sizeLabel = "~20 GB"; ctx = 32768; vision = $false; supportsThink = $true; color = "#22d3ee"; description = "Top-tier local reasoning, analysis, and complex coding." },
                @{ id = "gemma3:27b"; shortName = "Gemma 3 27B"; reason = "(Writing & Vision)"; sizeLabel = "~17 GB"; ctx = 32768; vision = $true; supportsThink = $false; color = "#60a5fa"; description = "Excellent writing quality, summaries, and image understanding." },
                @{ id = "deepseek-r1:32b"; shortName = "DeepSeek R1 32B"; reason = "(Deep Math & Logic)"; sizeLabel = "~20 GB"; ctx = 16384; vision = $false; supportsThink = $true; color = "#a78bfa"; description = "Strong step-by-step chain-of-thought reasoning." },
                @{ id = "gpt-oss:20b"; shortName = "GPT-OSS 20B"; reason = "(Fast Agent & Chat)"; sizeLabel = "~13 GB"; ctx = 24576; vision = $false; supportsThink = $true; color = "#10b981"; description = "Fast, balanced open-weight assistant great for tool use." }
            )
        }
        "high" {
            return @(
                @{ id = "gpt-oss:20b"; shortName = "GPT-OSS 20B"; reason = "(General & Fast)"; sizeLabel = "~13 GB"; ctx = 24576; vision = $false; supportsThink = $true; color = "#10b981"; description = "Great everyday chat, tool calling, and high speed on 16 GB VRAM." },
                @{ id = "gemma3:12b"; shortName = "Gemma 3 12B"; reason = "(Writing & Vision)"; sizeLabel = "~8 GB"; ctx = 32768; vision = $true; supportsThink = $false; color = "#60a5fa"; description = "Sharp writing quality plus fast image understanding." },
                @{ id = "qwen3:14b"; shortName = "Qwen 3 14B"; reason = "(Reasoning & Code)"; sizeLabel = "~9 GB"; ctx = 24576; vision = $false; supportsThink = $true; color = "#22d3ee"; description = "Strong balance of logic, coding, and agent reliability." },
                @{ id = "qwen2.5-coder:14b"; shortName = "Qwen 2.5 Coder 14B"; reason = "(Dedicated Coding)"; sizeLabel = "~9 GB"; ctx = 24576; vision = $false; supportsThink = $false; color = "#f59e0b"; description = "Purpose-built for software engineering and debugging." }
            )
        }
        "mid" {
            return @(
                @{ id = "qwen3:8b"; shortName = "Qwen 3 8B"; reason = "(General & Reasoning)"; sizeLabel = "~5 GB"; ctx = 16384; vision = $false; supportsThink = $true; color = "#10b981"; description = "Best all-rounder for 8–12 GB GPUs with tool calling." },
                @{ id = "gemma3:4b"; shortName = "Gemma 3 4B"; reason = "(Fast & Vision)"; sizeLabel = "~3.3 GB"; ctx = 16384; vision = $true; supportsThink = $false; color = "#60a5fa"; description = "Snappy multimodal chat supporting images and documents." },
                @{ id = "qwen2.5-coder:7b"; shortName = "Qwen 2.5 Coder 7B"; reason = "(Coding)"; sizeLabel = "~4.7 GB"; ctx = 16384; vision = $false; supportsThink = $false; color = "#22d3ee"; description = "Focused coding assistant that fits comfortably in 8 GB VRAM." },
                @{ id = "deepseek-r1:8b"; shortName = "DeepSeek R1 8B"; reason = "(Step-by-Step Logic)"; sizeLabel = "~5.2 GB"; ctx = 12288; vision = $false; supportsThink = $true; color = "#a78bfa"; description = "Distilled reasoning model for math and problem solving." }
            )
        }
        "entry" {
            return @(
                @{ id = "qwen3:4b"; shortName = "Qwen 3 4B"; reason = "(Smart & Compact)"; sizeLabel = "~2.5 GB"; ctx = 8192; vision = $false; supportsThink = $true; color = "#10b981"; description = "Surprisingly capable assistant for laptops and 4–6 GB GPUs." },
                @{ id = "gemma3:4b"; shortName = "Gemma 3 4B"; reason = "(Vision & Chat)"; sizeLabel = "~3.3 GB"; ctx = 8192; vision = $true; supportsThink = $false; color = "#60a5fa"; description = "Handles both chat and image questions in a small footprint." },
                @{ id = "llama3.2:3b"; shortName = "Llama 3.2 3B"; reason = "(Very Fast)"; sizeLabel = "~2.0 GB"; ctx = 8192; vision = $false; supportsThink = $false; color = "#22d3ee"; description = "Responsive everyday assistant with low memory usage." },
                @{ id = "qwen2.5-coder:3b"; shortName = "Qwen 2.5 Coder 3B"; reason = "(Light Coding)"; sizeLabel = "~1.9 GB"; ctx = 8192; vision = $false; supportsThink = $false; color = "#f59e0b"; description = "Lightweight coding helper for quick scripts and snippets." }
            )
        }
        default {
            return @(
                @{ id = "qwen3:1.7b"; shortName = "Qwen 3 1.7B"; reason = "(Ultra-Light)"; sizeLabel = "~1.4 GB"; ctx = 4096; vision = $false; supportsThink = $true; color = "#10b981"; description = "Runs smoothly on CPU-only PCs and modest laptops." },
                @{ id = "llama3.2:1b"; shortName = "Llama 3.2 1B"; reason = "(Instant Chat)"; sizeLabel = "~1.3 GB"; ctx = 4096; vision = $false; supportsThink = $false; color = "#60a5fa"; description = "Tiny, fast general assistant for minimal RAM." },
                @{ id = "gemma3:1b"; shortName = "Gemma 3 1B"; reason = "(Compact)"; sizeLabel = "~0.8 GB"; ctx = 4096; vision = $false; supportsThink = $false; color = "#a78bfa"; description = "Minimal memory footprint for quick local answers." }
            )
        }
    }
}

function global:Get-SystemLocaleCode {
    try {
        $ui = [System.Globalization.CultureInfo]::CurrentUICulture.Name
        if ($ui -and $ui.Trim()) { return $ui.Trim() }
    } catch {}
    try {
        $winLoc = (Get-WinSystemLocale -ErrorAction SilentlyContinue).Name
        if ($winLoc -and $winLoc.Trim()) { return $winLoc.Trim() }
    } catch {}
    return "en-US"
}

function global:Get-SystemHardwareProfile {
    param($State)
    [System.Threading.Monitor]::Enter($State.SysLock)
    try {
        if ($State.SystemProfileCache) { return $State.SystemProfileCache.Clone() }

        $osName = "Windows"
        $ramGb = 8
        $cpuName = "CPU"
        $cpuCores = [Environment]::ProcessorCount
        $gpuName = ""
        $gpuVendor = "CPU"
        $vramMb = 0
        $isNvidia = $false
        $hasDedicatedGpu = $false

        try {
            $osInfo = Get-CimInstance Win32_OperatingSystem -ErrorAction SilentlyContinue
            if ($osInfo -and $osInfo.Caption) { $osName = ([string]$osInfo.Caption -replace '^Microsoft\s+', '').Trim() }
        } catch {}
        try {
            $csInfo = Get-CimInstance Win32_ComputerSystem -ErrorAction SilentlyContinue
            if ($csInfo -and $csInfo.TotalPhysicalMemory) {
                $ramGb = [int][Math]::Round(([double]$csInfo.TotalPhysicalMemory / 1GB), 0)
            }
        } catch {}
        try {
            $cpuInfo = Get-CimInstance Win32_Processor -ErrorAction SilentlyContinue | Select-Object -First 1
            if ($cpuInfo -and $cpuInfo.Name) { $cpuName = ([string]$cpuInfo.Name -replace '\s+', ' ').Trim() }
        } catch {}

        # 1. Preferred: nvidia-smi for exact NVIDIA GPU name & VRAM
        try {
            $smiExe = Get-Command nvidia-smi -ErrorAction SilentlyContinue
            if ($smiExe) {
                $smiName = & nvidia-smi --query-gpu=name,memory.total --format=csv,noheader,nounits 2>$null
                if ($smiName) {
                    $firstLine = ($smiName -split "`r?`n")[0]
                    $parts = $firstLine.Split(",") | ForEach-Object { $_.Trim() }
                    if ($parts.Length -ge 2) {
                        $inv = [System.Globalization.CultureInfo]::InvariantCulture
                        $ns = [System.Globalization.NumberStyles]::Any
                        $mVal = 0.0
                        if ([double]::TryParse($parts[1], $ns, $inv, [ref]$mVal) -and $mVal -gt 0) {
                            $gpuName = ($parts[0] -replace '^NVIDIA\s+GeForce\s+', '').Trim()
                            if (-not $gpuName) { $gpuName = $parts[0] }
                            $gpuVendor = "NVIDIA"
                            $vramMb = [int][Math]::Round($mVal, 0)
                            $isNvidia = $true
                            $hasDedicatedGpu = $true
                        }
                    }
                }
            }
        } catch {}

        # 2. Fallback: WMI + 64-bit registry VRAM lookup (handles AMD/Intel GPUs >4 GB cleanly)
        if (-not $gpuName) {
            try {
                $adapters = Get-CimInstance Win32_VideoController -ErrorAction SilentlyContinue |
                    Where-Object { $_.Name -and $_.Name -notmatch 'Microsoft Basic Display|Parsec|Virtual|Remote|Indirect|Meta Virtual' }
                $bestName = ""
                $bestBytes = [uint64]0
                foreach ($ad in $adapters) {
                    $b = [uint64]0
                    if ($null -ne $ad.AdapterRAM) {
                        try { $b = [Convert]::ToUInt64($ad.AdapterRAM) } catch {}
                    }
                    if ($b -gt $bestBytes -or -not $bestName) {
                        $bestName = [string]$ad.Name
                        $bestBytes = $b
                    }
                }
                # Check registry HardwareInformation.qwMemorySize for accurate >4 GB VRAM (supports QWORD, DWORD, REG_BINARY)
                try {
                    $regRoot = "HKLM:\SYSTEM\ControlSet001\Control\Class\{4d36e968-e325-11ce-bfc1-08002be10318}"
                    if (Test-Path $regRoot) {
                        Get-ChildItem $regRoot -ErrorAction SilentlyContinue | Where-Object { $_.PSChildName -match '^\d{4}$' } | ForEach-Object {
                            $props = Get-ItemProperty $_.PSPath -ErrorAction SilentlyContinue
                            $desc = [string]$props.DriverDesc
                            $qw = $props.'HardwareInformation.qwMemorySize'
                            $qwBytes = [uint64]0
                            if ($null -ne $qw) {
                                if ($qw -is [byte[]] -and $qw.Length -ge 8) {
                                    $qwBytes = [BitConverter]::ToUInt64($qw, 0)
                                } elseif ($qw -is [uint64] -or $qw -is [int64] -or $qw -is [uint32] -or $qw -is [int32]) {
                                    try { $qwBytes = [Convert]::ToUInt64($qw) } catch {}
                                }
                            }
                            if ($desc -and $desc -notmatch 'Basic Display|Virtual|Remote' -and $qwBytes -gt $bestBytes) {
                                $bestBytes = $qwBytes
                                $bestName = $desc
                            }
                        }
                    }
                } catch {}

                if ($bestName) {
                    $gpuName = ($bestName -replace '^AMD\s+Radeon\s+', 'Radeon ' -replace '^Intel\(R\)\s+', 'Intel ').Trim()
                    $vramMb = [int][Math]::Round(($bestBytes / 1MB), 0)
                    if ($bestName -match 'NVIDIA') { $gpuVendor = "NVIDIA"; $isNvidia = $true; $hasDedicatedGpu = ($vramMb -ge 2048) }
                    elseif ($bestName -match 'AMD|Radeon') { $gpuVendor = "AMD"; $hasDedicatedGpu = ($vramMb -ge 2048) }
                    elseif ($bestName -match 'Intel') { $gpuVendor = "Intel"; $hasDedicatedGpu = ($bestName -match 'Arc' -and $vramMb -ge 4096) }
                    else { $gpuVendor = "GPU"; $hasDedicatedGpu = ($vramMb -ge 2048) }
                }
            } catch {}
        }

        if (-not $gpuName) {
            $gpuName = "CPU Mode"
            $gpuVendor = "CPU"
            $vramMb = 0
            $hasDedicatedGpu = $false
        }

        $vramGb = [math]::Round(($vramMb / 1024.0), 0)
        $effectiveMemGb = if ($hasDedicatedGpu -and $vramGb -ge 2) { $vramGb } else { [math]::Floor($ramGb * 0.55) }

        $tier = if ($hasDedicatedGpu -and $vramMb -ge 22000) { "ultra" }
            elseif ($hasDedicatedGpu -and $vramMb -ge 13500) { "high" }
            elseif ($hasDedicatedGpu -and $vramMb -ge 7500) { "mid" }
            elseif (($hasDedicatedGpu -and $vramMb -ge 3500) -or $ramGb -ge 14) { "entry" }
            else { "minimal" }

        $tierLabel = switch ($tier) {
            "ultra"   { "Ultra (24 GB+)" }
            "high"    { "High (14–22 GB)" }
            "mid"     { "Mid-Range (8–12 GB)" }
            "entry"   { "Entry (4–7 GB / CPU)" }
            default   { "Compact (CPU / Low RAM)" }
        }

        $shortLabel = if ($hasDedicatedGpu -and $vramGb -gt 0) { "$gpuName · ${vramGb} GB" } else { "CPU · ${ramGb} GB RAM" }

        $sysLocale = Get-SystemLocaleCode
        $profile = @{
            os = $osName
            cpu = $cpuName
            cpuCores = $cpuCores
            ramGb = $ramGb
            gpuName = $gpuName
            gpuVendor = $gpuVendor
            vramTotalMb = $vramMb
            vramGb = [int]$vramGb
            isNvidia = $isNvidia
            hasDedicatedGpu = $hasDedicatedGpu
            tier = $tier
            tierLabel = $tierLabel
            effectiveMemGb = [int]$effectiveMemGb
            shortLabel = $shortLabel
            systemLocale = $sysLocale
            defaultCtx = switch ($tier) { "ultra" { 32768 } "high" { 24576 } "mid" { 12288 } "entry" { 8192 } default { 4096 } }
        }
        $State.SystemProfileCache = $profile
        return $profile.Clone()
    } finally {
        [System.Threading.Monitor]::Exit($State.SysLock)
    }
}

# ==============================================================================
# AGENT SYSTEM PROMPT & DYNAMIC ENVIRONMENT AWARENESS
# ==============================================================================
$global:StrictAgentPrompt = @"
ROLE: Autonomous Windows PC & Engineering Execution Agent.

CORE STANDARDS:
1. ZERO PLACEHOLDERS OR TOY STUBS:
   - Produce complete, working code, rich documents, and verified real outputs.
2. BUILD -> EXECUTE -> VERIFY:
   - Scripts (.ps1, .bat, .py, .js, HTML apps): write cleanly via write_file, then run via run_powershell to verify ExitCode=0. Fix any errors with patch_file and re-run.
   - Reports / PDFs: gather real data, craft styled HTML5 with <!-- NEXT_SECTION --> before </body></html>, expand incrementally with patch_file if long, and compile with export_pdf.
3. TOOL DISCIPLINE:
   - Call tools directly instead of describing what you would do.
   - Never fabricate file contents, command output, or URLs.
   - Never repeat an identical tool call with the same arguments.
   - For large apps, split into smaller files or patch incrementally instead of emitting huge single write_file payloads.
"@

$global:AgentToolsSchema = @(
    @{
        type = "function"
        function = @{
            name = "list_dir"
            description = "List files and subdirectories in a Windows folder with sizes and modified dates."
            parameters = @{
                type = "object"
                required = @("path")
                properties = @{
                    path = @{ type = "string"; description = "Directory path (e.g. C:\\Users\\You\\Desktop)" }
                    recursive = @{ type = "boolean"; description = "Optional recursive listing (max 150 items)" }
                    filter = @{ type = "string"; description = "Optional wildcard filter such as *.ps1 or *.pdf" }
                }
            }
        }
    },
    @{
        type = "function"
        function = @{
            name = "read_file"
            description = "Read a text/code/log file from disk, optionally specifying 1-based start_line and end_line."
            parameters = @{
                type = "object"
                required = @("path")
                properties = @{
                    path = @{ type = "string"; description = "Full Windows file path" }
                    start_line = @{ type = "integer"; description = "Optional 1-based start line" }
                    end_line = @{ type = "integer"; description = "Optional 1-based end line (0 for end of file)" }
                }
            }
        }
    },
    @{
        type = "function"
        function = @{
            name = "write_file"
            description = "Create or overwrite a UTF-8 file cleanly. Creates parent folders automatically."
            parameters = @{
                type = "object"
                required = @("path", "content")
                properties = @{
                    path = @{ type = "string"; description = "Full Windows file path" }
                    content = @{ type = "string"; description = "Complete UTF-8 content" }
                }
            }
        }
    },
    @{
        type = "function"
        function = @{
            name = "patch_file"
            description = "Replace an exact existing text block (target) inside a file with replacement text."
            parameters = @{
                type = "object"
                required = @("path", "target", "replacement")
                properties = @{
                    path = @{ type = "string"; description = "Full Windows file path" }
                    target = @{ type = "string"; description = "Exact text currently in the file" }
                    replacement = @{ type = "string"; description = "New replacement text" }
                }
            }
        }
    },
    @{
        type = "function"
        function = @{
            name = "append_to_file"
            description = "Append text/code chunks to the end of a file."
            parameters = @{
                type = "object"
                required = @("path", "content")
                properties = @{
                    path = @{ type = "string"; description = "Full Windows file path" }
                    content = @{ type = "string"; description = "Chunk to append" }
                }
            }
        }
    },
    @{
        type = "function"
        function = @{
            name = "run_powershell"
            description = "Execute a Windows PowerShell 5.1 command or script on the PC and return stdout, stderr, and exitCode."
            parameters = @{
                type = "object"
                required = @("command")
                properties = @{
                    command = @{ type = "string"; description = "Valid Windows PowerShell 5.1 command" }
                    timeout_sec = @{ type = "integer"; description = "Optional timeout in seconds (default 60, max 120)" }
                }
            }
        }
    },
    @{
        type = "function"
        function = @{
            name = "export_pdf"
            description = "Convert a styled HTML file into a PDF using headless Chromium (Edge/Chrome)."
            parameters = @{
                type = "object"
                required = @("html_path", "pdf_path")
                properties = @{
                    html_path = @{ type = "string"; description = "Source .html path" }
                    pdf_path = @{ type = "string"; description = "Destination .pdf path" }
                }
            }
        }
    },
    @{
        type = "function"
        function = @{
            name = "web_search"
            description = "Search the web in real time and return clean snippets and source URLs."
            parameters = @{
                type = "object"
                required = @("query")
                properties = @{
                    query = @{ type = "string"; description = "Focused search keywords" }
                }
            }
        }
    },
    @{
        type = "function"
        function = @{
            name = "fetch_webpage"
            description = "Download an http/https webpage and return up to 5000 chars of clean readable text."
            parameters = @{
                type = "object"
                required = @("url")
                properties = @{
                    url = @{ type = "string"; description = "Full http:// or https:// URL" }
                }
            }
        }
    },
    @{
        type = "function"
        function = @{
            name = "open_path"
            description = "Open a file, folder, or app visibly on the Windows PC."
            parameters = @{
                type = "object"
                required = @("path")
                properties = @{
                    path = @{ type = "string"; description = "Path to open" }
                }
            }
        }
    },
    @{
        type = "function"
        function = @{
            name = "screenshot"
            description = "Capture the primary Windows desktop screen (downscaled JPEG)."
            parameters = @{
                type = "object"
                properties = @{}
            }
        }
    }
)

function global:Get-DynamicAgentSystemPrompt {
    param($State, [string]$AgentMode = "confirm", [bool]$UseNativeTools = $true)
    $workDir = if ($State -and $State.RootDir) { $State.RootDir } else { [Environment]::GetFolderPath("Desktop") }
    $desktopDir = [Environment]::GetFolderPath("Desktop")
    $sys = Get-SystemHardwareProfile -State $State

    $installed = @("PowerShell 5.1")
    $missing = @()
    foreach ($tool in @(
        @{ Name = "Python"; Cmd = "python" },
        @{ Name = "Node.js"; Cmd = "node" },
        @{ Name = "Git"; Cmd = "git" },
        @{ Name = "winget"; Cmd = "winget" },
        @{ Name = "Ollama"; Cmd = "ollama" },
        @{ Name = "Tailscale"; Cmd = "tailscale" }
    )) {
        if (Get-Command $tool.Cmd -ErrorAction SilentlyContinue) { $installed += $tool.Name }
        else { $missing += $tool.Name }
    }
    $edgePath = @("${env:ProgramFiles(x86)}\Microsoft\Edge\Application\msedge.exe", "$env:ProgramFiles\Microsoft\Edge\Application\msedge.exe") | Where-Object { Test-Path $_ } | Select-Object -First 1
    if ($edgePath) { $installed += "Microsoft Edge Headless (export_pdf)" }

    $missingLine = if ($missing.Count -gt 0) { "`n- Not on PATH: $($missing -join ', ')" } else { "" }
    $EnvironmentContext = @"
ENVIRONMENT:
- OS: $($sys.os) (PowerShell 5.1 / .NET Framework 4.8)
- Hardware: $($sys.cpu) ($($sys.cpuCores) threads), $($sys.ramGb) GB RAM, $($sys.shortLabel)
- Desktop: $desktopDir
- Working Directory: $workDir
- Available Tools: $($installed -join ', ')$missingLine
"@

    $StateContext = if ($AgentMode -eq "turbo") {
        "EXECUTION MODE: TURBO AUTONOMOUS. Tools execute immediately without confirmation. Chain calls until built and verified."
    } else {
        "EXECUTION MODE: CONFIRMATION. Propose each tool call cleanly and wait for user approval."
    }

    $FormatNote = if (-not $UseNativeTools) {
        "`nFALLBACK FORMAT: Output ONLY <agent_tool>{`"action`": `"name`", ...}</agent_tool> with double-escaped \\\\ paths."
    } else { "" }

    return "$($global:StrictAgentPrompt)`n`n$EnvironmentContext`n`n$StateContext$FormatNote"
}

# ==============================================================================
# JSON PATH AUTO-ESCAPER
# ==============================================================================
function global:Repair-AgentJsonString {
    param([Parameter(Mandatory=$false)][string]$RawText = "")
    if ([string]::IsNullOrWhiteSpace($RawText)) { return "{}" }
    $clean = $RawText.Trim()
    if ($clean -match '<agent_tool>([\s\S]*?)</agent_tool>') { $clean = $Matches[1].Trim() }
    elseif ($clean -match '<agent_tool>([\s\S]*)$') { $clean = $Matches[1].Trim() }
    elseif ($clean -match '```(?:json)?\s*([\s\S]*?)```') { $clean = $Matches[1].Trim() }
    $firstBrace = $clean.IndexOf('{')
    $lastBrace  = $clean.LastIndexOf('}')
    if ($firstBrace -ge 0 -and $lastBrace -gt $firstBrace) {
        $clean = $clean.Substring($firstBrace, ($lastBrace - $firstBrace) + 1)
    }
    # Preserve valid JSON untouched so legitimate \n/\t sequences before letters are never corrupted
    try { [void](ConvertFrom-JsonLarge -JsonText $clean); return $clean } catch {}
    $jsonStringPattern = '"(?:\\.|[^"\\])*"'
    return [regex]::Replace($clean, $jsonStringPattern, {
        param($m)
        $inner = $m.Value.Substring(1, $m.Value.Length - 2)
        $inner = $inner -replace "`r`n", '\n' -replace "`n", '\n' -replace "`r", '\r' -replace "`t", '\t'
        $sentinel = [string][char]0xE000
        $inner = $inner.Replace('\\', $sentinel)
        $inner = [regex]::Replace($inner, '\\(?!(?:["/]|u[0-9a-fA-F]{4}|[bfnrt](?![A-Za-z0-9_.\-])))', '\\')
        $inner = $inner.Replace($sentinel, '\\')
        return '"' + $inner + '"'
    })
}

# ==============================================================================
# WEB SEARCH & WEBPAGE READER
# ==============================================================================
function global:Clean-WebText {
    param([string]$HtmlFragment)
    if ([string]::IsNullOrWhiteSpace($HtmlFragment)) { return "" }
    $txt = $HtmlFragment
    $txt = [regex]::Replace($txt, '(?is)<(script|style|noscript|svg|head|iframe)[^>]*>.*?</\1>', ' ')
    $txt = [regex]::Replace($txt, '(?is)<!--.*?-->', ' ')
    $txt = [regex]::Replace($txt, '<[^>]+>', ' ')
    $txt = [System.Net.WebUtility]::HtmlDecode($txt)
    $txt = [regex]::Replace($txt, '\{[^\}]*\}', ' ')
    $txt = [regex]::Replace($txt, '\s+', ' ').Trim()
    return $txt
}

function global:Invoke-LiveWebSearch {
    param([string]$Query)
    $results = @()
    if ([string]::IsNullOrWhiteSpace($Query)) {
        return @{ results = @(); contextText = ""; totalChars = 0 }
    }
    $encoded = [uri]::EscapeDataString($Query)
    $headers = @{
        "User-Agent" = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36"
        "Accept-Language" = "en-US,en;q=0.9"
    }

    try {
        $ddg = Invoke-WebRequest -Uri "https://html.duckduckgo.com/html/?q=$encoded" -Headers $headers -UseBasicParsing -TimeoutSec 8
        $ddgContent = [System.Text.Encoding]::UTF8.GetString($ddg.RawContentStream.ToArray())
        $ddgMatches = [regex]::Matches($ddgContent, '<a rel="nofollow" class="result__a" href="([^"]+)">([\s\S]*?)</a>[\s\S]*?<a class="result__snippet"[^>]*>([\s\S]*?)</a>')
        foreach ($m in ($ddgMatches | Select-Object -First 5)) {
            $rawHref = [System.Net.WebUtility]::HtmlDecode($m.Groups[1].Value)
            $realUrl = if ($rawHref -match 'uddg=([^&]+)') { [uri]::UnescapeDataString($Matches[1]) } else { $rawHref }
            if ($realUrl -notmatch '^https?://') { continue }
            $title = Clean-WebText $m.Groups[2].Value
            $snip  = Clean-WebText $m.Groups[3].Value
            if ($title -and $snip) {
                $results += @{ source = "Web"; title = $title; url = $realUrl; snippet = $snip; date = "" }
            }
        }
    } catch {}

    try {
        $rssResp = Invoke-WebRequest -Uri "https://news.google.com/rss/search?q=$encoded&hl=en-US&gl=US&ceid=US:en" -Headers $headers -UseBasicParsing -TimeoutSec 6
        $xmlStr = [System.Text.Encoding]::UTF8.GetString($rssResp.RawContentStream.ToArray())
        [xml]$xmlDoc = $xmlStr
        foreach ($item in ($xmlDoc.rss.channel.item | Select-Object -First 4)) {
            if ($item.title) {
                $linkUrl = [string]$item.link
                if ($linkUrl -notmatch '^https?://') { continue }
                $results += @{
                    source = "News"
                    title = Clean-WebText ([string]$item.title)
                    url = $linkUrl
                    snippet = Clean-WebText ([string]$item.description)
                    date = [string]$item.pubDate
                }
            }
        }
    } catch {}

    $sb = New-Object System.Text.StringBuilder
    $idx = 1
    foreach ($r in $results) {
        $dateTag = if ($r.date) { " ($($r.date))" } else { "" }
        $entry = "[$idx] $($r.title)$dateTag`nSummary: $($r.snippet)`nSource: $($r.url)`n`n"
        if (($sb.Length + $entry.Length) -gt 3000) {
            $remaining = 3000 - $sb.Length
            if ($remaining -gt 40) { [void]$sb.Append($entry.Substring(0, $remaining)) }
            break
        }
        [void]$sb.Append($entry)
        $idx++
    }
    $cleanContext = $sb.ToString().Trim()
    if ($cleanContext.Length -gt 3000) { $cleanContext = $cleanContext.Substring(0, 3000) }
    return @{ results = $results; contextText = $cleanContext; totalChars = $cleanContext.Length }
}

function global:Invoke-FetchWebpage {
    param([string]$Url)
    if ([string]::IsNullOrWhiteSpace($Url) -or ($Url -notmatch '^https?://')) {
        return @{ ok = $false; text = "Invalid URL: must start with http:// or https://" }
    }
    $headers = @{
        "User-Agent" = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36"
        "Accept-Language" = "en-US,en;q=0.9"
    }
    try {
        $resp = Invoke-WebRequest -Uri $Url -Headers $headers -UseBasicParsing -TimeoutSec 12
        $rawHtml = [System.Text.Encoding]::UTF8.GetString($resp.RawContentStream.ToArray())
        $clean = Clean-WebText $rawHtml
        if ($clean.Length -gt 5000) { $clean = $clean.Substring(0, 5000) + "`n...[Truncated at 5000 chars]..." }
        if ([string]::IsNullOrWhiteSpace($clean)) { return @{ ok = $false; text = "Page returned no readable text." } }
        return @{ ok = $true; text = $clean }
    } catch {
        return @{ ok = $false; text = "Failed to fetch URL: $($_.Exception.Message)" }
    }
}

# ==============================================================================
# CACHED THREAD-SAFE GPU, MODEL DISCOVERY & NETWORK TELEMETRY
# ==============================================================================
function global:Get-GpuTelemetry {
    param($State)
    $sys = Get-SystemHardwareProfile -State $State
    [System.Threading.Monitor]::Enter($State.GpuLock)
    try {
        $now = [DateTime]::UtcNow
        if ($State.GpuCache -and (($now - $State.LastGpuCheck).TotalMilliseconds -lt 1500)) {
            return $State.GpuCache.Clone()
        }
        $res = @{
            gpuName = $sys.gpuName
            gpuVendor = $sys.gpuVendor
            isNvidia = $sys.isNvidia
            hasDedicatedGpu = $sys.hasDedicatedGpu
            tier = $sys.tier
            shortLabel = $sys.shortLabel
            temp = $null
            powerDraw = $null
            powerLimit = $null
            memUsed = 0
            memTotal = [int]$sys.vramTotalMb
            gpuUtil = $null
            ramGb = [int]$sys.ramGb
            loadedModels = @()
        }

        if ($sys.isNvidia) {
            try {
                $smi = & nvidia-smi --query-gpu=temperature.gpu,power.draw,power.limit,memory.used,memory.total,utilization.gpu --format=csv,noheader,nounits 2>$null
                if ($smi) {
                    $line = ($smi -split "`r?`n")[0]
                    $parts = $line.Split(",") | ForEach-Object { $_.Trim() }
                    $inv = [System.Globalization.CultureInfo]::InvariantCulture
                    $ns = [System.Globalization.NumberStyles]::Any
                    $temp = 0.0; [void][double]::TryParse($parts[0], $ns, $inv, [ref]$temp)
                    $pDraw = 0.0; [void][double]::TryParse($parts[1], $ns, $inv, [ref]$pDraw)
                    $pLim = 0.0; [void][double]::TryParse($parts[2], $ns, $inv, [ref]$pLim)
                    $mUsed = 0.0; [void][double]::TryParse($parts[3], $ns, $inv, [ref]$mUsed)
                    $mTot = [double]$sys.vramTotalMb; [void][double]::TryParse($parts[4], $ns, $inv, [ref]$mTot)
                    $gUtil = 0.0; [void][double]::TryParse($parts[5], $ns, $inv, [ref]$gUtil)
                    $res.temp = [int][math]::Round($temp, 0)
                    $res.powerDraw = [int][math]::Round($pDraw, 0)
                    $res.powerLimit = [int][math]::Round($pLim, 0)
                    $res.memUsed = [int][math]::Round($mUsed, 0)
                    $res.memTotal = [int][math]::Round($mTot, 0)
                    $res.gpuUtil = [int][math]::Round($gUtil, 0)
                }
            } catch {}
        }

        $loadedModels = @()
        $ollamaOnline = $false
        $ollamaVramBytes = 0.0
        try {
            $psResp = Invoke-RestMethod -Uri "http://127.0.0.1:11434/api/ps" -Method GET -TimeoutSec 2
            $ollamaOnline = $true
            if ($psResp -and $psResp.models) {
                foreach ($m in $psResp.models) {
                    $sv = if ($m.size_vram) { [double]$m.size_vram } else { 0.0 }
                    $ollamaVramBytes += $sv
                    $loadedModels += @{
                        name = [string]$m.name
                        sizeGb = [math]::Round(($sv / 1GB), 1)
                        context = [int]$m.context_length
                    }
                }
            }
        } catch {}

        # Non-NVIDIA GPUs / CPU mode: report active model memory from Ollama /api/ps
        if (-not $sys.isNvidia) {
            $res.memUsed = [int][math]::Round(($ollamaVramBytes / 1MB), 0)
            if (-not $res.hasDedicatedGpu -or $res.memTotal -le 0) {
                $res.memTotal = [int]($sys.ramGb * 1024)
            }
        }

        $res.ollamaOnline = $ollamaOnline
        $res.loadedModels = @($loadedModels)
        $State.GpuCache = $res
        $State.LastGpuCheck = $now
        return $res.Clone()
    } finally {
        [System.Threading.Monitor]::Exit($State.GpuLock)
    }
}

function global:Get-ModelColorPalette {
    param([int]$Index)
    $colors = @("#10b981", "#60a5fa", "#22d3ee", "#a78bfa", "#f59e0b", "#f472b6", "#34d399")
    return $colors[$Index % $colors.Count]
}

function global:Format-ModelShortName {
    param([string]$ModelId)
    $clean = ($ModelId -replace ':latest$', '')
    $clean = $clean -replace ':', ' '
    $parts = $clean -split '[-_ ]+' | Where-Object { $_ }
    $out = foreach ($p in $parts) {
        if ($p -match '^(\d+\.?\d*)b$') { "$($Matches[1])B" }
        elseif ($p -ieq 'gpt') { "GPT" }
        elseif ($p -ieq 'oss') { "OSS" }
        elseif ($p -ieq 'r1') { "R1" }
        elseif ($p -ieq 'vl') { "VL" }
        elseif ($p -ieq 'sf') { "SF" }
        elseif ($p.Length -gt 1) { $p.Substring(0,1).ToUpper() + $p.Substring(1) }
        else { $p.ToUpper() }
    }
    return ($out -join ' ')
}

function global:Get-AvailableModels {
    param($State, [bool]$AllowUncensored = $true)
    $sys = Get-SystemHardwareProfile -State $State
    $recs = Get-RecommendedModelsForTier -Tier $sys.tier
    $recMap = @{}
    $orderIdx = 1
    foreach ($r in $recs) {
        $copy = $r.Clone()
        $copy.order = $orderIdx
        $recMap[[string]$r.id] = $copy
        $orderIdx++
    }

    $ollamaOnline = $false
    $models = New-Object System.Collections.ArrayList
    $idx = 0
    try {
        $tagsResp = Invoke-RestMethod -Uri "http://127.0.0.1:11434/api/tags" -Method GET -TimeoutSec 3
        $ollamaOnline = $true
        if ($tagsResp -and $tagsResp.models) {
            foreach ($tm in $tagsResp.models) {
                $id = [string]$tm.name
                if (-not $id) { continue }
                $isUnc = ($id -match 'uncensored|abliterated')
                if ((-not $AllowUncensored) -and $isUnc) { continue }
                $sizeGb = if ($tm.size) { [math]::Round(([double]$tm.size / 1GB), 1) } else { 0 }
                $lookupId = ($id -replace ':latest$', '')

                $matched = if ($recMap.ContainsKey($id)) { $recMap[$id] }
                           elseif ($recMap.ContainsKey($lookupId)) { $recMap[$lookupId] }
                           else { $null }

                if ($matched) {
                    $ctxVal = [int]$matched.ctx
                    [void]$models.Add(@{
                        id = $id
                        shortName = $matched.shortName
                        reason = $matched.reason
                        title = "$($matched.shortName) $($matched.reason)"
                        badge = $matched.shortName
                        meta = "$([int][Math]::Round($ctxVal / 1024))K"
                        color = $matched.color
                        ctx = $ctxVal
                        uncensored = $isUnc
                        vision = [bool]$matched.vision
                        supportsThink = [bool]$matched.supportsThink
                        sizeGb = $sizeGb
                        order = [int]$matched.order
                        recommended = $true
                    })
                } else {
                    $isVis = ($id -match 'vl|vision|gemma3:(4|12|27)b|gemma4|llava|minicpm-v|pixtral|qwen3\.5|moondream|llama4')
                    $supportsThink = ($id -match 'qwen3|deepseek-r1|gpt-oss|gemma4|think|qwq|magistral') -and ($id -notmatch 'qwen2\.5-coder|qwen25-coder|ministral')
                    $shortName = Format-ModelShortName -ModelId $id
                    $reason = if ($isUnc) { "(Uncensored)" }
                              elseif ($isVis) { "(Vision)" }
                              elseif ($id -match 'coder|code') { "(Coding)" }
                              elseif ($id -match 'r1|qwq|think') { "(Reasoning)" }
                              else { "(Local)" }
                    $ctxVal = [int]$sys.defaultCtx
                    $color = if ($isUnc) { "#ef4444" } else { Get-ModelColorPalette -Index $idx }
                    [void]$models.Add(@{
                        id = $id
                        shortName = $shortName
                        reason = $reason
                        title = "$shortName $reason"
                        badge = $shortName
                        meta = "$([int][Math]::Round($ctxVal / 1024))K"
                        color = $color
                        ctx = $ctxVal
                        uncensored = $isUnc
                        vision = $isVis
                        supportsThink = $supportsThink
                        sizeGb = $sizeGb
                        order = 50 + $idx
                        recommended = $false
                    })
                }
                $idx++
            }
        }
    } catch {
        $ollamaOnline = $false
    }
    $sorted = @($models.ToArray() | Sort-Object -Property @{Expression={[int]$_.order}}, @{Expression={[string]$_.shortName}})
    return @{ ollamaOnline = $ollamaOnline; models = $sorted }
}

function global:Invoke-PullOllamaModelStream {
    param($State, $ClientStream, [string]$ModelName)
    $header = "HTTP/1.1 200 OK`r`n" +
              "Content-Type: application/x-ndjson; charset=utf-8`r`n" +
              "Cache-Control: no-cache, no-store, must-revalidate`r`n" +
              "X-Content-Type-Options: nosniff`r`n" +
              "Connection: close`r`n`r`n"
    $hb = [System.Text.Encoding]::ASCII.GetBytes($header)
    $ClientStream.Write($hb, 0, $hb.Length)
    $ClientStream.Flush()

    $httpReq = $null
    $resp = $null
    $reader = $null
    $clientDisconnected = $false
    try {
        $payload = (@{ name = $ModelName; stream = $true } | ConvertTo-Json -Compress)
        $pb = [System.Text.Encoding]::UTF8.GetBytes($payload)
        $httpReq = [System.Net.HttpWebRequest]::Create("http://127.0.0.1:11434/api/pull")
        $httpReq.Method = "POST"
        $httpReq.ContentType = "application/json; charset=utf-8"
        $httpReq.Timeout = 1800000
        $httpReq.ReadWriteTimeout = 1800000
        $rs = $httpReq.GetRequestStream()
        $rs.Write($pb, 0, $pb.Length)
        $rs.Close()
        $resp = $httpReq.GetResponse()
        $reader = New-Object System.IO.StreamReader($resp.GetResponseStream(), [System.Text.Encoding]::UTF8)
        while (-not $reader.EndOfStream) {
            $ln = $reader.ReadLine()
            if ([string]::IsNullOrWhiteSpace($ln)) { continue }
            try {
                $ob = [System.Text.Encoding]::UTF8.GetBytes($ln + "`n")
                $ClientStream.Write($ob, 0, $ob.Length)
                $ClientStream.Flush()
            } catch {
                $clientDisconnected = $true
                break
            }
        }
    } catch {
        if (-not $clientDisconnected) {
            $ei = Get-WebExceptionDetails -Exception $_.Exception
            try {
                $ej = (@{ error = "Pull failed: $($ei.Message)"; done = $true } | ConvertTo-Json -Compress)
                $eb = [System.Text.Encoding]::UTF8.GetBytes($ej + "`n")
                $ClientStream.Write($eb, 0, $eb.Length)
                $ClientStream.Flush()
            } catch {}
        }
    } finally {
        if ($httpReq) { try { $httpReq.Abort() } catch {} }
        if ($reader) { try { $reader.Close() } catch {} }
        if ($resp) { try { $resp.Close() } catch {} }
    }
}

function global:Invoke-UnloadAllOllamaModels {
    param($State)
    $unloaded = @()
    try {
        $psResp = Invoke-RestMethod -Uri "http://127.0.0.1:11434/api/ps" -Method GET -TimeoutSec 3
        if ($psResp -and $psResp.models) {
            foreach ($m in $psResp.models) {
                $mName = [string]$m.name
                if (-not $mName) { continue }
                try {
                    $bodyJson = (@{ model = $mName; messages = @(); keep_alive = 0 } | ConvertTo-Json -Compress)
                    Invoke-RestMethod -Uri "http://127.0.0.1:11434/api/chat" -Method POST -Body ([System.Text.Encoding]::UTF8.GetBytes($bodyJson)) -ContentType "application/json; charset=utf-8" -TimeoutSec 5 | Out-Null
                    $unloaded += $mName
                } catch {}
            }
        }
    } catch {}
    [System.Threading.Monitor]::Enter($State.GpuLock)
    try {
        $State.GpuCache = $null
        $State.LastGpuCheck = [DateTime]::MinValue
    } finally {
        [System.Threading.Monitor]::Exit($State.GpuLock)
    }
    return @{ ok = $true; unloaded = @($unloaded) }
}

function global:Get-NetworkInfo {
    param($State)
    [System.Threading.Monitor]::Enter($State.NetLock)
    try {
        $now = [DateTime]::UtcNow
        if ($State.NetCache -and (($now - $State.LastNetCheck).TotalSeconds -lt 30)) {
            return $State.NetCache.Clone()
        }
        $tsIp = ""
        $lanIp = ""
        $tsDns = ""
        $tsInstalled = $false
        $tsExe = Find-TailscaleExePath
        if ($tsExe) {
            $tsInstalled = $true
            try {
                $tsJson = & $tsExe status --json 2>$null | ConvertFrom-Json
                if ($tsJson -and $tsJson.Self) {
                    if ($tsJson.Self.DNSName) { $tsDns = ([string]$tsJson.Self.DNSName).TrimEnd('.') }
                    if ($tsJson.TailscaleIPs -and $tsJson.TailscaleIPs.Count -gt 0) {
                        $v4 = $tsJson.TailscaleIPs | Where-Object { $_ -notmatch ':' } | Select-Object -First 1
                        if ($v4) { $tsIp = [string]$v4 }
                    }
                }
            } catch {}
        }
        try {
            $ips = Get-NetIPAddress -AddressFamily IPv4 -ErrorAction SilentlyContinue
            foreach ($ip in $ips) {
                if ((-not $tsIp) -and ($ip.InterfaceAlias -match "Tailscale" -or $ip.IPAddress -like "100.*")) {
                    $tsIp = [string]$ip.IPAddress
                } elseif ($ip.IPAddress -ne "127.0.0.1" -and $ip.IPAddress -notlike "169.254.*" -and $ip.InterfaceAlias -notmatch "Tailscale") {
                    if (-not $lanIp -or $ip.InterfaceAlias -match "Wi-Fi|Ethernet") {
                        $lanIp = [string]$ip.IPAddress
                    }
                }
            }
        } catch {}
        $State.NetCache = @{
            tailscaleInstalled = $tsInstalled
            tailscaleIp = $tsIp
            tailscaleDns = $tsDns
            lanIp = $lanIp
            hostname = $env:COMPUTERNAME.ToLowerInvariant()
            port = [int]$State.HttpPort
            httpsPort = [int]$State.HttpsPort
        }
        $State.LastNetCheck = $now
        return $State.NetCache.Clone()
    } finally {
        [System.Threading.Monitor]::Exit($State.NetLock)
    }
}

# ==============================================================================
# THREAD-SAFE CHATS STORAGE (FLAT ARRAYS, 64 MB CAP, CORRUPT BACKUP)
# ==============================================================================
function global:Read-ChatsArrayInternal {
    param($State)
    if (-not (Test-Path $State.ChatsFile)) { return @() }
    $raw = [System.IO.File]::ReadAllText($State.ChatsFile, [System.Text.Encoding]::UTF8)
    if ([string]::IsNullOrWhiteSpace($raw)) { return @() }
    try {
        $parsed = ConvertFrom-JsonLarge -JsonText $raw
        return @(Get-FlatChatsList -Node $parsed)
    } catch {
        try {
            $bakPath = "$($State.ChatsFile).corrupt.$((Get-Date).ToString('yyyyMMddHHmmss'))"
            Copy-Item -Path $State.ChatsFile -Destination $bakPath -Force -ErrorAction SilentlyContinue
            Write-AgentAuditLog -State $State -RemoteIp "local" -Action "CHATS_CORRUPT_BACKUP" -Target $bakPath -Ok $false
        } catch {}
        return @()
    }
}

function global:Get-AllChatsLocked {
    param($State)
    [System.Threading.Monitor]::Enter($State.ChatsLock)
    try {
        return @(Read-ChatsArrayInternal -State $State)
    } finally {
        [System.Threading.Monitor]::Exit($State.ChatsLock)
    }
}

function global:Write-ChatsFileAtomic {
    param($State, [array]$ChatsArray)
    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    $cleanList = New-Object System.Collections.ArrayList
    foreach ($c in @(Get-FlatChatsList -Node $ChatsArray)) { [void]$cleanList.Add($c) }
    $json = if ($cleanList.Count -eq 0) { "[]" } else { ConvertTo-JsonLarge -InputObject $cleanList.ToArray() }
    $tmp = "$($State.ChatsFile).tmp.$([System.Threading.Thread]::CurrentThread.ManagedThreadId)"
    [System.IO.File]::WriteAllText($tmp, $json, $utf8NoBom)
    Move-Item -Path $tmp -Destination $State.ChatsFile -Force
}

function global:Save-SingleChatLocked {
    param($State, $ChatObj)
    if (-not $ChatObj -or [string]::IsNullOrWhiteSpace([string]$ChatObj.id)) { return $false }
    [System.Threading.Monitor]::Enter($State.ChatsLock)
    try {
        $existing = @(Read-ChatsArrayInternal -State $State)
        $newList = New-Object System.Collections.ArrayList
        [void]$newList.Add($ChatObj)
        foreach ($c in $existing) {
            if ([string]$c.id -ne [string]$ChatObj.id) { [void]$newList.Add($c) }
        }
        Write-ChatsFileAtomic -State $State -ChatsArray $newList.ToArray()
        return $true
    } finally {
        [System.Threading.Monitor]::Exit($State.ChatsLock)
    }
}

function global:Remove-SingleChatLocked {
    param($State, [string]$ChatId)
    if ([string]::IsNullOrWhiteSpace($ChatId)) { return $false }
    [System.Threading.Monitor]::Enter($State.ChatsLock)
    try {
        $existing = @(Read-ChatsArrayInternal -State $State)
        $filtered = @($existing | Where-Object { [string]$_.id -ne $ChatId })
        Write-ChatsFileAtomic -State $State -ChatsArray $filtered
        return $true
    } finally {
        [System.Threading.Monitor]::Exit($State.ChatsLock)
    }
}

function global:Merge-BulkChatsLocked {
    param($State, [array]$IncomingChats)
    [System.Threading.Monitor]::Enter($State.ChatsLock)
    try {
        $existing = @(Read-ChatsArrayInternal -State $State)
        $byId = @{}
        foreach ($c in $existing) { if ($c.id) { $byId[[string]$c.id] = $c } }
        foreach ($inc in $IncomingChats) {
            if (-not $inc.id) { continue }
            $cid = [string]$inc.id
            if ($byId.ContainsKey($cid)) {
                $exTs = if ($null -ne $byId[$cid].updatedTs) { [double]$byId[$cid].updatedTs } else { 0 }
                $inTs = if ($null -ne $inc.updatedTs) { [double]$inc.updatedTs } else { 0 }
                if ($inTs -ge $exTs) { $byId[$cid] = $inc }
            } else {
                $byId[$cid] = $inc
            }
        }
        $merged = @($byId.Values | Sort-Object -Property @{Expression={ if ($null -ne $_.updatedTs) { [double]$_.updatedTs } else { 0 } }; Descending=$true})
        Write-ChatsFileAtomic -State $State -ChatsArray $merged
        return $true
    } finally {
        [System.Threading.Monitor]::Exit($State.ChatsLock)
    }
}

# ==============================================================================
# AGENT TOOL EXECUTOR (PowerShell, Files, PDF Export, Web Search, Screenshot)
# ==============================================================================
function global:Invoke-AgentTool {
    param($State, $Payload, [bool]$IsLocal, [string]$RemoteIp, [bool]$IsSessionAuthenticated = $false)
    $savedPin = Get-StudioPin -State $State
    if (-not ($IsLocal -or $IsSessionAuthenticated)) {
        $lockSecs = Test-RemoteLockout -State $State -RemoteIp $RemoteIp
        if ($lockSecs -gt 0) {
            return @{ ok = $false; authError = $true; lockedOutSeconds = $lockSecs; output = "Too many failed PIN attempts. Wait $lockSecs seconds." }
        }
        if ([string]$Payload.pin -ne $savedPin) {
            $cnt = Register-AuthAttempt -State $State -RemoteIp $RemoteIp -Success $false
            Write-AgentAuditLog -State $State -RemoteIp $RemoteIp -Action "AUTH_DENIED" -Target ([string]$Payload.action) -Ok $false
            return @{ ok = $false; authError = $true; output = "Invalid PIN ($cnt/5). Unlock the remote session first." }
        }
        [void](Register-AuthAttempt -State $State -RemoteIp $RemoteIp -Success $true)
    }

    $action = [string]$Payload.action
    $targetDesc = if ($Payload.command) { [string]$Payload.command } elseif ($Payload.path) { [string]$Payload.path } elseif ($Payload.query) { [string]$Payload.query } else { $action }
    try {
        if ($action -eq "run_powershell") {
            $cmd = [string]$Payload.command
            if ([string]::IsNullOrWhiteSpace($cmd)) { return @{ ok = $false; output = "Missing 'command' parameter." } }
            $timeoutSec = 60
            if ($null -ne $Payload.timeout_sec) {
                $tVal = [int]$Payload.timeout_sec
                if ($tVal -ge 5 -and $tVal -le 120) { $timeoutSec = $tVal }
            }
            $psi = New-Object System.Diagnostics.ProcessStartInfo
            $psi.FileName = "powershell.exe"
            $scriptBlock = "[Console]::OutputEncoding = [System.Text.Encoding]::UTF8; `$ProgressPreference = 'SilentlyContinue'; $cmd"
            $encodedCmd = [Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes($scriptBlock))
            $psi.Arguments = "-NoProfile -NonInteractive -ExecutionPolicy Bypass -EncodedCommand $encodedCmd"
            $psi.RedirectStandardOutput = $true
            $psi.RedirectStandardError = $true
            $psi.UseShellExecute = $false
            $psi.CreateNoWindow = $true
            $psi.StandardOutputEncoding = [System.Text.Encoding]::UTF8
            $psi.StandardErrorEncoding = [System.Text.Encoding]::UTF8
            $psi.WorkingDirectory = if ($State.RootDir -and (Test-Path $State.RootDir)) { $State.RootDir } else { [Environment]::GetFolderPath("Desktop") }

            $proc = [System.Diagnostics.Process]::Start($psi)
            $outTask = $proc.StandardOutput.ReadToEndAsync()
            $errTask = $proc.StandardError.ReadToEndAsync()

            if (-not $proc.WaitForExit($timeoutSec * 1000)) {
                try { $proc.Kill() } catch {}
                $partialOut = if ($outTask.IsCompleted) { $outTask.Result } else { "" }
                Write-AgentAuditLog -State $State -RemoteIp $RemoteIp -Action $action -Target $cmd -Ok $false
                return @{ ok = $false; exitCode = -1; output = ($partialOut + "`n[TIMEOUT after ${timeoutSec}s]").Trim() }
            }
            $combined = $outTask.Result
            $errStr = $errTask.Result
            if ($errStr -and ($errStr -notmatch "^#< CLIXML")) { $combined += "`n[STDERR]:`n" + $errStr }
            if ([string]::IsNullOrWhiteSpace($combined)) { $combined = "(Executed cleanly with no output. ExitCode: $($proc.ExitCode))" }
            if ($combined.Length -gt 7000) { $combined = $combined.Substring(0, 7000) + "`n...[Truncated at 7000 chars]..." }
            $ok = ($proc.ExitCode -eq 0)
            Write-AgentAuditLog -State $State -RemoteIp $RemoteIp -Action $action -Target $cmd -Ok $ok
            return @{ ok = $ok; exitCode = $proc.ExitCode; output = "EXITCODE=$($proc.ExitCode)`n$($combined.Trim())" }
        }
        elseif ($action -eq "list_dir") {
            $dir = if ([string]::IsNullOrWhiteSpace([string]$Payload.path)) { [Environment]::GetFolderPath("Desktop") } else { [string]$Payload.path }
            if (-not (Test-Path $dir)) { return @{ ok = $false; output = "Directory not found: $dir" } }
            $rec = [bool]$Payload.recursive
            $flt = if ($Payload.filter) { [string]$Payload.filter } else { "*" }
            $items = Get-ChildItem -Path $dir -Filter $flt -Recurse:$rec -ErrorAction SilentlyContinue | Select-Object -First 150
            $lines = @("Directory: $dir ($($items.Count) items shown)")
            foreach ($it in $items) {
                $kind = if ($it.PSIsContainer) { "[DIR] " } else { "[FILE]" }
                $sz = if ($it.PSIsContainer) { "" } else { " | $($it.Length) B" }
                $lines += "$kind $($it.FullName)$sz | $($it.LastWriteTime.ToString('yyyy-MM-dd HH:mm'))"
            }
            Write-AgentAuditLog -State $State -RemoteIp $RemoteIp -Action $action -Target $dir -Ok $true
            return @{ ok = $true; output = ($lines -join "`n") }
        }
        elseif ($action -eq "read_file") {
            $p = [string]$Payload.path
            if ([string]::IsNullOrWhiteSpace($p) -or -not (Test-Path $p)) {
                Write-AgentAuditLog -State $State -RemoteIp $RemoteIp -Action $action -Target $p -Ok $false
                return @{ ok = $false; output = "File not found: $p" }
            }
            $allLines = [System.IO.File]::ReadAllLines($p, [System.Text.Encoding]::UTF8)
            $totalLines = $allLines.Count
            $hasSlice = ($null -ne $Payload.start_line -or $null -ne $Payload.end_line)
            if ($totalLines -eq 0) {
                $content = "File: $p (empty file)"
            } elseif ($hasSlice) {
                $sLine = if ($null -ne $Payload.start_line -and [int]$Payload.start_line -gt 0) { [int]$Payload.start_line } else { 1 }
                if ($sLine -gt $totalLines) { return @{ ok = $true; output = "File $p has only $totalLines lines." } }
                $eLine = if ($null -ne $Payload.end_line -and [int]$Payload.end_line -gt 0) { [Math]::Min($totalLines, [int]$Payload.end_line) } else { $totalLines }
                if ($eLine -lt $sLine) { $eLine = $totalLines }
                $slice = for ($idx = $sLine - 1; $idx -le ($eLine - 1); $idx++) { "$($idx + 1): $($allLines[$idx])" }
                $content = "File: $p (Lines $sLine-$eLine of $totalLines)`n" + ($slice -join "`n")
            } else {
                $rawC = [System.IO.File]::ReadAllText($p, [System.Text.Encoding]::UTF8)
                $content = "File: $p ($totalLines lines, $($rawC.Length) chars)`n`n$rawC"
            }
            if ($content.Length -gt 8000) { $content = $content.Substring(0, 8000) + "`n...[Truncated at 8000 chars; use start_line/end_line]..." }
            Write-AgentAuditLog -State $State -RemoteIp $RemoteIp -Action $action -Target $p -Ok $true
            return @{ ok = $true; output = $content }
        }
        elseif ($action -eq "write_file") {
            $p = [string]$Payload.path
            if ([string]::IsNullOrWhiteSpace($p)) { return @{ ok = $false; output = "Missing 'path' parameter." } }
            $parent = Split-Path -Parent $p
            if ($parent -and -not (Test-Path $parent)) { New-Item -ItemType Directory -Force -Path $parent | Out-Null }
            [System.IO.File]::WriteAllText($p, [string]$Payload.content, (New-Object System.Text.UTF8Encoding($false)))
            $fi = Get-Item -Path $p
            Write-AgentAuditLog -State $State -RemoteIp $RemoteIp -Action $action -Target $p -Ok $true
            return @{ ok = $true; output = "Saved: $p ($($fi.Length) bytes)." }
        }
        elseif ($action -eq "patch_file") {
            $p = [string]$Payload.path
            $tgt = [string]$Payload.target
            if ([string]::IsNullOrWhiteSpace($p) -or -not (Test-Path $p)) { return @{ ok = $false; output = "File not found: $p" } }
            if ([string]::IsNullOrEmpty($tgt)) { return @{ ok = $false; output = "Missing 'target' parameter." } }
            $orig = [System.IO.File]::ReadAllText($p, [System.Text.Encoding]::UTF8)
            $firstIdx = $orig.IndexOf($tgt, [System.StringComparison]::Ordinal)
            if ($firstIdx -lt 0) {
                Write-AgentAuditLog -State $State -RemoteIp $RemoteIp -Action $action -Target "$p (NOT FOUND)" -Ok $false
                return @{ ok = $false; output = "Exact 'target' block not found in $p. Call read_file to verify." }
            }
            $extraMatches = 0
            $scanPos = $firstIdx + $tgt.Length
            while ($scanPos -lt $orig.Length) {
                $nextIdx = $orig.IndexOf($tgt, $scanPos, [System.StringComparison]::Ordinal)
                if ($nextIdx -lt 0) { break }
                $extraMatches++
                $scanPos = $nextIdx + $tgt.Length
            }
            $updated = $orig.Substring(0, $firstIdx) + [string]$Payload.replacement + $orig.Substring($firstIdx + $tgt.Length)
            [System.IO.File]::WriteAllText($p, $updated, (New-Object System.Text.UTF8Encoding($false)))
            $fi = Get-Item -Path $p
            Write-AgentAuditLog -State $State -RemoteIp $RemoteIp -Action $action -Target $p -Ok $true
            $note = if ($extraMatches -gt 0) { " ($extraMatches additional match(es) left untouched)" } else { "" }
            return @{ ok = $true; output = "Patched first match in $p ($($fi.Length) bytes)$note." }
        }
        elseif ($action -eq "append_to_file") {
            $p = [string]$Payload.path
            if ([string]::IsNullOrWhiteSpace($p)) { return @{ ok = $false; output = "Missing 'path' parameter." } }
            $parent = Split-Path -Parent $p
            if ($parent -and -not (Test-Path $parent)) { New-Item -ItemType Directory -Force -Path $parent | Out-Null }
            $c = [string]$Payload.content
            [System.IO.File]::AppendAllText($p, $c, (New-Object System.Text.UTF8Encoding($false)))
            $fi = Get-Item -Path $p
            Write-AgentAuditLog -State $State -RemoteIp $RemoteIp -Action $action -Target $p -Ok $true
            return @{ ok = $true; output = "Appended +$($c.Length) chars to $p (total $($fi.Length) bytes)." }
        }
        elseif ($action -eq "export_pdf") {
            $htmlP = [string]$Payload.html_path
            $pdfP = [string]$Payload.pdf_path
            if ([string]::IsNullOrWhiteSpace($htmlP) -or -not (Test-Path $htmlP)) { return @{ ok = $false; output = "Source HTML not found: $htmlP" } }
            if ([string]::IsNullOrWhiteSpace($pdfP)) { $pdfP = [System.IO.Path]::ChangeExtension($htmlP, ".pdf") }
            $pdfParent = Split-Path -Parent $pdfP
            if ($pdfParent -and -not (Test-Path $pdfParent)) { New-Item -ItemType Directory -Force -Path $pdfParent | Out-Null }
            $browserExe = @(
                "${env:ProgramFiles(x86)}\Microsoft\Edge\Application\msedge.exe",
                "$env:ProgramFiles\Microsoft\Edge\Application\msedge.exe",
                "$env:ProgramFiles\Google\Chrome\Application\chrome.exe",
                "${env:ProgramFiles(x86)}\Google\Chrome\Application\chrome.exe"
            ) | Where-Object { Test-Path $_ } | Select-Object -First 1
            if (-not $browserExe) { return @{ ok = $false; output = "Microsoft Edge or Google Chrome is required for PDF export." } }
            $fileUri = ([uri](Resolve-Path $htmlP).Path).AbsoluteUri
            $tmpProf = Join-Path $env:TEMP ("onyx_pdf_" + [guid]::NewGuid().ToString("N").Substring(0, 8))
            $timedOut = $false; $exitCode = -1
            try {
                $p = Start-Process -FilePath $browserExe -ArgumentList "--headless=new","--disable-gpu","--no-pdf-header-footer","--user-data-dir=`"$tmpProf`"","--print-to-pdf=`"$pdfP`"","`"$fileUri`"" -PassThru -WindowStyle Hidden
                if (-not $p.WaitForExit(45000)) { $timedOut = $true; try { $p.Kill() } catch {} } else { $exitCode = $p.ExitCode }
            } finally {
                if (Test-Path $tmpProf) { Remove-Item -Path $tmpProf -Recurse -Force -ErrorAction SilentlyContinue }
            }
            if ($timedOut) { return @{ ok = $false; output = "PDF export timed out after 45s." } }
            if ((Test-Path $pdfP) -and ((Get-Item $pdfP).Length -gt 0)) {
                $kb = [Math]::Round((Get-Item $pdfP).Length / 1024, 1)
                Write-AgentAuditLog -State $State -RemoteIp $RemoteIp -Action $action -Target "$pdfP ($kb KB)" -Ok $true
                return @{ ok = $true; output = "PDF exported: $pdfP ($kb KB)." }
            }
            return @{ ok = $false; output = "PDF export failed (ExitCode: $exitCode)." }
        }
        elseif ($action -eq "web_search") {
            $q = [string]$Payload.query
            if ([string]::IsNullOrWhiteSpace($q)) { return @{ ok = $false; output = "Missing 'query' parameter." } }
            $sd = Invoke-LiveWebSearch -Query $q
            $txt = if ($sd.contextText) { $sd.contextText } else { "(No results found for '$q')" }
            Write-AgentAuditLog -State $State -RemoteIp $RemoteIp -Action $action -Target $q -Ok $true
            return @{ ok = $true; output = "[WEB SEARCH ($($sd.results.Count) results)]:`n$txt" }
        }
        elseif ($action -eq "fetch_webpage") {
            $u = [string]$Payload.url
            $fw = Invoke-FetchWebpage -Url $u
            Write-AgentAuditLog -State $State -RemoteIp $RemoteIp -Action $action -Target $u -Ok $fw.ok
            return @{ ok = $fw.ok; output = $fw.text }
        }
        elseif ($action -eq "open_path") {
            $p = [string]$Payload.path
            if ([string]::IsNullOrWhiteSpace($p) -or -not (Test-Path $p)) { return @{ ok = $false; output = "Path not found: $p" } }
            Start-Process -FilePath $p
            Write-AgentAuditLog -State $State -RemoteIp $RemoteIp -Action $action -Target $p -Ok $true
            return @{ ok = $true; output = "Opened: $p" }
        }
        elseif ($action -eq "screenshot") {
            $bmpFull = $null; $gFull = $null
            try {
                $bounds = [System.Windows.Forms.Screen]::PrimaryScreen.Bounds
                $bmpFull = New-Object System.Drawing.Bitmap($bounds.Width, $bounds.Height)
                $gFull = [System.Drawing.Graphics]::FromImage($bmpFull)
                $gFull.CopyFromScreen($bounds.Location, [System.Drawing.Point]::Empty, $bounds.Size)
                $gFull.Dispose()
            } catch {
                if ($gFull) { try { $gFull.Dispose() } catch {} }
                if ($bmpFull) { try { $bmpFull.Dispose() } catch {} }
                Write-AgentAuditLog -State $State -RemoteIp $RemoteIp -Action $action -Target "Unavailable" -Ok $false
                return @{ ok = $false; output = "Screenshot unavailable (desktop may be locked or running headless)." }
            }
            $maxW = 1280
            $targetBmp = $bmpFull
            if ($bounds.Width -gt $maxW) {
                $newH = [int][Math]::Round(($bounds.Height * $maxW) / $bounds.Width)
                $scaledBmp = New-Object System.Drawing.Bitmap($maxW, $newH)
                $gScaled = [System.Drawing.Graphics]::FromImage($scaledBmp)
                $gScaled.InterpolationMode = [System.Drawing.Drawing2D.InterpolationMode]::HighQualityBicubic
                $gScaled.DrawImage($bmpFull, 0, 0, $maxW, $newH)
                $gScaled.Dispose()
                $bmpFull.Dispose()
                $targetBmp = $scaledBmp
            }
            $ms = New-Object System.IO.MemoryStream
            $jpegCodec = [System.Drawing.Imaging.ImageCodecInfo]::GetImageEncoders() | Where-Object { $_.MimeType -eq 'image/jpeg' } | Select-Object -First 1
            if ($jpegCodec) {
                $ep = New-Object System.Drawing.Imaging.EncoderParameters(1)
                $ep.Param[0] = New-Object System.Drawing.Imaging.EncoderParameter([System.Drawing.Imaging.Encoder]::Quality, 82L)
                $targetBmp.Save($ms, $jpegCodec, $ep)
                $ep.Dispose()
            } else {
                $targetBmp.Save($ms, [System.Drawing.Imaging.ImageFormat]::Jpeg)
            }
            $outW = $targetBmp.Width; $outH = $targetBmp.Height
            $targetBmp.Dispose()
            $b64 = [Convert]::ToBase64String($ms.ToArray())
            $ms.Dispose()
            Write-AgentAuditLog -State $State -RemoteIp $RemoteIp -Action $action -Target "$($outW)x$($outH)" -Ok $true
            return @{ ok = $true; output = "Screenshot captured (${outW}x${outH})."; imageBase64 = $b64 }
        }
        else {
            Write-AgentAuditLog -State $State -RemoteIp $RemoteIp -Action $action -Target $targetDesc -Ok $false
            return @{ ok = $false; output = "Unknown action: $action." }
        }
    } catch {
        Write-AgentAuditLog -State $State -RemoteIp $RemoteIp -Action $action -Target $targetDesc -Ok $false
        return @{ ok = $false; output = "Tool error ($action): $($_.Exception.Message)" }
    }
}

# ==============================================================================
# NDJSON STREAMING PROXY WITH DYNAMIC VISION ROUTING & LOOP BREAKER
# ==============================================================================
function global:Test-ThinkingRepetitionLoop {
    param([string]$ThinkText)
    if ([string]::IsNullOrWhiteSpace($ThinkText) -or $ThinkText.Length -lt 260) { return $false }
    $tail = if ($ThinkText.Length -gt 1200) { $ThinkText.Substring($ThinkText.Length - 1200) } else { $ThinkText }
    $lines = $tail -split "(?:\r?\n|[.;!?]+\s+)" | ForEach-Object { ($_ -replace '\s+', ' ').Trim().ToLowerInvariant() } | Where-Object { $_.Length -ge 28 }
    if ($lines.Count -lt 4) { return $false }
    $counts = @{}
    foreach ($l in $lines) {
        $k = if ($l.Length -gt 72) { $l.Substring(0, 72) } else { $l }
        if ($counts.ContainsKey($k)) { $counts[$k]++ } else { $counts[$k] = 1 }
        if ($counts[$k] -ge 3) { return $true }
    }
    return $false
}

function global:Invoke-OllamaChatStreamWithLoopBreaker {
    param(
        $State,
        $Client,
        $ClientStream,
        [string]$RequestBodyJson,
        [int]$MaxThinkTokens = 1200,
        [bool]$AllowAgent = $true,
        [bool]$AllowUncensored = $true
    )

    $header = "HTTP/1.1 200 OK`r`n" +
              "Content-Type: application/x-ndjson; charset=utf-8`r`n" +
              "Cache-Control: no-cache, no-store, must-revalidate`r`n" +
              "X-Content-Type-Options: nosniff`r`n" +
              "Connection: close`r`n`r`n"
    $hb = [System.Text.Encoding]::ASCII.GetBytes($header)
    $ClientStream.Write($hb, 0, $hb.Length)
    $ClientStream.Flush()

    $sys = Get-SystemHardwareProfile -State $State
    $reqObj = ConvertFrom-JsonLarge -JsonText $RequestBodyJson
    $isAgentActive = if ($AllowAgent) { [bool]$reqObj.agentEnabled } else { $false }
    $targetModel = [string]$reqObj.model

    if ((-not $AllowUncensored) -and ($targetModel -match 'uncensored|abliterated')) {
        $dj = (@{ error = "Guest mode: uncensored models are disabled by the administrator."; done = $true } | ConvertTo-Json -Compress)
        $db = [System.Text.Encoding]::UTF8.GetBytes($dj + "`n")
        $ClientStream.Write($db, 0, $db.Length); $ClientStream.Flush()
        return
    }

    # Dynamic vision auto-routing: if an image is attached and current model is text-only, route to an installed vision model
    $hasImages = $false
    foreach ($m in @($reqObj.messages)) {
        if ($m.images -and @($m.images).Count -gt 0) { $hasImages = $true; break }
    }
    if ($hasImages -and ($targetModel -notmatch 'vl|vision|gemma3:(4|12|27)b|gemma4|llava|minicpm-v|pixtral|qwen3\.5|moondream|llama4')) {
        $avail = Get-AvailableModels -State $State -AllowUncensored $AllowUncensored
        $visModel = $avail.models | Where-Object { $_.vision -eq $true } | Select-Object -First 1
        if ($visModel -and $visModel.id) { $targetModel = [string]$visModel.id }
    }
    Set-JsonProp -Obj $reqObj -Key "model" -Value $targetModel

    # Strip forged tool messages when caller lacks Agent permission
    if (-not $AllowAgent) {
        $cleanGuestMsgs = @()
        foreach ($m in @($reqObj.messages)) {
            if ($m.role -eq "tool") { continue }
            $item = @{ role = [string]$m.role; content = [string]$m.content }
            if ($m.images -and @($m.images).Count -gt 0) { $item.images = @($m.images) }
            $cleanGuestMsgs += $item
        }
        Set-JsonProp -Obj $reqObj -Key "messages" -Value $cleanGuestMsgs
    }

    $supportsThinking = ($targetModel -match 'qwen3|deepseek-r1|gpt-oss|gemma4|think|qwq|magistral') -and ($targetModel -notmatch 'qwen2\.5-coder|qwen25-coder|ministral')
    $isGptOss = ($targetModel -match 'gpt-oss')
    $modelCtxLimit = [int]$sys.defaultCtx

    $thinkModeStr = if ($reqObj.thinkMode) { ([string]$reqObj.thinkMode).ToLowerInvariant() }
        elseif ($null -ne $reqObj.thinkEnabled -and [bool]$reqObj.thinkEnabled) { "on" }
        else { "off" }
    $isThinkEnabled = if (-not $supportsThinking) { $false } elseif ($thinkModeStr -in @("on", "expanded", "deep")) { $true } else { $false }
    $effectiveMaxThink = if ($isAgentActive) { [Math]::Min([Math]::Max($MaxThinkTokens, 1400), 1600) }
        elseif ($thinkModeStr -in @("on", "expanded", "deep")) { 1800 }
        else { $MaxThinkTokens }

    foreach ($m in @($reqObj.messages)) {
        if ($m.role -eq "assistant" -and $m.content) {
            $cleaned = [regex]::Replace([string]$m.content, '(?is)<think>[\s\S]*?(?:</think>|$)', '')
            $cleaned = [regex]::Replace($cleaned, '(?im)\[(?:SYSTEM OVERRIDE|Repetitive reasoning interrupted)[^\]]*\]\s*', '')
            Set-JsonProp -Obj $m -Key "content" -Value $cleaned.Trim()
        }
    }

    if ($isAgentActive) {
        $modeStr = if ($reqObj.agentMode -eq "turbo") { "turbo" } else { "confirm" }
        $injectedPrompt = Get-DynamicAgentSystemPrompt -State $State -AgentMode $modeStr -UseNativeTools $true
        $hasSys = $false
        foreach ($m in @($reqObj.messages)) {
            if ($m.role -eq "system") {
                Set-JsonProp -Obj $m -Key "content" -Value (([string]$m.content + "`n`n" + $injectedPrompt).Trim())
                $hasSys = $true
                break
            }
        }
        if (-not $hasSys) {
            $newMsgs = @(@{ role = "system"; content = $injectedPrompt })
            foreach ($m in @($reqObj.messages)) { $newMsgs += $m }
            Set-JsonProp -Obj $reqObj -Key "messages" -Value $newMsgs
        }
    }

    function Start-UpstreamOllamaStream($BodyObj, [bool]$ThinkingActive = $false, [bool]$IncludeTools = $true) {
        $mName = [string]$BodyObj.model
        $mSupportsThink = ($mName -match 'qwen3|deepseek-r1|gpt-oss|gemma4|think|qwq|magistral') -and ($mName -notmatch 'qwen2\.5-coder|qwen25-coder|ministral')
        $mIsGptOss = ($mName -match 'gpt-oss')

        $promptChars = 0
        foreach ($pm in @($BodyObj.messages)) { $promptChars += ([string]$pm.content).Length }
        $schemaOverhead = if ($isAgentActive -and $IncludeTools) { 1500 } else { 350 }
        $estPromptTok = [int][math]::Ceiling($promptChars / 3.4) + $schemaOverhead
        $baseMaxPred = if ($modelCtxLimit -le 8192) { 2048 } elseif ($modelCtxLimit -le 12288) { 4096 } else { 6144 }
        $safeNumPredict = [Math]::Max(512, [Math]::Min($baseMaxPred, $modelCtxLimit - $estPromptTok - 256))

        $opts = @{ num_ctx = $modelCtxLimit; num_predict = $safeNumPredict }
        if ((-not $ThinkingActive) -and ($mName -match 'qwen3')) {
            $opts.temperature = 0.70; $opts.top_p = 0.80; $opts.top_k = 20; $opts.repeat_penalty = 1.0
        }
        if ($BodyObj.options -and $null -ne $BodyObj.options.temperature) { $opts.temperature = [double]$BodyObj.options.temperature }
        if ($BodyObj.options -and $null -ne $BodyObj.options.num_ctx) { $opts.num_ctx = [int]$BodyObj.options.num_ctx }

        $ollamaPayload = @{ model = [string]$BodyObj.model; messages = @($BodyObj.messages); options = $opts; stream = $true }
        if ($mSupportsThink) {
            $ollamaPayload.think = if ($mIsGptOss) { if ($ThinkingActive) { $true } else { "low" } } else { $ThinkingActive }
        }
        if ($isAgentActive -and $IncludeTools) { $ollamaPayload.tools = $global:AgentToolsSchema }

        $pb = [System.Text.Encoding]::UTF8.GetBytes(($ollamaPayload | ConvertTo-Json -Depth 16 -Compress))
        $httpReq = [System.Net.HttpWebRequest]::Create("http://127.0.0.1:11434/api/chat")
        $httpReq.Method = "POST"
        $httpReq.ContentType = "application/json; charset=utf-8"
        $httpReq.Timeout = 300000
        $httpReq.ReadWriteTimeout = 300000
        $rs = $httpReq.GetRequestStream(); $rs.Write($pb, 0, $pb.Length); $rs.Close()
        return @{ Request = $httpReq; Response = $httpReq.GetResponse() }
    }

    $thinkTokenCount = 0
    $accumulatedThink = New-Object System.Text.StringBuilder
    $inContentTagThink = $false
    $hasStartedRealContent = $false
    $loopBroken = $false
    $clientDisconnected = $false
    $upstream = $null; $reader = $null

    try {
        $upstream = Start-UpstreamOllamaStream -BodyObj $reqObj -ThinkingActive $isThinkEnabled
        $reader = New-Object System.IO.StreamReader($upstream.Response.GetResponseStream(), [System.Text.Encoding]::UTF8)
        while (-not $reader.EndOfStream) {
            $line = $reader.ReadLine()
            if ([string]::IsNullOrWhiteSpace($line)) { continue }
            $chunk = $null
            try { $chunk = $line | ConvertFrom-Json } catch {}
            if ($chunk -and $chunk.message) {
                $thinkDelta = [string]$chunk.message.thinking
                $contentDelta = [string]$chunk.message.content
                if ($thinkDelta) { $thinkTokenCount++; [void]$accumulatedThink.Append($thinkDelta) }
                if ($contentDelta -match '<think>') { $inContentTagThink = $true }
                if ($contentDelta -match '</think>') { $inContentTagThink = $false }
                if ($inContentTagThink) { $thinkTokenCount++; [void]$accumulatedThink.Append($contentDelta) }
                if ($chunk.message.tool_calls -and $chunk.message.tool_calls.Count -gt 0) { $hasStartedRealContent = $true }
                elseif ($contentDelta -and (-not $inContentTagThink) -and ($contentDelta -notmatch '^\s*</?think>\s*$')) { $hasStartedRealContent = $true }

                if ((-not $hasStartedRealContent) -and ($thinkDelta -or $inContentTagThink) -and ($thinkTokenCount -gt 0)) {
                    if (($thinkTokenCount -ge $effectiveMaxThink) -or ($accumulatedThink.Length -ge ($effectiveMaxThink * 4)) -or (($thinkTokenCount % 24 -eq 0) -and (Test-ThinkingRepetitionLoop -ThinkText $accumulatedThink.ToString()))) {
                        $loopBroken = $true; break
                    }
                }
            }
            try {
                $ob = [System.Text.Encoding]::UTF8.GetBytes($line + "`n")
                $ClientStream.Write($ob, 0, $ob.Length); $ClientStream.Flush()
            } catch {
                $clientDisconnected = $true; $loopBroken = $false; break
            }
        }
    } catch {
        $loopBroken = $false
        $errInfo = Get-WebExceptionDetails -Exception $_.Exception
        $errMsg = $errInfo.Message
        if ($isAgentActive -and ($errInfo.StatusCode -eq 500 -or $errMsg -match '500|parse|tool')) {
            $errMsg = "Ollama tool parser returned HTTP 500 (usually a single write_file call was too large). Try splitting into smaller files or switching models."
        }
        try {
            $ej = (@{ error = "Ollama error: $errMsg"; done = $true } | ConvertTo-Json -Compress)
            $eb = [System.Text.Encoding]::UTF8.GetBytes($ej + "`n")
            $ClientStream.Write($eb, 0, $eb.Length); $ClientStream.Flush()
        } catch { $clientDisconnected = $true }
    } finally {
        if ($upstream -and $upstream.Request) { try { $upstream.Request.Abort() } catch {} }
        if ($reader) { try { $reader.Close() } catch {} }
        if ($upstream -and $upstream.Response) { try { $upstream.Response.Close() } catch {} }
    }

    if ($loopBroken -and -not $clientDisconnected) {
        $noticeText = "`n`n[Repetitive reasoning interrupted. Switching to direct response...]`n"
        try {
            $ov = (@{ message = @{ role = "assistant"; thinking = $noticeText; content = "" }; done = $false } | ConvertTo-Json -Compress)
            $nb = [System.Text.Encoding]::UTF8.GetBytes($ov + "`n")
            $ClientStream.Write($nb, 0, $nb.Length); $ClientStream.Flush()
        } catch { return }
        Start-Sleep -Milliseconds 400
        $fallbackDone = $false
        for ($attempt = 1; $attempt -le 2 -and -not $fallbackDone; $attempt++) {
            $upstream2 = $null; $reader2 = $null
            try {
                $upstream2 = Start-UpstreamOllamaStream -BodyObj $reqObj -ThinkingActive $false -IncludeTools $isAgentActive
                $reader2 = New-Object System.IO.StreamReader($upstream2.Response.GetResponseStream(), [System.Text.Encoding]::UTF8)
                while (-not $reader2.EndOfStream) {
                    $ln2 = $reader2.ReadLine()
                    if ([string]::IsNullOrWhiteSpace($ln2)) { continue }
                    try {
                        $ob2 = [System.Text.Encoding]::UTF8.GetBytes($ln2 + "`n")
                        $ClientStream.Write($ob2, 0, $ob2.Length); $ClientStream.Flush()
                    } catch { $fallbackDone = $true; break }
                }
                $fallbackDone = $true
            } catch {
                $ei2 = Get-WebExceptionDetails -Exception $_.Exception
                if ($attempt -eq 1 -and $ei2.IsWebException -and ($ei2.StatusCode -in @(500, 503))) {
                    Start-Sleep -Milliseconds 900; continue
                }
                $errMsg2 = $ei2.Message
                if ($isAgentActive -and ($ei2.StatusCode -eq 500 -or $errMsg2 -match '500|parse|tool')) {
                    $errMsg2 = "Ollama tool parser returned HTTP 500 (usually a single write_file call was too large). Try splitting into smaller files or switching models."
                }
                try {
                    $ej2 = (@{ error = "Ollama error (fallback): $errMsg2"; done = $true } | ConvertTo-Json -Compress)
                    $eb2 = [System.Text.Encoding]::UTF8.GetBytes($ej2 + "`n")
                    $ClientStream.Write($eb2, 0, $eb2.Length); $ClientStream.Flush()
                } catch {}
                $fallbackDone = $true
            } finally {
                if ($upstream2 -and $upstream2.Request) { try { $upstream2.Request.Abort() } catch {} }
                if ($reader2) { try { $reader2.Close() } catch {} }
                if ($upstream2 -and $upstream2.Response) { try { $upstream2.Response.Close() } catch {} }
            }
        }
    }
}

# ==============================================================================
# HTTP RESPONSE & CLIENT REQUEST ROUTER
# ==============================================================================
function global:Send-HttpResponse {
    param(
        $Stream,
        [int]$StatusCode = 200,
        [string]$ContentType = "text/plain; charset=utf-8",
        [byte[]]$BodyBytes = @(),
        [string]$ExtraHeaders = "",
        [string]$CacheControl = "no-cache, no-store, must-revalidate"
    )
    $statusText = switch ($StatusCode) {
        200 { "OK" }
        204 { "No Content" }
        400 { "Bad Request" }
        401 { "Unauthorized" }
        403 { "Forbidden" }
        404 { "Not Found" }
        405 { "Method Not Allowed" }
        429 { "Too Many Requests" }
        503 { "Service Unavailable" }
        default { "Internal Server Error" }
    }
    $header = "HTTP/1.1 $StatusCode $statusText`r`n" +
              "Content-Type: $ContentType`r`n" +
              "Content-Length: $($BodyBytes.Length)`r`n" +
              "Cache-Control: $CacheControl`r`n" +
              "X-Content-Type-Options: nosniff`r`n" +
              "X-Frame-Options: SAMEORIGIN`r`n" +
              $ExtraHeaders +
              "Connection: close`r`n`r`n"
    $hb = [System.Text.Encoding]::ASCII.GetBytes($header)
    $Stream.Write($hb, 0, $hb.Length)
    if ($BodyBytes.Length -gt 0) { $Stream.Write($BodyBytes, 0, $BodyBytes.Length) }
    $Stream.Flush()
}

function global:Invoke-HandleClientConnection {
    param($State, $Client, [bool]$UseTls = $false)
    try {
        $Client.ReceiveTimeout = 5000
        $Client.SendTimeout = 300000
        $remoteIp = $Client.Client.RemoteEndPoint.Address.ToString()
        $socketIsLoopback = ($remoteIp -eq "127.0.0.1" -or $remoteIp -eq "::1" -or $remoteIp -eq "::ffff:127.0.0.1")
        $isLocal = $socketIsLoopback

        $rawStream = $Client.GetStream()
        $stream = $rawStream
        if ($UseTls -and $State.ServerCert) {
            $sslStream = New-Object System.Net.Security.SslStream($rawStream, $false)
            $sslStream.AuthenticateAsServer($State.ServerCert, $false, [System.Security.Authentication.SslProtocols]::Tls12, $false)
            $stream = $sslStream
        }

        $buffer = New-Object byte[] 65536
        $msHeader = New-Object System.IO.MemoryStream
        $headerEndIndex = -1
        while ($true) {
            $read = $stream.Read($buffer, 0, $buffer.Length)
            if ($read -le 0) { break }
            $msHeader.Write($buffer, 0, $read)
            $allBytes = $msHeader.ToArray()
            $checkLen = [Math]::Min($allBytes.Length, 32768)
            $strSoFar = [System.Text.Encoding]::ASCII.GetString($allBytes, 0, $checkLen)
            $idx = $strSoFar.IndexOf("`r`n`r`n")
            if ($idx -ge 0) { $headerEndIndex = $idx + 4; break }
            if ($allBytes.Length -gt 32768) { break }
        }
        if ($headerEndIndex -lt 0) { $msHeader.Dispose(); $Client.Close(); return }
        $Client.ReceiveTimeout = 300000

        $allBytes = $msHeader.ToArray()
        $msHeader.Dispose()
        $headerStr = [System.Text.Encoding]::ASCII.GetString($allBytes, 0, $headerEndIndex)
        $lines = $headerStr -split "`r`n"
        $reqLine = $lines[0] -split " "
        $method = $reqLine[0].ToUpper()
        $rawUrl = if ($reqLine.Length -ge 2) { $reqLine[1] } else { "/" }

        $contentLength = 0; $expectContinue = $false
        $reqHost = ""; $reqForwardedHost = ""; $reqForwardedProto = ""; $reqOrigin = ""
        $cookieHeader = ""; $pinHeader = ""; $cfIp = ""; $xffIp = ""
        $hasProxyForwardHeader = $false
        foreach ($l in $lines) {
            if ($l -match "(?i)^Content-Length:\s*(\d+)") { $contentLength = [int]$Matches[1] }
            elseif ($l -match "(?i)^Expect:\s*100-continue") { $expectContinue = $true }
            elseif ($l -match "(?i)^Host:\s*(.+)$") { $reqHost = $Matches[1].Trim() }
            elseif ($l -match "(?i)^X-Forwarded-Host:\s*(.+)$") { $reqForwardedHost = ($Matches[1] -split ",")[0].Trim(); $hasProxyForwardHeader = $true }
            elseif ($l -match "(?i)^X-Forwarded-Proto:\s*(.+)$") { $reqForwardedProto = ($Matches[1] -split ",")[0].Trim().ToLowerInvariant(); $hasProxyForwardHeader = $true }
            elseif ($l -match "(?i)^Origin:\s*(.+)$") { $reqOrigin = $Matches[1].Trim() }
            elseif ($l -match "(?i)^Cookie:\s*(.+)$") { $cookieHeader = $Matches[1].Trim() }
            elseif ($l -match "(?i)^X-Studio-Pin:\s*(.+)$") { $pinHeader = $Matches[1].Trim() }
            elseif ($l -match "(?i)^CF-Connecting-IP:\s*(.+)$") { $cfIp = $Matches[1].Trim(); $hasProxyForwardHeader = $true }
            elseif ($l -match "(?i)^X-Forwarded-For:\s*(.+)$") { $xffIp = ($Matches[1] -split ",")[0].Trim(); $hasProxyForwardHeader = $true }
            elseif ($l -match "(?i)^(Tailscale-User-Login|Forwarded|Via):\s*(.+)$") { $hasProxyForwardHeader = $true }
        }
        if ($hasProxyForwardHeader) { $isLocal = $false }
        $isHttpsOrigin = $UseTls -or ($socketIsLoopback -and $reqForwardedProto -eq "https")
        $rateLimitIp = if ($socketIsLoopback -and $cfIp) { $cfIp } elseif ($socketIsLoopback -and $xffIp) { $xffIp } else { $remoteIp }

        if ($expectContinue) {
            $cont = [System.Text.Encoding]::ASCII.GetBytes("HTTP/1.1 100 Continue`r`n`r`n")
            $stream.Write($cont, 0, $cont.Length); $stream.Flush()
        }
        if ($contentLength -lt 0 -or $contentLength -gt 52428800) {
            Send-HttpResponse -Stream $stream -StatusCode 400 -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes("Payload too large"))
            $Client.Close(); return
        }

        $bodyBytesReceived = $allBytes.Length - $headerEndIndex
        $msBody = New-Object System.IO.MemoryStream
        if ($bodyBytesReceived -gt 0) { $msBody.Write($allBytes, $headerEndIndex, $bodyBytesReceived) }
        while ($msBody.Length -lt $contentLength) {
            $read = $stream.Read($buffer, 0, $buffer.Length)
            if ($read -le 0) { break }
            $msBody.Write($buffer, 0, $read)
        }
        $bodyStr = [System.Text.Encoding]::UTF8.GetString($msBody.ToArray())
        $msBody.Dispose()

        $path = ($rawUrl -split "\?")[0]
        $queryStr = if ($rawUrl.Contains("?")) { ($rawUrl -split "\?", 2)[1] } else { "" }

        # Fail-closed CSRF Origin check on state-changing methods
        if ($reqOrigin -and $method -in @("POST", "PUT", "DELETE")) {
            try {
                $origUri = [uri]$reqOrigin
                $origAuthority = $origUri.Authority.ToLowerInvariant()
                $hostOk = ($reqHost -and ($origAuthority -eq $reqHost.ToLowerInvariant()))
                $fwdHostOk = ($socketIsLoopback -and $reqForwardedHost -and ($origAuthority -eq $reqForwardedHost.ToLowerInvariant()))
                if (-not ($origAuthority -and ($hostOk -or $fwdHostOk))) {
                    Send-HttpResponse -Stream $stream -StatusCode 403 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Cross-Origin request blocked."}'))
                    $Client.Close(); return
                }
            } catch {
                Send-HttpResponse -Stream $stream -StatusCode 403 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Malformed Cross-Origin request blocked."}'))
                $Client.Close(); return
            }
        }

        if ($method -eq "OPTIONS") { Send-HttpResponse -Stream $stream -StatusCode 204; $Client.Close(); return }

        # Resolve session cookie & RBAC role
        $sessionToken = ""
        if ($cookieHeader -match 'onyx_session=([a-f0-9]+)') { $sessionToken = $Matches[1] }
        $sessionInfo = Get-StudioSession -State $State -Token $sessionToken
        $isAuthorized = $false; $sessionRole = ""
        if ($isLocal) { $isAuthorized = $true; $sessionRole = "admin" }
        elseif ($sessionInfo.Valid) { $isAuthorized = $true; $sessionRole = $sessionInfo.Role }

        $guestCfg = Get-GuestConfig -State $State
        if (-not $isAuthorized -and $pinHeader) {
            if ((Test-RemoteLockout -State $State -RemoteIp $rateLimitIp) -eq 0) {
                $savedPin = Get-StudioPin -State $State
                if ($pinHeader -eq $savedPin) {
                    [void](Register-AuthAttempt -State $State -RemoteIp $rateLimitIp -Success $true)
                    $isAuthorized = $true; $sessionRole = "admin"
                } elseif ($guestCfg.enabled -and $guestCfg.pin -and ($pinHeader -eq $guestCfg.pin) -and ($guestCfg.pin -ne $savedPin)) {
                    [void](Register-AuthAttempt -State $State -RemoteIp $rateLimitIp -Success $true)
                    $isAuthorized = $true; $sessionRole = "guest"
                } else {
                    [void](Register-AuthAttempt -State $State -RemoteIp $rateLimitIp -Success $false)
                }
            }
        }
        $isAdmin = ($isAuthorized -and $sessionRole -eq "admin")

        # Public PWA & static assets (fetched without cookies by iOS Safari / browsers)
        $iconsDir = $State.IconsDir
        if ($path -eq "/favicon.ico" -or $path -eq "/icon-32.png") {
            $iconPath = Join-Path $iconsDir "icon-32.png"
            if (Test-Path $iconPath) {
                Send-HttpResponse -Stream $stream -ContentType "image/png" -BodyBytes ([System.IO.File]::ReadAllBytes($iconPath)) -CacheControl "public, max-age=86400"
            } else { Send-HttpResponse -Stream $stream -StatusCode 204 }
        }
        elseif ($path -in @("/apple-touch-icon.png", "/apple-touch-icon-precomposed.png", "/icon-192.png", "/icon-512.png")) {
            $iconFile = switch ($path) { "/icon-192.png" { "icon-192.png" } "/icon-512.png" { "icon-512.png" } default { "apple-touch-icon.png" } }
            $iconPath = Join-Path $iconsDir $iconFile
            if (Test-Path $iconPath) {
                Send-HttpResponse -Stream $stream -ContentType "image/png" -BodyBytes ([System.IO.File]::ReadAllBytes($iconPath)) -CacheControl "public, max-age=86400"
            } else { Send-HttpResponse -Stream $stream -StatusCode 404 -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes("Icon not found")) }
        }
        elseif ($path -eq "/onyx-mark.svg") {
            $svgPath = Join-Path $iconsDir "onyx-mark.svg"
            if (Test-Path $svgPath) {
                Send-HttpResponse -Stream $stream -ContentType "image/svg+xml; charset=utf-8" -BodyBytes ([System.IO.File]::ReadAllBytes($svgPath)) -CacheControl "public, max-age=86400"
            } else { Send-HttpResponse -Stream $stream -StatusCode 404 -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes("SVG not found")) }
        }
        elseif ($path -eq "/manifest.webmanifest") {
            $manifestPath = Join-Path $State.BaseDir "manifest.webmanifest"
            if (Test-Path $manifestPath) {
                Send-HttpResponse -Stream $stream -ContentType "application/manifest+json; charset=utf-8" -BodyBytes ([System.IO.File]::ReadAllBytes($manifestPath)) -CacheControl "public, max-age=86400"
            } else { Send-HttpResponse -Stream $stream -StatusCode 404 -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes("Manifest not found")) }
        }
        elseif ($path -eq "/i18n.js") {
            $i18nPath = Join-Path $State.BaseDir "i18n.js"
            if (Test-Path $i18nPath) {
                Send-HttpResponse -Stream $stream -ContentType "application/javascript; charset=utf-8" -BodyBytes ([System.IO.File]::ReadAllBytes($i18nPath)) -CacheControl "public, max-age=3600"
            } else { Send-HttpResponse -Stream $stream -StatusCode 404 -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes("i18n.js not found")) }
        }
        elseif ($path -match '^/vendor/([a-zA-Z0-9._-]+)$') {
            $fileName = $Matches[1]
            $allowed = @{
                "marked.min.js" = "application/javascript; charset=utf-8"
                "purify.min.js" = "application/javascript; charset=utf-8"
                "highlight.min.js" = "application/javascript; charset=utf-8"
                "github-dark.min.css" = "text/css; charset=utf-8"
            }
            if ($allowed.ContainsKey($fileName)) {
                $assetPath = Join-Path $State.VendorDir $fileName
                if (Test-Path $assetPath) {
                    Send-HttpResponse -Stream $stream -ContentType $allowed[$fileName] -BodyBytes ([System.IO.File]::ReadAllBytes($assetPath)) -CacheControl "public, max-age=86400"
                } else { Send-HttpResponse -Stream $stream -StatusCode 404 -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes("Asset not found")) }
            } else { Send-HttpResponse -Stream $stream -StatusCode 404 -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes("Forbidden asset")) }
        }
        elseif ($path -eq "/api/auth/status") {
            $lockSecs = if (-not $isLocal) { Test-RemoteLockout -State $State -RemoteIp $rateLimitIp } else { 0 }
            $respObj = @{ isLocal = $isLocal; authenticated = $isAuthorized; role = $sessionRole; lockedOutSeconds = $lockSecs; systemLocale = (Get-SystemLocaleCode) }
            if ($isAdmin) {
                $respObj.isLocalPinRevealable = $isLocal
                if ($isLocal) { $respObj.adminPin = Get-StudioPin -State $State }
            } elseif ($isAuthorized -and $sessionRole -eq "guest") {
                $respObj.guestPermissions = @{ allowUncensored = [bool]$guestCfg.allowUncensored; allowWebSearch = [bool]$guestCfg.allowWebSearch }
            }
            Send-HttpResponse -Stream $stream -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes(($respObj | ConvertTo-Json -Depth 4 -Compress)))
        }
        elseif ($path -eq "/api/auth/login") {
            if ($method -ne "POST") {
                Send-HttpResponse -Stream $stream -StatusCode 405 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Method not allowed."}'))
                $Client.Close(); return
            }
            $lockSecs = Test-RemoteLockout -State $State -RemoteIp $rateLimitIp
            if ($lockSecs -gt 0) {
                $ej = (@{ ok = $false; lockedOutSeconds = $lockSecs; error = "Too many failed attempts. Wait $lockSecs seconds." } | ConvertTo-Json -Compress)
                Send-HttpResponse -Stream $stream -StatusCode 429 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes($ej))
                $Client.Close(); return
            }
            $loginPayload = $null
            try { $loginPayload = $bodyStr | ConvertFrom-Json } catch {}
            $attemptPin = if ($loginPayload) { ([string]$loginPayload.pin).Trim() } else { "" }
            $savedPin = Get-StudioPin -State $State
            $loginRole = ""
            if ($attemptPin -and ($attemptPin -eq $savedPin)) { $loginRole = "admin" }
            elseif ($guestCfg.enabled -and $guestCfg.pin -and ($attemptPin -eq $guestCfg.pin) -and ($guestCfg.pin -ne $savedPin)) { $loginRole = "guest" }

            if ($loginRole) {
                [void](Register-AuthAttempt -State $State -RemoteIp $rateLimitIp -Success $true)
                $tok = New-StudioSessionToken -State $State -RemoteIp $rateLimitIp -Role $loginRole
                $maxAge = if ($loginRole -eq "guest") { 86400 } else { 604800 }
                $secAttr = if ($isHttpsOrigin) { "; Secure" } else { "" }
                $cookieHdr = "Set-Cookie: onyx_session=$tok; Path=/; HttpOnly; SameSite=Lax; Max-Age=$maxAge$secAttr`r`n"
                Write-AgentAuditLog -State $State -RemoteIp $rateLimitIp -Action "LOGIN_$($loginRole.ToUpperInvariant())" -Target "Session issued" -Ok $true
                $okObj = @{ ok = $true; role = $loginRole }
                if ($loginRole -eq "guest") {
                    $okObj.guestPermissions = @{ allowUncensored = [bool]$guestCfg.allowUncensored; allowWebSearch = [bool]$guestCfg.allowWebSearch }
                }
                Send-HttpResponse -Stream $stream -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes(($okObj | ConvertTo-Json -Depth 4 -Compress))) -ExtraHeaders $cookieHdr
            } else {
                $failCount = Register-AuthAttempt -State $State -RemoteIp $rateLimitIp -Success $false
                Write-AgentAuditLog -State $State -RemoteIp $rateLimitIp -Action "LOGIN_FAILED" -Target "Attempt $failCount/5" -Ok $false
                $rem = [Math]::Max(0, 5 - $failCount)
                $failMsg = if ($rem -eq 0) { "Incorrect PIN. Locked for 60 seconds." } else { "Incorrect PIN ($failCount/5 attempts)." }
                $ej = (@{ ok = $false; attemptsUsed = $failCount; remainingAttempts = $rem; error = $failMsg } | ConvertTo-Json -Compress)
                Send-HttpResponse -Stream $stream -StatusCode 401 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes($ej))
            }
        }
        elseif ($path -eq "/api/auth/logout") {
            if ($method -ne "POST") {
                Send-HttpResponse -Stream $stream -StatusCode 405 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Method not allowed."}'))
                $Client.Close(); return
            }
            Remove-StudioSession -State $State -Token $sessionToken
            $secAttr = if ($isHttpsOrigin) { "; Secure" } else { "" }
            $cookieHdr = "Set-Cookie: onyx_session=; Path=/; HttpOnly; SameSite=Lax; Max-Age=0$secAttr`r`n"
            Send-HttpResponse -Stream $stream -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":true}')) -ExtraHeaders $cookieHdr
        }
        elseif ($path.StartsWith("/api/") -and -not $isAuthorized) {
            Send-HttpResponse -Stream $stream -StatusCode 401 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"authError":true,"error":"Remote authentication required. Enter your PIN."}'))
        }
        elseif ($path -eq "/api/auth/guest-config") {
            if (-not $isAdmin) {
                Send-HttpResponse -Stream $stream -StatusCode 403 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Admin access required."}'))
            } elseif ($method -eq "GET") {
                $cfgJson = (@{ ok = $true; enabled = [bool]$guestCfg.enabled; hasPin = (-not [string]::IsNullOrWhiteSpace($guestCfg.pin)); pin = [string]$guestCfg.pin; allowUncensored = [bool]$guestCfg.allowUncensored; allowWebSearch = [bool]$guestCfg.allowWebSearch } | ConvertTo-Json -Compress)
                Send-HttpResponse -Stream $stream -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes($cfgJson))
            } elseif ($method -eq "POST") {
                $gp = $null
                try { $gp = $bodyStr | ConvertFrom-Json } catch {}
                $en = if ($gp) { [bool]$gp.enabled } else { $false }
                $gPin = if ($gp -and $gp.pin) { ([string]$gp.pin).Trim() } else { "" }
                $allowUnc = if ($gp) { [bool]$gp.allowUncensored } else { $false }
                $allowWeb = if ($gp) { [bool]$gp.allowWebSearch } else { $false }
                $adminPin = Get-StudioPin -State $State
                if ($en -and ($gPin.Length -lt 4 -or $gPin.Length -gt 32)) {
                    Send-HttpResponse -Stream $stream -StatusCode 400 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Guest PIN must be 4–32 characters."}'))
                } elseif ($gPin -and ($gPin -eq $adminPin)) {
                    Send-HttpResponse -Stream $stream -StatusCode 400 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Guest PIN must differ from the Admin PIN."}'))
                } else {
                    $savedG = Set-GuestConfig -State $State -Enabled $en -Pin $gPin -AllowUncensored $allowUnc -AllowWebSearch $allowWeb
                    Revoke-GuestSessions -State $State
                    Write-AgentAuditLog -State $State -RemoteIp $rateLimitIp -Action "GUEST_CONFIG" -Target "enabled=$($savedG.enabled) unc=$allowUnc web=$allowWeb" -Ok $true
                    $respG = (@{ ok = $true; enabled = $savedG.enabled; allowUncensored = $savedG.allowUncensored; allowWebSearch = $savedG.allowWebSearch } | ConvertTo-Json -Compress)
                    Send-HttpResponse -Stream $stream -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes($respG))
                }
            } else {
                Send-HttpResponse -Stream $stream -StatusCode 405 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Method not allowed."}'))
            }
        }
        elseif ($path -eq "/api/auth/change-pin") {
            if ($method -ne "POST") {
                Send-HttpResponse -Stream $stream -StatusCode 405 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Method not allowed."}'))
            } elseif (-not $isAdmin) {
                Send-HttpResponse -Stream $stream -StatusCode 403 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Guests cannot change the Admin PIN."}'))
            } else {
                $pp = $null
                try { $pp = $bodyStr | ConvertFrom-Json } catch {}
                $curPin = if ($pp) { ([string]$pp.currentPin).Trim() } else { "" }
                $newPin = if ($pp) { ([string]$pp.newPin).Trim() } else { "" }
                $savedPin = Get-StudioPin -State $State
                if (-not $isLocal -and $curPin -ne $savedPin) {
                    Send-HttpResponse -Stream $stream -StatusCode 403 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Current Admin PIN is incorrect."}'))
                } elseif ($newPin.Length -lt 4 -or $newPin.Length -gt 32) {
                    Send-HttpResponse -Stream $stream -StatusCode 400 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"New PIN must be 4–32 characters."}'))
                } elseif ($guestCfg.pin -and ($newPin -eq $guestCfg.pin)) {
                    Send-HttpResponse -Stream $stream -StatusCode 400 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Admin PIN cannot match Guest PIN."}'))
                } else {
                    Set-StudioPin -State $State -NewPin $newPin
                    Revoke-AdminSessions -State $State -ExceptToken $sessionToken
                    Write-AgentAuditLog -State $State -RemoteIp $rateLimitIp -Action "CHANGE_PIN" -Target "Admin PIN updated" -Ok $true
                    $okObj = @{ ok = $true }
                    if ($isLocal) { $okObj.adminPin = $newPin }
                    Send-HttpResponse -Stream $stream -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes(($okObj | ConvertTo-Json -Compress)))
                }
            }
        }
        elseif ($path -eq "/api/health") {
            $gpuSnap = Get-GpuTelemetry -State $State
            $uptimeSec = [int][Math]::Max(0, [Math]::Floor(([DateTime]::UtcNow - $State.StartedAt).TotalSeconds))
            $hj = (@{ ok = $true; ollamaOnline = [bool]$gpuSnap.ollamaOnline; uptimeSec = $uptimeSec; version = [string]$State.AppVersion } | ConvertTo-Json -Compress)
            Send-HttpResponse -Stream $stream -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes($hj))
        }
        elseif ($path -eq "/api/system") {
            $sys = Get-SystemHardwareProfile -State $State
            if (-not $isAdmin) {
                $safeSys = (@{
                    ok = $true
                    gpuName = $sys.gpuName
                    vramGb = $sys.vramGb
                    hasDedicatedGpu = $sys.hasDedicatedGpu
                    tier = $sys.tier
                    tierLabel = $sys.tierLabel
                    shortLabel = $sys.shortLabel
                    systemLocale = $sys.systemLocale
                } | ConvertTo-Json -Compress)
                Send-HttpResponse -Stream $stream -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes($safeSys))
            } else {
                $avail = Get-AvailableModels -State $State -AllowUncensored $true
                $installedIds = New-Object System.Collections.Generic.HashSet[string]([StringComparer]::OrdinalIgnoreCase)
                foreach ($im in $avail.models) {
                    [void]$installedIds.Add([string]$im.id)
                    [void]$installedIds.Add(([string]$im.id -replace ':latest$', ''))
                }
                $recsOut = @()
                foreach ($rec in (Get-RecommendedModelsForTier -Tier $sys.tier)) {
                    $item = $rec.Clone()
                    $item.installed = ($installedIds.Contains([string]$rec.id) -or $installedIds.Contains(([string]$rec.id -replace ':latest$', '')))
                    $recsOut += $item
                }
                $full = $sys.Clone()
                $full.ok = $true
                $full.ollamaOnline = [bool]$avail.ollamaOnline
                $full.version = [string]$State.AppVersion
                $full.recommendedModels = $recsOut
                Send-HttpResponse -Stream $stream -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes(($full | ConvertTo-Json -Depth 6 -Compress)))
            }
        }
        elseif ($path -eq "/api/models") {
            $allowUnc = if ($isAdmin) { $true } else { [bool]$guestCfg.allowUncensored }
            $info = Get-AvailableModels -State $State -AllowUncensored $allowUnc
            $mj = (@{ ok = $true; ollamaOnline = [bool]$info.ollamaOnline; models = @($info.models) } | ConvertTo-Json -Depth 6 -Compress)
            Send-HttpResponse -Stream $stream -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes($mj))
        }
        elseif ($path -eq "/api/models/pull") {
            if ($method -ne "POST") {
                Send-HttpResponse -Stream $stream -StatusCode 405 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Method not allowed."}'))
            } elseif (-not $isAdmin) {
                Send-HttpResponse -Stream $stream -StatusCode 403 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Admin access required to install models."}'))
            } else {
                $mp = $null
                try { $mp = $bodyStr | ConvertFrom-Json } catch {}
                $mTag = if ($mp -and $mp.name) { ([string]$mp.name).Trim() } else { "" }
                if (-not $mTag -or $mTag -notmatch '^[a-zA-Z0-9._:/-]{2,120}$') {
                    Send-HttpResponse -Stream $stream -StatusCode 400 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Invalid model tag."}'))
                } else {
                    Write-AgentAuditLog -State $State -RemoteIp $rateLimitIp -Action "MODEL_PULL" -Target $mTag -Ok $true
                    Invoke-PullOllamaModelStream -State $State -ClientStream $stream -ModelName $mTag
                }
            }
        }
        elseif ($path -eq "/api/models/delete") {
            if ($method -ne "POST") {
                Send-HttpResponse -Stream $stream -StatusCode 405 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Method not allowed."}'))
            } elseif (-not $isAdmin) {
                Send-HttpResponse -Stream $stream -StatusCode 403 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Admin access required to delete models."}'))
            } else {
                $md = $null
                try { $md = $bodyStr | ConvertFrom-Json } catch {}
                $mTag = if ($md -and $md.name) { ([string]$md.name).Trim() } else { "" }
                if (-not $mTag -or $mTag -notmatch '^[a-zA-Z0-9._:/-]{2,120}$') {
                    Send-HttpResponse -Stream $stream -StatusCode 400 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Invalid model tag."}'))
                } else {
                    try {
                        $delBody = (@{ name = $mTag } | ConvertTo-Json -Compress)
                        Invoke-RestMethod -Uri "http://127.0.0.1:11434/api/delete" -Method DELETE -Body ([System.Text.Encoding]::UTF8.GetBytes($delBody)) -ContentType "application/json; charset=utf-8" -TimeoutSec 10 | Out-Null
                        Write-AgentAuditLog -State $State -RemoteIp $rateLimitIp -Action "MODEL_DELETE" -Target $mTag -Ok $true
                        Send-HttpResponse -Stream $stream -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":true}'))
                    } catch {
                        $ei = Get-WebExceptionDetails -Exception $_.Exception
                        $ej = (@{ ok = $false; error = $ei.Message } | ConvertTo-Json -Compress)
                        Send-HttpResponse -Stream $stream -StatusCode 500 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes($ej))
                    }
                }
            }
        }
        elseif ($path -eq "/api/audit-log") {
            if (-not $isAdmin) {
                Send-HttpResponse -Stream $stream -StatusCode 403 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Admin access required."}'))
            } else {
                $auditEntries = @(Get-RecentAuditLog -State $State -Limit 80)
                $aj = (@{ ok = $true; entries = $auditEntries } | ConvertTo-Json -Depth 5 -Compress)
                Send-HttpResponse -Stream $stream -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes($aj))
            }
        }
        elseif ($path -eq "/api/search") {
            if ((-not $isAdmin) -and (-not $guestCfg.allowWebSearch)) {
                Send-HttpResponse -Stream $stream -StatusCode 403 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Web search is disabled for guests."}'))
            } else {
                $q = ""
                if ($queryStr -match "q=([^&]+)") { $q = [uri]::UnescapeDataString(($Matches[1] -replace '\+', ' ')) }
                $sd = Invoke-LiveWebSearch -Query $q
                $sj = (@{ query = $q; timestamp = (Get-Date).ToString("yyyy-MM-dd HH:mm:ss"); results = @($sd.results); contextText = $sd.contextText; totalChars = $sd.totalChars } | ConvertTo-Json -Depth 6 -Compress)
                Send-HttpResponse -Stream $stream -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes($sj))
            }
        }
        elseif ($path -eq "/api/gpu" -or $path -eq "/api/telemetry") {
            $gpu = Get-GpuTelemetry -State $State
            if ((-not $isAdmin) -and (-not $guestCfg.allowUncensored) -and $gpu.loadedModels) {
                $gpu = $gpu.Clone()
                $gpu.loadedModels = @($gpu.loadedModels | Where-Object { [string]$_.name -notmatch 'uncensored|abliterated' })
            }
            Send-HttpResponse -Stream $stream -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes(($gpu | ConvertTo-Json -Depth 5 -Compress)))
        }
        elseif ($path -eq "/api/unload") {
            if ($method -ne "POST") {
                Send-HttpResponse -Stream $stream -StatusCode 405 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Method not allowed."}'))
            } elseif (-not $isAdmin) {
                Send-HttpResponse -Stream $stream -StatusCode 403 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Admin access required."}'))
            } else {
                $resUnload = Invoke-UnloadAllOllamaModels -State $State
                Send-HttpResponse -Stream $stream -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes(($resUnload | ConvertTo-Json -Depth 4 -Compress)))
            }
        }
        elseif ($path -eq "/api/shutdown") {
            if ($method -ne "POST") {
                Send-HttpResponse -Stream $stream -StatusCode 405 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Method not allowed."}'))
            } elseif (-not $isAdmin) {
                Write-AgentAuditLog -State $State -RemoteIp $rateLimitIp -Action "GUEST_BLOCKED_SHUTDOWN" -Target "403 Forbidden" -Ok $false
                Send-HttpResponse -Stream $stream -StatusCode 403 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Only Admin or local session can shut down Onyx."}'))
            } else {
                Write-AgentAuditLog -State $State -RemoteIp $rateLimitIp -Action "SYSTEM_SHUTDOWN" -Target "Ollama + WebUI" -Ok $true
                $resUnload = Invoke-UnloadAllOllamaModels -State $State
                $sdJson = (@{ ok = $true; unloaded = @($resUnload.unloaded); message = "Shutting down Ollama and Onyx." } | ConvertTo-Json -Depth 4 -Compress)
                Send-HttpResponse -Stream $stream -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes($sdJson))
                try { $Client.Close() } catch {}
                $State.ShutdownRequestedAt = [DateTime]::UtcNow
                $State.ShutdownRequested = $true
                return
            }
        }
        elseif ($path -eq "/api/network") {
            if (-not $isAdmin) {
                Send-HttpResponse -Stream $stream -StatusCode 403 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Admin access required."}'))
            } else {
                $net = Get-NetworkInfo -State $State
                $net.isLocalClient = $isLocal
                Send-HttpResponse -Stream $stream -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes(($net | ConvertTo-Json -Compress)))
            }
        }
        elseif ($path -eq "/api/repair-json") {
            if ($method -ne "POST") {
                Send-HttpResponse -Stream $stream -StatusCode 405 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Method not allowed."}'))
            } elseif (-not $isAdmin) {
                Send-HttpResponse -Stream $stream -StatusCode 403 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Admin access required."}'))
            } else {
                $repaired = Repair-AgentJsonString -RawText $bodyStr
                Send-HttpResponse -Stream $stream -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes($repaired))
            }
        }
        elseif ($path -eq "/api/agent") {
            if ($method -ne "POST") {
                Send-HttpResponse -Stream $stream -StatusCode 405 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Method not allowed."}'))
            } elseif (-not $isAdmin) {
                Write-AgentAuditLog -State $State -RemoteIp $rateLimitIp -Action "GUEST_BLOCKED_AGENT" -Target "403 Forbidden" -Ok $false
                Send-HttpResponse -Stream $stream -StatusCode 403 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Guest mode cannot access PC Agent tools."}'))
            } else {
                $payload = $null
                try { $payload = $bodyStr | ConvertFrom-Json } catch {
                    $safeJson = Repair-AgentJsonString -RawText $bodyStr
                    try { $payload = $safeJson | ConvertFrom-Json } catch {
                        $er = (@{ ok = $false; output = "Invalid tool call JSON: $($_.Exception.Message)" } | ConvertTo-Json -Compress)
                        Send-HttpResponse -Stream $stream -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes($er))
                        $Client.Close(); return
                    }
                }
                $result = Invoke-AgentTool -State $State -Payload $payload -IsLocal $isLocal -RemoteIp $rateLimitIp -IsSessionAuthenticated $isAuthorized
                Send-HttpResponse -Stream $stream -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes(($result | ConvertTo-Json -Depth 6 -Compress)))
            }
        }
        elseif ($path -eq "/api/chat-stream") {
            if ($method -ne "POST") {
                Send-HttpResponse -Stream $stream -StatusCode 405 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Method not allowed."}'))
                $Client.Close(); return
            }
            $allowAgent = $isAdmin
            $allowUnc = if ($isAdmin) { $true } else { [bool]$guestCfg.allowUncensored }
            $reqPre = $null
            try { $reqPre = ConvertFrom-JsonLarge -JsonText $bodyStr } catch {}
            $reqModelPre = if ($reqPre -and $reqPre.model) { [string]$reqPre.model } else { "" }
            if (-not $reqPre) {
                Send-HttpResponse -Stream $stream -StatusCode 400 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Invalid JSON."}'))
            } elseif ([string]::IsNullOrWhiteSpace($reqModelPre) -or -not $reqPre.messages -or @($reqPre.messages).Count -eq 0) {
                Send-HttpResponse -Stream $stream -StatusCode 400 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Missing model or messages."}'))
            } elseif ((-not $allowUnc) -and ($reqModelPre -match 'uncensored|abliterated')) {
                Send-HttpResponse -Stream $stream -StatusCode 403 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"guestBlocked":true,"error":"Guest mode: uncensored models are disabled."}'))
            } else {
                Invoke-OllamaChatStreamWithLoopBreaker -State $State -Client $Client -ClientStream $stream -RequestBodyJson $bodyStr -MaxThinkTokens 1200 -AllowAgent $allowAgent -AllowUncensored $allowUnc
            }
        }
        elseif ($path -eq "/api/chat") {
            if (-not $isAdmin) {
                Send-HttpResponse -Stream $stream -StatusCode 403 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"guestBlocked":true,"error":"Guests store chats locally in their browser."}'))
            } elseif ($method -eq "POST") {
                $chatObj = $null
                try { $chatObj = ConvertFrom-JsonLarge -JsonText $bodyStr } catch {}
                if ($chatObj -and $chatObj.id) {
                    $saved = Save-SingleChatLocked -State $State -ChatObj $chatObj
                    $okTxt = if ($saved) { '{"ok":true}' } else { '{"ok":false}' }
                    Send-HttpResponse -Stream $stream -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes($okTxt))
                } else {
                    Send-HttpResponse -Stream $stream -StatusCode 400 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Missing chat id."}'))
                }
            } elseif ($method -eq "DELETE") {
                $cid = ""
                if ($queryStr -match "id=([^&]+)") { $cid = [uri]::UnescapeDataString($Matches[1]) }
                if ($cid) {
                    [void](Remove-SingleChatLocked -State $State -ChatId $cid)
                    Send-HttpResponse -Stream $stream -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":true}'))
                } else {
                    Send-HttpResponse -Stream $stream -StatusCode 400 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Missing id query parameter."}'))
                }
            } else {
                Send-HttpResponse -Stream $stream -StatusCode 405 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Method not allowed."}'))
            }
        }
        elseif ($path -eq "/api/chats") {
            if (-not $isAdmin) {
                Send-HttpResponse -Stream $stream -StatusCode 403 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"guestBlocked":true,"error":"Guests cannot access Admin chats."}'))
            } elseif ($method -eq "GET") {
                $chatsArr = @(Get-AllChatsLocked -State $State)
                $json = if ($chatsArr.Count -eq 0) { "[]" } else { ConvertTo-JsonLarge -InputObject $chatsArr }
                Send-HttpResponse -Stream $stream -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes($json))
            } elseif ($method -eq "POST") {
                if ([string]::IsNullOrWhiteSpace($bodyStr) -or -not $bodyStr.Trim().StartsWith("[")) {
                    Send-HttpResponse -Stream $stream -StatusCode 400 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"JSON array expected."}'))
                } else {
                    try {
                        $inc = ConvertFrom-JsonLarge -JsonText $bodyStr
                        $incArr = @(Get-FlatChatsList -Node $inc)
                        [void](Merge-BulkChatsLocked -State $State -IncomingChats $incArr)
                        Send-HttpResponse -Stream $stream -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":true}'))
                    } catch {
                        Send-HttpResponse -Stream $stream -StatusCode 400 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Invalid JSON."}'))
                    }
                }
            } elseif ($method -eq "DELETE") {
                [System.Threading.Monitor]::Enter($State.ChatsLock)
                try { Write-ChatsFileAtomic -State $State -ChatsArray @() } finally { [System.Threading.Monitor]::Exit($State.ChatsLock) }
                Write-AgentAuditLog -State $State -RemoteIp $rateLimitIp -Action "CLEAR_ALL_CHATS" -Target "All conversations deleted" -Ok $true
                Send-HttpResponse -Stream $stream -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":true}'))
            } else {
                Send-HttpResponse -Stream $stream -StatusCode 405 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Method not allowed."}'))
            }
        }
        elseif ($path.StartsWith("/api/")) {
            Send-HttpResponse -Stream $stream -StatusCode 404 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"API endpoint not found."}'))
        }
        else {
            Send-HttpResponse -Stream $stream -ContentType "text/html; charset=utf-8" -BodyBytes ([System.IO.File]::ReadAllBytes($State.HtmlPath))
        }
        $Client.Close()
    } catch {
        if ($Client) { try { $Client.Close() } catch {} }
    }
}
