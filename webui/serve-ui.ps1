# Onyx — Multi-Threaded Local HTTP & HTTPS Server Coordinator
# Uses PowerShell RunspacePool (2..16 concurrent workers) + Synchronized SharedState
param(
    [int]$HttpPort = 8080,
    [int]$HttpsPort = 8443
)

[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
# Raise .NET ServicePoint limit from default 2 so concurrent streams + telemetry never deadlock Ollama
[Net.ServicePointManager]::DefaultConnectionLimit = 64
[Net.ServicePointManager]::Expect100Continue = $false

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
$settingsFile = Join-Path $dataDir "settings.json"
$updatesDir = Join-Path $dataDir "updates"
$blobsDir = Join-Path $dataDir "blobs"
$snapshotsDir = Join-Path $dataDir "agent_snapshots"
$shellSessionsDir = Join-Path $dataDir "shell_sessions"
$agentNotesDir = Join-Path $dataDir "agent_notes"
$bgJobsDir = Join-Path $dataDir "bg_jobs"
$ragIndexDir = Join-Path $dataDir "rag_index"
$mcpConfigFile = Join-Path $dataDir "mcp_servers.json"
$skillsDir = Join-Path $baseDir "skills"
$agentEnginePath = Join-Path $baseDir "agent-engine.ps1"
$updaterScriptPath = Join-Path $baseDir "updater.ps1"
foreach ($d in @($updatesDir, $blobsDir, $snapshotsDir, $shellSessionsDir, $agentNotesDir, $bgJobsDir, $ragIndexDir)) {
    if (-not (Test-Path $d)) { New-Item -ItemType Directory -Path $d -Force | Out-Null }
}

# Startup sweep for stale Onyx-owned processes & temp artifacts (jan orphans.rs pattern)
try {
    Get-CimInstance Win32_Process -Filter "Name='msedge.exe' OR Name='chrome.exe'" -ErrorAction SilentlyContinue |
        Where-Object { $_.CommandLine -and ($_.CommandLine -match '--user-data-dir=.*onyx_pdf_') } |
        ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }
    $nowUtc = [DateTime]::UtcNow
    Get-ChildItem -Path $env:TEMP -Directory -Filter "onyx_pdf_*" -ErrorAction SilentlyContinue | ForEach-Object {
        if (($nowUtc - $_.LastWriteTimeUtc).TotalMinutes -gt 10) {
            Remove-Item -LiteralPath $_.FullName -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
    Get-ChildItem -Path $env:TEMP -File -Filter "onyx_cmd_*.txt" -ErrorAction SilentlyContinue | ForEach-Object {
        if (($nowUtc - $_.LastWriteTimeUtc).TotalHours -gt 24) {
            Remove-Item -LiteralPath $_.FullName -Force -ErrorAction SilentlyContinue
        }
    }
    Get-ChildItem -Path $updatesDir -ErrorAction SilentlyContinue | ForEach-Object {
        if (($nowUtc - $_.LastWriteTimeUtc).TotalHours -gt 24) {
            Remove-Item -LiteralPath $_.FullName -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
    Get-ChildItem -Path $snapshotsDir -Directory -ErrorAction SilentlyContinue | ForEach-Object {
        if (($nowUtc - $_.LastWriteTimeUtc).TotalDays -gt 7) {
            Remove-Item -LiteralPath $_.FullName -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
    Get-ChildItem -Path $shellSessionsDir -File -ErrorAction SilentlyContinue | ForEach-Object {
        if (($nowUtc - $_.LastWriteTimeUtc).TotalDays -gt 3) {
            Remove-Item -LiteralPath $_.FullName -Force -ErrorAction SilentlyContinue
        }
    }
    Get-ChildItem -Path $blobsDir -File -ErrorAction SilentlyContinue | ForEach-Object {
        if (($nowUtc - $_.LastWriteTimeUtc).TotalDays -gt 30) {
            Remove-Item -LiteralPath $_.FullName -Force -ErrorAction SilentlyContinue
        }
    }
    Get-ChildItem -Path $agentNotesDir -File -ErrorAction SilentlyContinue | ForEach-Object {
        if (($nowUtc - $_.LastWriteTimeUtc).TotalDays -gt 30) {
            Remove-Item -LiteralPath $_.FullName -Force -ErrorAction SilentlyContinue
        }
    }
    Get-ChildItem -Path $bgJobsDir -File -ErrorAction SilentlyContinue | ForEach-Object {
        if (($nowUtc - $_.LastWriteTimeUtc).TotalDays -gt 3) {
            Remove-Item -LiteralPath $_.FullName -Force -ErrorAction SilentlyContinue
        }
    }
    Get-ChildItem -Path $ragIndexDir -File -ErrorAction SilentlyContinue | ForEach-Object {
        if (($nowUtc - $_.LastWriteTimeUtc).TotalDays -gt 30) {
            Remove-Item -LiteralPath $_.FullName -Force -ErrorAction SilentlyContinue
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
if (-not (Test-Path $mcpConfigFile)) {
    [System.IO.File]::WriteAllText($mcpConfigFile, '[]', $utf8NoBom)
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

# Restrict NTFS permissions on sensitive local secret files to current user + SYSTEM (best-effort)
function Protect-PrivateFileAcl([string]$FilePath) {
    try {
        if (-not $FilePath -or -not (Test-Path -LiteralPath $FilePath)) { return }
        $acl = New-Object System.Security.AccessControl.FileSecurity
        $acl.SetAccessRuleProtection($true, $false)
        $me = [System.Security.Principal.WindowsIdentity]::GetCurrent().User
        $sysSid = New-Object System.Security.Principal.SecurityIdentifier([System.Security.Principal.WellKnownSidType]::LocalSystemSid, $null)
        $acl.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule($me, "FullControl", "Allow")))
        $acl.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule($sysSid, "FullControl", "Allow")))
        [System.IO.File]::SetAccessControl($FilePath, $acl)
    } catch {}
}
foreach ($secFile in @($pinFile, $guestConfigFile, $sessionsFile, $pfxPassFile, $pfxPath, $mcpConfigFile)) {
    Protect-PrivateFileAcl $secFile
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
        Protect-PrivateFileAcl $pfxPath
        Protect-PrivateFileAcl $pfxPassFile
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
    AgentNotesDir = $agentNotesDir
    BgJobsDir = $bgJobsDir
    RagIndexDir = $ragIndexDir
    McpConfigFile = $mcpConfigFile
    ChatsFile = $chatsFile
    ChatsDir = $chatsDir
    SessionsFile = $sessionsFile
    UpdateConfigFile = $updateConfigFile
    SettingsFile = $settingsFile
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
    AppVersion = "1.5.6"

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
    SettingsLock = [object]::new()
    SearchCacheLock = [object]::new()
    AgentRunsLock = [object]::new()
    SnapshotsLock = [object]::new()
    ShellSessionLock = [object]::new()
    AgentNotesLock = [object]::new()
    BgJobsLock = [object]::new()
    RagLock = [object]::new()
    McpLock = [object]::new()
    BlobLock = [object]::new()

    Sessions = @{}
    AuthFailures = @{}
    RateBuckets = @{}
    ActiveStreams = @{}
    CancelTombstones = @{}
    ModelShowCache = @{}
    ModelSearchCache = @{}
    ModelLoadOutcomes = @{}
    AssetCache = @{}
    AgentRuns = @{}
    BgJobs = [hashtable]::Synchronized(@{})
    RepoMapCache = [hashtable]::Synchronized(@{})
    McpToolsCache = [hashtable]::Synchronized(@{})
    McpStdioSessions = [hashtable]::Synchronized(@{})
    ActiveAgentWorkers = [System.Collections.ArrayList]::Synchronized((New-Object System.Collections.ArrayList))
    AgentPool = $null
    ToolPool = $null
    CachedAdminPin = ""
    CachedGuestPin = ""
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

# Dedicated bounded RunspacePool for durable server-side Agent Runs (prevents handle leaks & concurrency floods)
$agentPool = [System.Management.Automation.Runspaces.RunspaceFactory]::CreateRunspacePool(1, 4)
$agentPool.Open()
$SharedState.AgentPool = $agentPool

# Dedicated bounded RunspacePool for parallel read-only tool calls (prevents deadlocking AgentPool)
$toolPool = [System.Management.Automation.Runspaces.RunspaceFactory]::CreateRunspacePool(1, 4)
$toolPool.Open()
$SharedState.ToolPool = $toolPool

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
            while ($httpListener.Pending() -and $activeWorkers.Count -lt 64) {
                $c = $httpListener.AcceptTcpClient()
                Dispatch-TcpClient -TcpClient $c -UseTls $false
                $acceptedAny = $true
            }
            while ($httpsListener -and $httpsListener.Pending() -and $activeWorkers.Count -lt 64) {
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

        # Reap completed durable agent run pipelines cleanly so zero PowerShell handles ever leak
        if ($SharedState.ActiveAgentWorkers.Count -gt 0) {
            [System.Threading.Monitor]::Enter($SharedState.AgentRunsLock)
            try {
                for ($ai = $SharedState.ActiveAgentWorkers.Count - 1; $ai -ge 0; $ai--) {
                    $aw = $SharedState.ActiveAgentWorkers[$ai]
                    if ($aw.Handle.IsCompleted) {
                        try { $aw.PS.EndInvoke($aw.Handle) } catch {}
                        try { $aw.PS.Dispose() } catch {}
                        $SharedState.ActiveAgentWorkers.RemoveAt($ai)
                    }
                }
            } finally { [System.Threading.Monitor]::Exit($SharedState.AgentRunsLock) }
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

# Graceful shutdown: stop listeners, abort active streams/runs, release mutex early so restarts/updates never deadlock
try { if ($httpListener) { $httpListener.Stop() } } catch {}
try { if ($httpsListener) { $httpsListener.Stop() } } catch {}

try {
    [System.Threading.Monitor]::Enter($SharedState.StreamLock)
    try {
        foreach ($sk in @($SharedState.ActiveStreams.Keys)) {
            $sReq = $SharedState.ActiveStreams[$sk]
            if ($sReq) { try { $sReq.Abort() } catch {} }
        }
        $SharedState.ActiveStreams.Clear()
    } finally { [System.Threading.Monitor]::Exit($SharedState.StreamLock) }
} catch {}

try {
    [System.Threading.Monitor]::Enter($SharedState.AgentRunsLock)
    try {
        foreach ($rk in @($SharedState.AgentRuns.Keys)) {
            $SharedState.AgentRuns[$rk].CancelRequested = $true
        }
    } finally { [System.Threading.Monitor]::Exit($SharedState.AgentRunsLock) }
} catch {}

try {
    [System.Threading.Monitor]::Enter($SharedState.BgJobsLock)
    try {
        foreach ($jk in @($SharedState.BgJobs.Keys)) {
            $jb = $SharedState.BgJobs[$jk]
            if ($jb -and $jb.Pid -and (-not $jb.Stopped)) {
                $jpid = [int]$jb.Pid
                try {
                    if ($jb.Process -and (-not $jb.Process.HasExited)) {
                        & taskkill.exe /PID $jpid /T /F 2>$null | Out-Null
                    }
                } catch {
                    try { Stop-Process -Id $jpid -Force -ErrorAction SilentlyContinue } catch {}
                }
                $jb.Stopped = $true
            }
            if ($jb -and $jb.JobObject) { try { $jb.JobObject.TerminateAndDispose() } catch {} }
            if ($jb -and $jb.Process) { try { $jb.Process.Dispose() } catch {} }
        }
    } finally { [System.Threading.Monitor]::Exit($SharedState.BgJobsLock) }
} catch {}

try {
    [System.Threading.Monitor]::Enter($SharedState.McpLock)
    try {
        foreach ($mk in @($SharedState.McpStdioSessions.Keys)) {
            $ms = $SharedState.McpStdioSessions[$mk]
            if ($ms) {
                try { if ($ms.JobObject) { $ms.JobObject.TerminateAndDispose() } } catch {}
                try {
                    if ($ms.Process -and (-not $ms.Process.HasExited)) {
                        & taskkill.exe /PID ([int]$ms.Process.Id) /T /F 2>$null | Out-Null
                    }
                } catch {}
                try { if ($ms.Process) { $ms.Process.Dispose() } } catch {}
            }
        }
        $SharedState.McpStdioSessions.Clear()
    } finally { [System.Threading.Monitor]::Exit($SharedState.McpLock) }
} catch {}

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
            if ($fStatus -and ($fStatus -match "(?:^|[^\d])(?:$HttpPort|$HttpsPort)(?:[^\d]|$)")) {
                & $tsExe funnel off 2>$null | Out-Null
            }
        }
    } catch {}
}

# Release mutex BEFORE bounded worker drain so self-updater can relaunch immediately without deadlock
try { if ($serverMutex) { $serverMutex.ReleaseMutex() } } catch {}
try { if ($serverMutex) { $serverMutex.Dispose() } } catch {}

# Bounded 2.5s worker drain (never hang 5 minutes waiting on a stalled client)
$drainDeadline = [DateTime]::UtcNow.AddMilliseconds(2500)
while ([DateTime]::UtcNow -lt $drainDeadline -and ($activeWorkers.Count -gt 0 -or $SharedState.ActiveAgentWorkers.Count -gt 0)) {
    for ($i = $activeWorkers.Count - 1; $i -ge 0; $i--) {
        if ($activeWorkers[$i].Handle.IsCompleted) {
            try { $activeWorkers[$i].PS.EndInvoke($activeWorkers[$i].Handle) } catch {}
            try { $activeWorkers[$i].PS.Dispose() } catch {}
            $activeWorkers.RemoveAt($i)
        }
    }
    Start-Sleep -Milliseconds 50
}

try { $toolPool.BeginClose($null, $null) | Out-Null } catch {}
try { $agentPool.BeginClose($null, $null) | Out-Null } catch {}
try { $pool.BeginClose($null, $null) | Out-Null } catch {}

[Environment]::Exit(0)
