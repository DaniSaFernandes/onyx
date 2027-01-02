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
$providersFile = Join-Path $dataDir "providers.json"
$usersFile = Join-Path $dataDir "users.json"
$promptsFile = Join-Path $dataDir "prompts.json"
$imageGenFile = Join-Path $dataDir "image_gen.json"
$memoriesFile = Join-Path $dataDir "memories.json"
$arenaFile = Join-Path $dataDir "arena.json"
$llamaConfigFile = Join-Path $dataDir "llama_server.json"
$workspacesDir = Join-Path $dataDir "workspaces"
$usersChatsDir = Join-Path $dataDir "users_chats"
$skillsDir = Join-Path $baseDir "skills"
$agentEnginePath = Join-Path $baseDir "agent-engine.ps1"
$providersLibPath = Join-Path $baseDir "providers.ps1"
$docsRagLibPath = Join-Path $baseDir "docs-rag.ps1"
$usersLibPath = Join-Path $baseDir "users.ps1"
$extrasLibPath = Join-Path $baseDir "extras.ps1"
$llamaGgufLibPath = Join-Path $baseDir "llama-gguf.ps1"
$workspaceIntelLibPath = Join-Path $baseDir "workspace-intel.ps1"
$updaterScriptPath = Join-Path $baseDir "updater.ps1"
foreach ($d in @($updatesDir, $blobsDir, $snapshotsDir, $shellSessionsDir, $agentNotesDir, $bgJobsDir, $ragIndexDir, $workspacesDir, $usersChatsDir)) {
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
    [System.IO.File]::WriteAllText($guestConfigFile, '{"enabled":false,"pin":"","allowUncensored":false,"allowWebSearch":false,"allowCloudModels":false}', $utf8NoBom)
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
if (-not (Test-Path $providersFile)) {
    [System.IO.File]::WriteAllText($providersFile, '[]', $utf8NoBom)
}
if (-not (Test-Path $usersFile)) {
    [System.IO.File]::WriteAllText($usersFile, '[]', $utf8NoBom)
}
if (-not (Test-Path $promptsFile)) {
    [System.IO.File]::WriteAllText($promptsFile, '[]', $utf8NoBom)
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
foreach ($secFile in @($pinFile, $guestConfigFile, $sessionsFile, $pfxPassFile, $pfxPath, $mcpConfigFile, $providersFile, $usersFile)) {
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
    ProvidersLibPath = $providersLibPath
    DocsRagLibPath = $docsRagLibPath
    UsersLibPath = $usersLibPath
    ExtrasLibPath = $extrasLibPath
    LlamaGgufLibPath = $llamaGgufLibPath
    WorkspaceIntelLibPath = $workspaceIntelLibPath
    MemoriesFile = $memoriesFile
    ArenaFile = $arenaFile
    LlamaConfigFile = $llamaConfigFile
    SkillsDir = $skillsDir
    BlobsDir = $blobsDir
    SnapshotsDir = $snapshotsDir
    ShellSessionsDir = $shellSessionsDir
    AgentNotesDir = $agentNotesDir
    BgJobsDir = $bgJobsDir
    RagIndexDir = $ragIndexDir
    WorkspacesDir = $workspacesDir
    UsersChatsDir = $usersChatsDir
    McpConfigFile = $mcpConfigFile
    ProvidersFile = $providersFile
    UsersFile = $usersFile
    PromptsFile = $promptsFile
    ImageGenFile = $imageGenFile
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
    AppVersion = "1.8.0"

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
    ProvidersLock = [object]::new()
    UsersLock = [object]::new()
    WorkspacesLock = [object]::new()
    PromptsLock = [object]::new()
    ImageGenLock = [object]::new()
    BlobLock = [object]::new()
    MemoryLock = [object]::new()
    ArenaLock = [object]::new()
    ResearchLock = [object]::new()
    LlamaLock = [object]::new()

    Sessions = @{}
    AuthFailures = @{}
    RateBuckets = @{}
    ActiveStreams = @{}
    CancelTombstones = @{}
    ModelShowCache = @{}
    ModelSearchCache = @{}
    ModelLoadOutcomes = @{}
    GgufHeaderCache = [hashtable]::Synchronized(@{})
    ResearchRuns = [hashtable]::Synchronized(@{})
    LlamaProc = $null
    LlamaJob = $null
    LlamaJobAttached = $false
    LlamaJobError = ""
    LlamaActiveModel = ""
    LlamaActiveModelPath = ""
    LlamaActivePort = 0
    LlamaActiveCommand = ""
    LlamaActiveExtraArgs = ""
    LlamaActiveExe = ""
    LlamaInstallState = $null
    LlamaDownloadState = $null
    LlamaDownloadCancel = $false
    ExternalLlamaCache = [hashtable]::Synchronized(@{})
    ProviderModelsCache = [hashtable]::Synchronized(@{})
    AssetCache = @{}
    TrayContext = $null
    AgentRuns = @{}
    AgentRunsDir = (Join-Path $dataDir "agent_runs")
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
                            $sessRole = if ($rec["Role"] -in @("admin", "member", "guest")) { [string]$rec["Role"] } else { "admin" }
                            $SharedState.Sessions[[string]$hk] = @{
                                Ip = [string]$rec["Ip"]
                                Role = $sessRole
                                UserId = if ($rec.ContainsKey("UserId")) { [string]$rec["UserId"] } else { "" }
                                Username = if ($rec.ContainsKey("Username")) { [string]$rec["Username"] } else { "" }
                                Permissions = if ($rec.ContainsKey("Permissions") -and $rec["Permissions"] -is [System.Collections.IDictionary]) { $rec["Permissions"] } else { $null }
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

# Load llama-gguf manager in coordinator so stale PID sweep, Job Object ownership & tray controls work natively
try {
    if ($llamaGgufLibPath -and (Test-Path -LiteralPath $llamaGgufLibPath)) {
        . $libPath
        if (Test-Path -LiteralPath $providersLibPath) { . $providersLibPath }
        . $llamaGgufLibPath
        [void](Clear-StaleLlamaServerPid -State $SharedState)
        try {
            $bootSrv = Get-ServerSettings -State $SharedState
            $bootLlama = Get-LlamaServerConfig -State $SharedState
            if ($bootSrv.primaryBackend -eq "llama-server" -and $bootLlama.autoStart -and $bootLlama.lastModelPath -and (Test-Path -LiteralPath $bootLlama.lastModelPath -PathType Leaf)) {
                $autoExe = Find-LlamaServerExe -State $SharedState
                if ($autoExe) {
                    Write-Host "[*] Auto-starting native llama-server with $($bootLlama.lastModelPath)..."
                    $autoRes = Start-LlamaServerProcess -State $SharedState -ModelPath ([string]$bootLlama.lastModelPath)
                    if (-not $autoRes.ok) { Write-Warning "llama-server auto-start failed: $($autoRes.error)" }
                }
            }
        } catch {}
    }
} catch {}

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
            if ($State.ProvidersLibPath -and (Test-Path $State.ProvidersLibPath)) {
                . $State.ProvidersLibPath
            }
            if ($State.DocsRagLibPath -and (Test-Path $State.DocsRagLibPath)) {
                . $State.DocsRagLibPath
            }
            if ($State.UsersLibPath -and (Test-Path $State.UsersLibPath)) {
                . $State.UsersLibPath
            }
            if ($State.ExtrasLibPath -and (Test-Path $State.ExtrasLibPath)) {
                . $State.ExtrasLibPath
            }
            if ($State.LlamaGgufLibPath -and (Test-Path $State.LlamaGgufLibPath)) {
                . $State.LlamaGgufLibPath
            }
            if ($State.WorkspaceIntelLibPath -and (Test-Path $State.WorkspaceIntelLibPath)) {
                . $State.WorkspaceIntelLibPath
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

# Windows System Tray Icon (dedicated STA thread; skipped silently in non-interactive sessions or ONYX_NO_TRAY=1)
$trayRunspace = $null
if ([Environment]::UserInteractive -and ($env:ONYX_NO_TRAY -ne "1")) {
    try {
        $trayRunspace = [System.Management.Automation.Runspaces.RunspaceFactory]::CreateRunspace()
        $trayRunspace.ApartmentState = [System.Threading.ApartmentState]::STA
        $trayRunspace.ThreadOptions = [System.Management.Automation.Runspaces.PSThreadOptions]::ReuseThread
        $trayRunspace.Open()
        $trayPs = [powershell]::Create()
        $trayPs.Runspace = $trayRunspace
        [void]$trayPs.AddScript({
            param($St)
            try {
                Add-Type -AssemblyName System.Windows.Forms -ErrorAction Stop
                Add-Type -AssemblyName System.Drawing -ErrorAction Stop
                Add-Type -TypeDefinition @"
using System;
using System.Runtime.InteropServices;
public static class OnyxTrayIconWin32 {
    [DllImport("user32.dll", SetLastError = true)]
    public static extern bool DestroyIcon(IntPtr hIcon);
}
"@ -ErrorAction SilentlyContinue
                [System.Windows.Forms.Application]::EnableVisualStyles()

                $notify = New-Object System.Windows.Forms.NotifyIcon
                $notify.Text = "Onyx · idle (:$($St.HttpPort))"
                $iconObj = $null
                $hIconPtr = [IntPtr]::Zero
                $iconPng = Join-Path $St.IconsDir "icon-32.png"
                if (Test-Path -LiteralPath $iconPng) {
                    try {
                        $bmp = New-Object System.Drawing.Bitmap($iconPng)
                        $hIconPtr = $bmp.GetHicon()
                        $iconObj = [System.Drawing.Icon]::FromHandle($hIconPtr)
                        $notify.Icon = $iconObj
                        $bmp.Dispose()
                    } catch {}
                }
                if (-not $notify.Icon) { $notify.Icon = [System.Drawing.SystemIcons]::Application }

                $runRegPath = "HKCU:\Software\Microsoft\Windows\CurrentVersion\Run"
                $runRegName = "OnyxLocalAI"
                $batPath = Join-Path $St.RootDir "Start-Onyx.bat"

                $menu = New-Object System.Windows.Forms.ContextMenuStrip
                $miOpen = $menu.Items.Add("Open Onyx")
                $miOpen.add_Click({ try { Start-Process "http://127.0.0.1:$($St.HttpPort)/" } catch {} })

                $miCopy = $menu.Items.Add("Copy Tailscale URL")
                $miCopy.add_Click({
                    try {
                        $tsUrl = ""
                        $tsCmd = Get-Command tailscale -ErrorAction SilentlyContinue
                        if (-not $tsCmd) {
                            $fbTs = Join-Path $env:ProgramFiles "Tailscale\tailscale.exe"
                            if (Test-Path $fbTs) { $tsCmd = [PSCustomObject]@{ Source = $fbTs } }
                        }
                        if ($tsCmd -and $tsCmd.Source) {
                            $tj = & $tsCmd.Source status --json 2>$null | ConvertFrom-Json
                            if ($tj -and $tj.BackendState -eq "Running" -and $tj.Self -and $tj.Self.DNSName) {
                                $dns = ([string]$tj.Self.DNSName).TrimEnd('.')
                                if ($dns) { $tsUrl = "https://${dns}:$($St.HttpsPort)/" }
                            }
                        }
                        if ($tsUrl) {
                            [System.Windows.Forms.Clipboard]::SetText($tsUrl)
                            $notify.ShowBalloonTip(2200, "Onyx", "Copied Tailscale URL: $tsUrl", [System.Windows.Forms.ToolTipIcon]::Info)
                        } else {
                            $localUrl = "http://127.0.0.1:$($St.HttpPort)/"
                            [System.Windows.Forms.Clipboard]::SetText($localUrl)
                            $notify.ShowBalloonTip(2600, "Onyx", "Tailscale is offline. Copied local URL: $localUrl", [System.Windows.Forms.ToolTipIcon]::Warning)
                        }
                    } catch {}
                })

                $miUnload = $menu.Items.Add("Unload VRAM")
                $miUnload.add_Click({
                    $unloadedAny = $false
                    try {
                        if (Get-Command Stop-LlamaServerProcess -ErrorAction SilentlyContinue) {
                            $stStop = Stop-LlamaServerProcess -State $St
                            if ($stStop -and $stStop.stopped) { $unloadedAny = $true }
                        }
                    } catch {}
                    try {
                        $skipOl = ($St.OllamaDownUntilUtc -and ([DateTime]::UtcNow -lt [DateTime]$St.OllamaDownUntilUtc))
                        if (-not $skipOl) {
                            $olBaseU = if (Get-Command Get-OllamaBaseUrl -ErrorAction SilentlyContinue) { Get-OllamaBaseUrl -State $St } else { "http://127.0.0.1:11434" }
                            $psResp = Invoke-RestMethod -Uri "$olBaseU/api/ps" -TimeoutSec 1 -ErrorAction Stop
                            foreach ($m in @($psResp.models)) {
                                if ($m.name) {
                                    $b = (@{ model = [string]$m.name; keep_alive = 0 } | ConvertTo-Json -Compress)
                                    Invoke-RestMethod -Uri "$olBaseU/api/generate" -Method POST -Body $b -ContentType "application/json" -TimeoutSec 5 -ErrorAction SilentlyContinue | Out-Null
                                    $unloadedAny = $true
                                }
                            }
                        }
                    } catch {}
                    if ($unloadedAny) {
                        $notify.ShowBalloonTip(2000, "Onyx", "GPU VRAM unloaded.", [System.Windows.Forms.ToolTipIcon]::Info)
                    } else {
                        $notify.ShowBalloonTip(2200, "Onyx", "No local models currently loaded in VRAM.", [System.Windows.Forms.ToolTipIcon]::Info)
                    }
                })

                $miStartup = New-Object System.Windows.Forms.ToolStripMenuItem("Start with Windows")
                $miStartup.CheckOnClick = $true
                try {
                    $curRunVal = (Get-ItemProperty -Path $runRegPath -Name $runRegName -ErrorAction SilentlyContinue).$runRegName
                    $miStartup.Checked = (-not [string]::IsNullOrWhiteSpace([string]$curRunVal))
                } catch {}
                $miStartup.add_Click({
                    try {
                        if ($miStartup.Checked -and (Test-Path -LiteralPath $batPath)) {
                            Set-ItemProperty -Path $runRegPath -Name $runRegName -Value "`"$batPath`" --no-browser" -ErrorAction Stop
                            $notify.ShowBalloonTip(2000, "Onyx", "Enabled Start with Windows.", [System.Windows.Forms.ToolTipIcon]::Info)
                        } else {
                            Remove-ItemProperty -Path $runRegPath -Name $runRegName -ErrorAction SilentlyContinue
                            $notify.ShowBalloonTip(2000, "Onyx", "Disabled Start with Windows.", [System.Windows.Forms.ToolTipIcon]::Info)
                        }
                    } catch { $miStartup.Checked = -not $miStartup.Checked }
                })
                [void]$menu.Items.Add($miStartup)

                [void]$menu.Items.Add("-")
                $miRestart = $menu.Items.Add("Restart Server")
                $miRestart.add_Click({
                    try {
                        $St.RestartForUpdate = $true
                        $srvFile = Join-Path $St.BaseDir "serve-ui.ps1"
                        Start-Process -FilePath "powershell.exe" -ArgumentList "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -Command `"Start-Sleep -Milliseconds 900; & '$srvFile' -HttpPort $($St.HttpPort) -HttpsPort $($St.HttpsPort)`"" -WindowStyle Hidden
                        $St.ShutdownRequested = $true
                        $St.ShutdownRequestedAt = [DateTime]::UtcNow
                    } catch {}
                })

                $miQuit = $menu.Items.Add("Quit Onyx")
                $miQuit.add_Click({
                    $St.ShutdownRequested = $true
                    $St.ShutdownRequestedAt = [DateTime]::UtcNow
                })

                $notify.ContextMenuStrip = $menu
                $notify.add_DoubleClick({ try { Start-Process "http://127.0.0.1:$($St.HttpPort)/" } catch {} })
                $notify.Visible = $true

                $ctx = New-Object System.Windows.Forms.ApplicationContext
                $St.TrayContext = [hashtable]::Synchronized(@{ Notify = $notify; Menu = $menu; Ctx = $ctx; Icon = $iconObj; HIcon = $hIconPtr })
                $tickCount = [ref]0
                $timer = New-Object System.Windows.Forms.Timer
                $timer.Interval = 350
                $timer.add_Tick({
                    if ($St.ShutdownRequested) {
                        $timer.Stop()
                        $notify.Visible = $false
                        $notify.Dispose()
                        $menu.Dispose()
                        if ($hIconPtr -ne [IntPtr]::Zero) {
                            try { [void][OnyxTrayIconWin32]::DestroyIcon($hIconPtr) } catch {}
                        }
                        $ctx.ExitThread()
                        return
                    }
                    $tickCount.Value++
                    if (($tickCount.Value % 18) -eq 1) {
                        try {
                            $llamaAlive = $false
                            if ($St.LlamaProc) {
                                try { $llamaAlive = (-not $St.LlamaProc.HasExited) } catch { $llamaAlive = $false }
                            }
                            $primaryB = "ollama"
                            $extHost = ""
                            if ($St.SettingsFile -and (Test-Path -LiteralPath $St.SettingsFile -PathType Leaf)) {
                                try {
                                    $scRaw = ([System.IO.File]::ReadAllText($St.SettingsFile, [System.Text.Encoding]::UTF8) -replace "^\uFEFF", "").Trim()
                                    if ($scRaw) {
                                        $scObj = $scRaw | ConvertFrom-Json
                                        if ($scObj.primaryBackend -in @("ollama", "llama-server", "external-llama")) { $primaryB = [string]$scObj.primaryBackend }
                                        if ($scObj.externalLlama -and $scObj.externalLlama.url) {
                                            $eu = $null
                                            if ([System.Uri]::TryCreate([string]$scObj.externalLlama.url, [System.UriKind]::Absolute, [ref]$eu)) { $extHost = $eu.Authority }
                                        }
                                    }
                                } catch {}
                            }
                            if ($llamaAlive) {
                                $mAlias = if ($St.LlamaActiveModel) { [string]$St.LlamaActiveModel } else { "loaded" }
                                $tip = "Onyx · llama-server: $mAlias"
                            } elseif ($primaryB -eq "external-llama") {
                                $tip = if ($extHost) { "Onyx · External: $extHost" } else { "Onyx · External llama-server" }
                            } elseif ($primaryB -eq "llama-server") {
                                $tip = "Onyx · llama-server (idle)"
                            } else {
                                $olBaseT = if (Get-Command Get-OllamaBaseUrl -ErrorAction SilentlyContinue) { Get-OllamaBaseUrl -State $St } else { "http://127.0.0.1:11434" }
                                $psInfo = Invoke-RestMethod -Uri "$olBaseT/api/ps" -TimeoutSec 1 -ErrorAction Stop
                                $loaded = @($psInfo.models)
                                $isRemT = (Get-Command Test-IsLocalOllamaUrl -ErrorAction SilentlyContinue) -and (-not (Test-IsLocalOllamaUrl -BaseUrl $olBaseT))
                                if ($loaded.Count -gt 0) {
                                    [double]$vramBytes = 0
                                    foreach ($lm in $loaded) { if ($lm.size_vram) { $vramBytes += [double]$lm.size_vram } }
                                    $gbTxt = [Math]::Round($vramBytes / 1GB, 1)
                                    $tip = if ($isRemT) { "Onyx · remote $($loaded.Count) model(s) ($gbTxt GB)" } else { "Onyx · $($loaded.Count) model(s) ($gbTxt GB)" }
                                } else {
                                    $tip = if ($isRemT) { "Onyx · remote idle (:$($St.HttpPort))" } else { "Onyx · idle (:$($St.HttpPort))" }
                                }
                            }
                            if ($tip.Length -gt 62) { $tip = $tip.Substring(0, 62) }
                            $notify.Text = $tip
                        } catch {
                            $notify.Text = "Onyx · backend offline (:$($St.HttpPort))"
                        }
                    }
                })
                $timer.Start()
                [System.Windows.Forms.Application]::Run($ctx)
            } catch {}
        }).AddArgument($SharedState)
        $trayHandle = $trayPs.BeginInvoke()
    } catch { $trayRunspace = $null }
}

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
            $sEntry = $SharedState.ActiveStreams[$sk]
            $sReq = if ($sEntry -is [System.Collections.IDictionary]) { $sEntry["Request"] } else { $sEntry }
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

try {
    if ($SharedState.LlamaJob) {
        try { $SharedState.LlamaJob.TerminateAndDispose() } catch {}
        $SharedState.LlamaJob = $null
    }
    if ($SharedState.LlamaProc) {
        try { if (-not $SharedState.LlamaProc.HasExited) { $SharedState.LlamaProc.Kill() } } catch {}
        try { $SharedState.LlamaProc.Dispose() } catch {}
        $SharedState.LlamaProc = $null
    }
    $pfEnd = Join-Path $dataDir "llama_server.pid"
    if (Test-Path -LiteralPath $pfEnd -PathType Leaf) {
        Remove-Item -LiteralPath $pfEnd -Force -ErrorAction SilentlyContinue
    }
} catch {}

if (-not $SharedState.RestartForUpdate) {
    $shouldStopOllama = ($env:ONYX_STARTED_OLLAMA -eq "1")
    if (-not $shouldStopOllama) {
        try {
            $scQuit = Get-ServerSettings -State $SharedState
            if ($scQuit -and $scQuit.primaryBackend -eq "ollama" -and (Test-IsLocalOllamaUrl -BaseUrl (Get-OllamaBaseUrl -State $SharedState))) {
                $shouldStopOllama = $true
            }
        } catch {}
    }
    if ($shouldStopOllama) {
        try {
            Get-Process -Name "ollama app" -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
            Start-Sleep -Milliseconds 150
            Get-Process -ErrorAction SilentlyContinue | Where-Object {
                ($_.ProcessName -in @("ollama", "ollama app", "ollama_llama_server")) -or
                ($_.Path -and ($_.Path -like "*\Programs\Ollama\*"))
            } | Stop-Process -Force -ErrorAction SilentlyContinue
        } catch {}
    }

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

try {
    if ($SharedState.TrayContext -and $SharedState.TrayContext.Notify) {
        $SharedState.TrayContext.Notify.Visible = $false
        $SharedState.TrayContext.Notify.Dispose()
    }
    if ($SharedState.TrayContext -and $SharedState.TrayContext.HIcon -and $SharedState.TrayContext.HIcon -ne [IntPtr]::Zero) {
        try { [void][OnyxTrayIconWin32]::DestroyIcon($SharedState.TrayContext.HIcon) } catch {}
    }
} catch {}
try { if ($trayRunspace) { $trayRunspace.CloseAsync() } } catch {}
try { $toolPool.BeginClose($null, $null) | Out-Null } catch {}
try { $agentPool.BeginClose($null, $null) | Out-Null } catch {}
try { $pool.BeginClose($null, $null) | Out-Null } catch {}

[Environment]::Exit(0)
