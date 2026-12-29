# Onyx — Multi-Threaded Local HTTP & HTTPS Server Coordinator
# Uses PowerShell RunspacePool (2..16 concurrent workers) + Synchronized SharedState
param(
    [int]$HttpPort = 8080,
    [int]$HttpsPort = 8443
)

[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

$baseDir = $PSScriptRoot
$rootDir = Split-Path -Parent $baseDir
$dataDir = Join-Path $baseDir "data"
if (-not (Test-Path $dataDir)) {
    New-Item -ItemType Directory -Path $dataDir -Force | Out-Null
}
$chatsDir = Join-Path $dataDir "chats"
if (-not (Test-Path $chatsDir)) {
    New-Item -ItemType Directory -Path $chatsDir -Force | Out-Null
}

$updateConfigFile = Join-Path $dataDir "update_config.json"
$updatesDir = Join-Path $dataDir "updates"
$blobsDir = Join-Path $dataDir "blobs"
$snapshotsDir = Join-Path $dataDir "agent_snapshots"
$shellSessionsDir = Join-Path $dataDir "shell_sessions"
$skillsDir = Join-Path $baseDir "skills"
$agentEnginePath = Join-Path $baseDir "agent-engine.ps1"
$updaterScriptPath = Join-Path $baseDir "updater.ps1"
foreach ($d in @($updatesDir, $blobsDir, $snapshotsDir, $shellSessionsDir)) {
    if (-not (Test-Path $d)) { New-Item -ItemType Directory -Path $d -Force | Out-Null }
}

# Startup sweep for stale Onyx-owned temp artifacts (PDF profiles >10m, command output captures >24h)
try {
    $nowUtc = [DateTime]::UtcNow
    Get-ChildItem -Path $env:TEMP -Directory -Filter "onyx_pdf_*" -ErrorAction SilentlyContinue | ForEach-Object {
        if (($nowUtc - $_.LastWriteTimeUtc).TotalMinutes -gt 10) {
            Remove-Item -Path $_.FullName -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
    Get-ChildItem -Path $env:TEMP -File -Filter "onyx_cmd_*.txt" -ErrorAction SilentlyContinue | ForEach-Object {
        if (($nowUtc - $_.LastWriteTimeUtc).TotalHours -gt 24) {
            Remove-Item -Path $_.FullName -Force -ErrorAction SilentlyContinue
        }
    }
    Get-ChildItem -Path $updatesDir -ErrorAction SilentlyContinue | ForEach-Object {
        if (($nowUtc - $_.LastWriteTimeUtc).TotalHours -gt 24) {
            Remove-Item -Path $_.FullName -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
    Get-ChildItem -Path $snapshotsDir -Directory -ErrorAction SilentlyContinue | ForEach-Object {
        if (($nowUtc - $_.LastWriteTimeUtc).TotalDays -gt 7) {
            Remove-Item -Path $_.FullName -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
} catch {}

# Single-instance guard scoped to the HTTP port
$mutexName = "Local\OnyxAiStudioServerMutex_$HttpPort"
$createdNew = $false
$serverMutex = New-Object System.Threading.Mutex($true, $mutexName, [ref]$createdNew)
if (-not $createdNew) {
    Write-Host "Onyx is already running on port $HttpPort. Exiting duplicate instance."
    try { $serverMutex.Dispose() } catch {}
    [Environment]::Exit(0)
}

$htmlPath = Join-Path $baseDir "index.html"
$vendorDir = Join-Path $baseDir "vendor"
$iconsDir = Join-Path $baseDir "icons"
$libPath = Join-Path $baseDir "server-lib.ps1"
$chatsFile = Join-Path $dataDir "chats.json"
$sessionsFile = Join-Path $dataDir "sessions.json"
$pinFile = Join-Path $dataDir "admin_pin.txt"
$guestConfigFile = Join-Path $dataDir "guest_config.json"
$auditLogFile = Join-Path $dataDir "audit.log"
$pfxPath = Join-Path $dataDir "onyx-ssl.pfx"
$pfxPassFile = Join-Path $dataDir "ssl_pass.txt"

$utf8NoBom = New-Object System.Text.UTF8Encoding($false)

function New-RandomDigits([int]$Length = 6) {
    $rng = [System.Security.Cryptography.RNGCryptoServiceProvider]::new()
    try {
        $bytes = New-Object byte[] $Length
        $rng.GetBytes($bytes)
        $chars = for ($i = 0; $i -lt $Length; $i++) { [char]([int][char]'0' + ($bytes[$i] % 10)) }
        return (-join $chars)
    } finally {
        $rng.Dispose()
    }
}

function New-RandomSecret([int]$ByteLen = 24) {
    $rng = [System.Security.Cryptography.RNGCryptoServiceProvider]::new()
    try {
        $bytes = New-Object byte[] $ByteLen
        $rng.GetBytes($bytes)
        return ([System.BitConverter]::ToString($bytes)).Replace("-", "").ToLowerInvariant()
    } finally {
        $rng.Dispose()
    }
}

if (-not (Test-Path $chatsFile)) {
    [System.IO.File]::WriteAllText($chatsFile, "[]", $utf8NoBom)
}
if (-not (Test-Path $guestConfigFile)) {
    [System.IO.File]::WriteAllText($guestConfigFile, '{"enabled":false,"pin":"","allowUncensored":false,"allowWebSearch":false}', $utf8NoBom)
}
if (-not (Test-Path $sessionsFile)) {
    [System.IO.File]::WriteAllText($sessionsFile, '{}', $utf8NoBom)
}
if (-not (Test-Path $updateConfigFile)) {
    [System.IO.File]::WriteAllText($updateConfigFile, '{"autoUpdate":false,"checkOnStartup":true,"lastCheckedUtc":"","skippedVersion":"","lastResult":"","lastUpdatedFrom":"","lastUpdatedUtc":""}', $utf8NoBom)
}
if (-not (Test-Path $pinFile)) {
    $initialPin = New-RandomDigits -Length 6
    [System.IO.File]::WriteAllText($pinFile, $initialPin, $utf8NoBom)
} else {
    $cleanPin = ([System.IO.File]::ReadAllText($pinFile, [System.Text.Encoding]::UTF8) -replace "^\uFEFF", "").Trim()
    if (-not $cleanPin -or $cleanPin.Length -lt 4) {
        $cleanPin = New-RandomDigits -Length 6
        [System.IO.File]::WriteAllText($pinFile, $cleanPin, $utf8NoBom)
    }
}

function Find-TailscaleExe {
    $cmd = Get-Command tailscale -ErrorAction SilentlyContinue
    if ($cmd -and $cmd.Source -and (Test-Path $cmd.Source)) { return $cmd.Source }
    $fallback = Join-Path $env:ProgramFiles "Tailscale\tailscale.exe"
    if ($fallback -and (Test-Path $fallback)) { return $fallback }
    return $null
}

# Provision or load dynamic self-signed RSA SAN TLS certificate for HTTPS access
$serverCert = $null
try {
    $pfxPass = ""
    if (Test-Path $pfxPassFile) {
        $pfxPass = ([System.IO.File]::ReadAllText($pfxPassFile, [System.Text.Encoding]::UTF8) -replace "^\uFEFF", "").Trim()
    }
    if (-not $pfxPass) {
        $pfxPass = New-RandomSecret -ByteLen 24
        [System.IO.File]::WriteAllText($pfxPassFile, $pfxPass, $utf8NoBom)
    }

    if (-not (Test-Path $pfxPath)) {
        $dnsList = New-Object System.Collections.Generic.HashSet[string]([StringComparer]::OrdinalIgnoreCase)
        [void]$dnsList.Add("localhost")
        if ($env:COMPUTERNAME) { [void]$dnsList.Add($env:COMPUTERNAME.ToLowerInvariant()) }
        $ipList = New-Object System.Collections.Generic.HashSet[string]
        [void]$ipList.Add("127.0.0.1")

        $cn = "localhost"
        $tsExe = Find-TailscaleExe
        if ($tsExe) {
            try {
                $tsJson = & $tsExe status --json 2>$null | ConvertFrom-Json
                if ($tsJson -and $tsJson.Self) {
                    if ($tsJson.Self.DNSName) {
                        $tsDns = ([string]$tsJson.Self.DNSName).TrimEnd('.')
                        if ($tsDns) {
                            $cn = $tsDns
                            [void]$dnsList.Add($tsDns)
                        }
                    }
                    if ($tsJson.TailscaleIPs) {
                        foreach ($tip in $tsJson.TailscaleIPs) {
                            if ($tip -and ([string]$tip -notmatch ':')) { [void]$ipList.Add([string]$tip) }
                        }
                    }
                }
            } catch {}
        }

        try {
            $ips = Get-NetIPAddress -AddressFamily IPv4 -ErrorAction SilentlyContinue
            foreach ($ip in $ips) {
                if ($ip.IPAddress -ne "127.0.0.1" -and $ip.IPAddress -notlike "169.254.*") {
                    [void]$ipList.Add([string]$ip.IPAddress)
                }
            }
        } catch {}

        $sanParts = @()
        foreach ($d in $dnsList) { $sanParts += "DNS=$d" }
        foreach ($i in $ipList) { $sanParts += "IPAddress=$i" }
        $sanText = $sanParts -join "&"

        $cert = New-SelfSignedCertificate -Subject "CN=$cn" `
            -TextExtension @("2.5.29.17={text}$sanText") `
            -KeyAlgorithm RSA -KeyLength 2048 -Provider "Microsoft Enhanced RSA and AES Cryptographic Provider" `
            -KeyExportPolicy Exportable -KeySpec KeyExchange `
            -NotAfter (Get-Date).AddYears(5) -CertStoreLocation "Cert:\CurrentUser\My"
        $secPwd = ConvertTo-SecureString -String $pfxPass -Force -AsPlainText
        Export-PfxCertificate -Cert $cert -FilePath $pfxPath -Password $secPwd | Out-Null
    }

    if (Test-Path $pfxPath) {
        $serverCert = New-Object System.Security.Cryptography.X509Certificates.X509Certificate2(
            $pfxPath,
            $pfxPass,
            [System.Security.Cryptography.X509Certificates.X509KeyStorageFlags]::UserKeySet
        )
    }
} catch {}

# Synchronized thread-safe state shared across all RunspacePool worker threads
$SharedState = [hashtable]::Synchronized(@{
    RootDir = $rootDir
    BaseDir = $baseDir
    DataDir = $dataDir
    HtmlPath = $htmlPath
    VendorDir = $vendorDir
    IconsDir = $iconsDir
    LibPath = $libPath
    AgentEnginePath = $agentEnginePath
    SkillsDir = $skillsDir
    BlobsDir = $blobsDir
    SnapshotsDir = $snapshotsDir
    ShellSessionsDir = $shellSessionsDir
    ChatsFile = $chatsFile
    ChatsDir = $chatsDir
    SessionsFile = $sessionsFile
    UpdateConfigFile = $updateConfigFile
    UpdatesDir = $updatesDir
    UpdaterScriptPath = $updaterScriptPath
    UpdateRepo = "DaniSaFernandes/onyx"
    ServerPid = [System.Diagnostics.Process]::GetCurrentProcess().Id
    PinFile = $pinFile
    GuestConfigFile = $guestConfigFile
    AuditLogFile = $auditLogFile
    ServerCert = $serverCert
    HttpPort = $HttpPort
    HttpsPort = $HttpsPort
    AppVersion = "1.4.0"

    PinLock = [object]::new()
    GuestLock = [object]::new()
    AuthLock = [object]::new()
    ChatsLock = [object]::new()
    GpuLock = [object]::new()
    NetLock = [object]::new()
    SysLock = [object]::new()
    LogLock = [object]::new()
    ShowCacheLock = [object]::new()
    StreamLock = [object]::new()
    RateLock = [object]::new()
    LoadOutcomeLock = [object]::new()
    AssetCacheLock = [object]::new()
    UpdateLock = [object]::new()
    AgentRunsLock = [object]::new()
    SnapshotsLock = [object]::new()

    Sessions = @{}
    AuthFailures = @{}
    RateBuckets = @{}
    ActiveStreams = @{}
    CancelTombstones = @{}
    ModelShowCache = @{}
    ModelLoadOutcomes = @{}
    AssetCache = @{}
    AgentRuns = @{}
    UpdateCache = $null
    LastUpdateCheck = [DateTime]::MinValue
    UpdateState = "idle"
    UpdateProgressPct = 0
    UpdateError = ""
    UpdateInProgress = $false
    GpuCache = $null
    LastGpuCheck = [DateTime]::MinValue
    NetCache = $null
    LastNetCheck = [DateTime]::MinValue
    SystemProfileCache = $null
    StartedAt = [DateTime]::UtcNow
    ShutdownRequested = $false
    ShutdownRequestedAt = [DateTime]::MinValue
    RestartForUpdate = $false
})

# Load persisted hashed sessions (survives server restarts without storing plaintext tokens on disk)
try {
    $rawSess = ([System.IO.File]::ReadAllText($sessionsFile, [System.Text.Encoding]::UTF8) -replace "^\uFEFF", "").Trim()
    if ($rawSess -and $rawSess.StartsWith("{")) {
        Add-Type -AssemblyName System.Web.Extensions -ErrorAction SilentlyContinue
        $serInit = New-Object System.Web.Script.Serialization.JavaScriptSerializer
        $parsedSess = $serInit.DeserializeObject($rawSess)
        $nowUtc = [DateTime]::UtcNow
        if ($parsedSess -is [System.Collections.IDictionary]) {
            foreach ($hk in $parsedSess.Keys) {
                $rec = $parsedSess[$hk]
                if ($rec -is [System.Collections.IDictionary] -and $rec.ContainsKey("ExpiresUtc")) {
                    $exp = [DateTime]::MinValue
                    if ([DateTime]::TryParse([string]$rec["ExpiresUtc"], [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::RoundtripKind, [ref]$exp)) {
                        if ($exp -gt $nowUtc) {
                            $SharedState.Sessions[[string]$hk] = @{
                                Ip = [string]$rec["Ip"]
                                Role = if ($rec["Role"] -eq "guest") { "guest" } else { "admin" }
                                Expires = $exp
                            }
                        }
                    }
                }
            }
        }
    }
} catch {}

$pool = [System.Management.Automation.Runspaces.RunspaceFactory]::CreateRunspacePool(2, 16)
$pool.Open()

$workerScript = [scriptblock]::Create({
    param($State, $Client, [bool]$UseTls)
    try {
        if (-not $global:_workerLoaded) {
            Add-Type -AssemblyName System.Windows.Forms -ErrorAction SilentlyContinue
            Add-Type -AssemblyName System.Drawing -ErrorAction SilentlyContinue
            Add-Type -AssemblyName System.Web.Extensions -ErrorAction SilentlyContinue
            . $State.LibPath
            if ($State.AgentEnginePath -and (Test-Path $State.AgentEnginePath)) {
                . $State.AgentEnginePath
            }
            $global:_workerLoaded = $true
        }
        Invoke-HandleClientConnection -State $State -Client $Client -UseTls $UseTls
    } finally {
        if ($Client) { try { $Client.Close() } catch {} }
    }
})

$httpListener = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Any, $HttpPort)
$httpListener.Server.SetSocketOption([System.Net.Sockets.SocketOptionLevel]::Socket, [System.Net.Sockets.SocketOptionName]::ReuseAddress, $true)
$httpListener.Start()

$httpsListener = $null
if ($serverCert -and $HttpsPort -gt 0) {
    try {
        $httpsListener = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Any, $HttpsPort)
        $httpsListener.Server.SetSocketOption([System.Net.Sockets.SocketOptionLevel]::Socket, [System.Net.Sockets.SocketOptionName]::ReuseAddress, $true)
        $httpsListener.Start()
    } catch { $httpsListener = $null }
}

$activeWorkers = New-Object System.Collections.ArrayList

function Dispatch-TcpClient($TcpClient, [bool]$UseTls) {
    $ps = [powershell]::Create()
    $ps.RunspacePool = $pool
    [void]$ps.AddScript($workerScript).AddArgument($SharedState).AddArgument($TcpClient).AddArgument($UseTls)
    $handle = $ps.BeginInvoke()
    [void]$activeWorkers.Add([PSCustomObject]@{ PS = $ps; Handle = $handle })
}

$httpsNote = if ($httpsListener) { " and HTTPS (0.0.0.0:$HttpsPort)" } else { "" }
Write-Host "Onyx v$($SharedState.AppVersion) listening on HTTP (0.0.0.0:$HttpPort)$httpsNote"

while ($true) {
    try {
        $acceptedAny = $false
        if (-not $SharedState.ShutdownRequested) {
            while ($httpListener.Pending()) {
                $c = $httpListener.AcceptTcpClient()
                Dispatch-TcpClient -TcpClient $c -UseTls $false
                $acceptedAny = $true
            }
            while ($httpsListener -and $httpsListener.Pending()) {
                $cSsl = $httpsListener.AcceptTcpClient()
                Dispatch-TcpClient -TcpClient $cSsl -UseTls $true
                $acceptedAny = $true
            }
        }

        for ($i = $activeWorkers.Count - 1; $i -ge 0; $i--) {
            $w = $activeWorkers[$i]
            if ($w.Handle.IsCompleted) {
                try { $w.PS.EndInvoke($w.Handle) } catch {}
                try { $w.PS.Dispose() } catch {}
                $activeWorkers.RemoveAt($i)
            }
        }

        if ($SharedState.ShutdownRequested) {
            if (([DateTime]::UtcNow - $SharedState.ShutdownRequestedAt).TotalMilliseconds -ge 250) {
                break
            }
        }

        if (-not $acceptedAny) {
            Start-Sleep -Milliseconds 12
        }
    } catch {
        Start-Sleep -Milliseconds 25
    }
}

# Graceful shutdown: stop listeners; only stop Ollama & Funnel on full shutdown (NOT update restarts)
try { if ($httpListener) { $httpListener.Stop() } } catch {}
try { if ($httpsListener) { $httpsListener.Stop() } } catch {}

if (-not $SharedState.RestartForUpdate) {
    try {
        Get-Process -Name "ollama app" -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
        Start-Sleep -Milliseconds 150
        Get-Process -ErrorAction SilentlyContinue | Where-Object {
            ($_.ProcessName -in @("ollama", "ollama app", "ollama_llama_server")) -or
            ($_.Path -and ($_.Path -like "*\Programs\Ollama\*"))
        } | Stop-Process -Force -ErrorAction SilentlyContinue
    } catch {}

    try {
        $tsExe = Find-TailscaleExe
        if ($tsExe) {
            $fStatus = (& $tsExe funnel status 2>$null) -join "`n"
            if ($fStatus -and ($fStatus -match "$HttpPort|$HttpsPort")) {
                & $tsExe funnel off 2>$null | Out-Null
            }
        }
    } catch {}
}

try {
    $pool.Close()
    $pool.Dispose()
} catch {}

try { if ($serverMutex) { $serverMutex.ReleaseMutex() } } catch {}
try { if ($serverMutex) { $serverMutex.Dispose() } } catch {}

[Environment]::Exit(0)
