# Onyx — Detached Safe Self-Updater Helper
# Runs from %TEMP% so Onyx's own scripts can be replaced cleanly while preserving webui\data\.
param(
    [Parameter(Mandatory = $true)][int]$OldPid,
    [Parameter(Mandatory = $true)][string]$RootDir,
    [Parameter(Mandatory = $true)][string]$ZipPath,
    [Parameter(Mandatory = $true)][string]$TargetVersion,
    [Parameter(Mandatory = $true)][string]$OldVersion,
    [int]$HttpPort = 8080,
    [int]$HttpsPort = 8443,
    [string]$ExpectedSha256 = "",
    [switch]$NoRestart
)

$ErrorActionPreference = "Stop"
$utf8NoBom = New-Object System.Text.UTF8Encoding($false)
$dataDir = Join-Path $RootDir "webui\data"
$logFile = Join-Path $dataDir "update.log"
$cfgFile = Join-Path $dataDir "update_config.json"
$updatesDir = Join-Path $dataDir "updates"
$backupRoot = Join-Path $dataDir "backup"
$stageDir = Join-Path $updatesDir ("stage_" + [guid]::NewGuid().ToString("N").Substring(0, 8))
$backupDir = Join-Path $backupRoot ("prev_" + ($OldVersion -replace '[^a-zA-Z0-9._-]', '_'))

function Write-UpdateLog([string]$Msg) {
    try {
        if (-not (Test-Path $dataDir)) { New-Item -ItemType Directory -Path $dataDir -Force | Out-Null }
        $line = "{0} | {1}`r`n" -f (Get-Date).ToString("yyyy-MM-dd HH:mm:ss"), $Msg
        [System.IO.File]::AppendAllText($logFile, $line, $utf8NoBom)
    } catch {}
}

function Set-UpdateResult([string]$ResultText, [bool]$RecordApplied = $false, [bool]$SkipOnFailure = $false) {
    try {
        $cfg = @{
            autoUpdate = $false
            checkOnStartup = $true
            lastCheckedUtc = ""
            skippedVersion = ""
            lastResult = ""
            lastUpdatedFrom = ""
            lastUpdatedUtc = ""
        }
        if (Test-Path $cfgFile) {
            $raw = ([System.IO.File]::ReadAllText($cfgFile, [System.Text.Encoding]::UTF8) -replace "^\uFEFF", "").Trim()
            if ($raw) {
                $p = $raw | ConvertFrom-Json
                if ($null -ne $p.autoUpdate) { $cfg.autoUpdate = [bool]$p.autoUpdate }
                if ($null -ne $p.checkOnStartup) { $cfg.checkOnStartup = [bool]$p.checkOnStartup }
                if ($p.lastCheckedUtc) { $cfg.lastCheckedUtc = [string]$p.lastCheckedUtc }
                if ($p.skippedVersion) { $cfg.skippedVersion = [string]$p.skippedVersion }
                if ($p.lastUpdatedFrom) { $cfg.lastUpdatedFrom = [string]$p.lastUpdatedFrom }
                if ($p.lastUpdatedUtc) { $cfg.lastUpdatedUtc = [string]$p.lastUpdatedUtc }
            }
        }
        $cfg.lastResult = $ResultText
        if ($RecordApplied) {
            $cfg.lastUpdatedFrom = $OldVersion
            $cfg.lastUpdatedUtc = [DateTime]::UtcNow.ToString("o")
            if ($cfg.skippedVersion -eq $TargetVersion) { $cfg.skippedVersion = "" }
        } elseif ($SkipOnFailure -and $TargetVersion) {
            # Prevent infinite auto-update retry loops on a failing version; user can still retry manually
            $cfg.skippedVersion = $TargetVersion
        }
        $tmp = "$cfgFile.tmp.$([System.Diagnostics.Process]::GetCurrentProcess().Id)"
        [System.IO.File]::WriteAllText($tmp, ($cfg | ConvertTo-Json -Depth 6 -Compress), $utf8NoBom)
        Move-Item -Path $tmp -Destination $cfgFile -Force
    } catch {}
}

function Copy-OnyxTree([string]$SourceRoot, [string]$DestRoot) {
    $srcFull = [System.IO.Path]::GetFullPath($SourceRoot).TrimEnd('\')
    $dstFull = [System.IO.Path]::GetFullPath($DestRoot).TrimEnd('\')
    Get-ChildItem -Path $srcFull -Recurse -Force | ForEach-Object {
        $rel = $_.FullName.Substring($srcFull.Length).TrimStart('\')
        if (-not $rel) { return }
        # Never overwrite user data or git metadata
        if ($rel -ieq ".git" -or $rel -like ".git\*") { return }
        if ($rel -ieq "webui\data" -or $rel -like "webui\data\*") { return }
        $target = Join-Path $dstFull $rel
        if ($_.PSIsContainer) {
            if (-not (Test-Path $target)) { New-Item -ItemType Directory -Path $target -Force | Out-Null }
        } else {
            $parent = Split-Path -Parent $target
            if ($parent -and -not (Test-Path -LiteralPath $parent)) { New-Item -ItemType Directory -Path $parent -Force | Out-Null }
            Copy-Item -LiteralPath $_.FullName -Destination $target -Force
        }
    }
}

function Start-OnyxServer {
    $serveScript = Join-Path $RootDir "webui\serve-ui.ps1"
    $args = @(
        "-NoProfile", "-ExecutionPolicy", "Bypass", "-WindowStyle", "Hidden",
        "-File", "`"$serveScript`"",
        "-HttpPort", "$HttpPort",
        "-HttpsPort", "$HttpsPort"
    )
    return (Start-Process -FilePath "powershell.exe" -ArgumentList $args -WindowStyle Hidden -PassThru)
}

function Wait-ForHealth([int]$TimeoutSec = 18) {
    $deadline = [DateTime]::UtcNow.AddSeconds($TimeoutSec)
    while ([DateTime]::UtcNow -lt $deadline) {
        Start-Sleep -Milliseconds 500
        try {
            $res = Invoke-RestMethod -Uri "http://127.0.0.1:$HttpPort/api/health" -Method GET -TimeoutSec 2
            if ($res -and $res.ok -eq $true) { return $res }
        } catch {}
    }
    return $null
}

$backupCreated = $false
$launchedProc = $null
try {
    Write-UpdateLog "Updater started: $OldVersion -> $TargetVersion (old PID=$OldPid)"

    # 1. Wait for old Onyx server process to exit (release file locks & mutex)
    $waitEnd = [DateTime]::UtcNow.AddSeconds(15)
    while ([DateTime]::UtcNow -lt $waitEnd) {
        $alive = Get-Process -Id $OldPid -ErrorAction SilentlyContinue
        if (-not $alive) { break }
        Start-Sleep -Milliseconds 250
    }
    if (Get-Process -Id $OldPid -ErrorAction SilentlyContinue) {
        Write-UpdateLog "Old PID $OldPid did not exit within 15s; forcing termination."
        try { Stop-Process -Id $OldPid -Force -ErrorAction SilentlyContinue } catch {}
        Start-Sleep -Milliseconds 450
    }
    Start-Sleep -Milliseconds 350

    # 2. Verify archive exists & optional SHA-256 matches GitHub release digest
    if (-not (Test-Path $ZipPath)) { throw "Update zip not found: $ZipPath" }
    if ($ExpectedSha256) {
        $expClean = ($ExpectedSha256 -replace '^sha256:', '').Trim().ToLowerInvariant()
        $actualHash = (Get-FileHash -Path $ZipPath -Algorithm SHA256).Hash.ToLowerInvariant()
        if ($expClean -and $actualHash -ne $expClean) {
            throw "SHA-256 mismatch (expected $expClean, got $actualHash)"
        }
        Write-UpdateLog "SHA-256 verified OK: $actualHash"
    }

    # 3. Safe zip extraction with zip-slip guard
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    if (Test-Path $stageDir) { Remove-Item -Path $stageDir -Recurse -Force -ErrorAction SilentlyContinue }
    New-Item -ItemType Directory -Path $stageDir -Force | Out-Null
    $stageFull = [System.IO.Path]::GetFullPath($stageDir).TrimEnd('\') + '\'
    $zip = [System.IO.Compression.ZipFile]::OpenRead($ZipPath)
    try {
        foreach ($entry in $zip.Entries) {
            if ([string]::IsNullOrEmpty($entry.Name)) { continue }
            $destPath = [System.IO.Path]::GetFullPath((Join-Path $stageDir $entry.FullName))
            if (-not $destPath.StartsWith($stageFull, [System.StringComparison]::OrdinalIgnoreCase)) {
                throw "Zip-slip entry blocked: $($entry.FullName)"
            }
            $dirP = Split-Path -Parent $destPath
            if ($dirP -and -not (Test-Path $dirP)) { New-Item -ItemType Directory -Path $dirP -Force | Out-Null }
            [System.IO.Compression.ZipFileExtensions]::ExtractToFile($entry, $destPath, $true)
        }
    } finally {
        $zip.Dispose()
    }

    # Resolve package root (supports single wrapper folder such as Onyx-v1.3.0/)
    $pkgRoot = $stageDir
    $topItems = @(Get-ChildItem -Path $stageDir -Force)
    if ($topItems.Count -eq 1 -and $topItems[0].PSIsContainer) {
        $pkgRoot = $topItems[0].FullName
    }
    foreach ($reqFile in @("webui\serve-ui.ps1", "webui\server-lib.ps1", "webui\agent-engine.ps1", "webui\providers.ps1", "webui\docs-rag.ps1", "webui\users.ps1", "webui\extras.ps1", "webui\llama-gguf.ps1", "webui\workspace-intel.ps1", "webui\index.html", "webui\i18n.js")) {
        if (-not (Test-Path (Join-Path $pkgRoot $reqFile))) {
            throw "Package missing required file: $reqFile"
        }
    }
    Write-UpdateLog "Package validated at $pkgRoot"

    # 4. Create rollback backup (keeps only 1 latest backup excluding webui\data and .git)
    if (Test-Path $backupRoot) { Remove-Item -Path $backupRoot -Recurse -Force -ErrorAction SilentlyContinue }
    New-Item -ItemType Directory -Path $backupDir -Force | Out-Null
    Copy-OnyxTree -SourceRoot $RootDir -DestRoot $backupDir
    $backupCreated = $true
    Write-UpdateLog "Backup saved to $backupDir"

    # 5. Apply new version over RootDir (preserving webui\data\ and .git\)
    Copy-OnyxTree -SourceRoot $pkgRoot -DestRoot $RootDir
    Write-UpdateLog "Files copied for v$TargetVersion"

    # 6. Relaunch and verify health check (automatic rollback on failure)
    if (-not $NoRestart) {
        $launchedProc = Start-OnyxServer
        $health = Wait-ForHealth -TimeoutSec 20
        if (-not $health -or ([string]$health.version -ne $TargetVersion)) {
            $gotVer = if ($health) { [string]$health.version } else { "none" }
            throw "Updated server failed health check on port $HttpPort (expected v$TargetVersion, got $gotVer)"
        }
        Write-UpdateLog "Health check passed: version=$($health.version)"
    }

    Set-UpdateResult -ResultText "updated:$TargetVersion" -RecordApplied $true
    Write-UpdateLog "Update completed successfully: $OldVersion -> $TargetVersion"
} catch {
    $errMsg = $_.Exception.Message
    Write-UpdateLog "ERROR: $errMsg"
    # Kill the newly spawned unhealthy server so it releases the single-instance mutex before rollback!
    if ($launchedProc) {
        try {
            if (-not $launchedProc.HasExited) {
                Stop-Process -Id $launchedProc.Id -Force -ErrorAction SilentlyContinue
                Start-Sleep -Milliseconds 450
            }
        } catch {}
    }
    if ($backupCreated -and (Test-Path $backupDir)) {
        try {
            Write-UpdateLog "Rolling back to $OldVersion..."
            Copy-OnyxTree -SourceRoot $backupDir -DestRoot $RootDir
            if (-not $NoRestart) {
                [void](Start-OnyxServer)
                [void](Wait-ForHealth -TimeoutSec 15)
            }
            Set-UpdateResult -ResultText "rolled_back:$errMsg" -RecordApplied $false -SkipOnFailure $true
            Write-UpdateLog "Rollback completed."
        } catch {
            Set-UpdateResult -ResultText "failed:$errMsg" -RecordApplied $false -SkipOnFailure $true
            Write-UpdateLog "Rollback error: $($_.Exception.Message)"
        }
    } else {
        Set-UpdateResult -ResultText "failed:$errMsg" -RecordApplied $false -SkipOnFailure $true
    }
} finally {
    # Clean staging directory and downloaded archive
    if (Test-Path $stageDir) { try { Remove-Item -Path $stageDir -Recurse -Force -ErrorAction SilentlyContinue } catch {} }
    if (Test-Path $ZipPath) { try { Remove-Item -Path $ZipPath -Force -ErrorAction SilentlyContinue } catch {} }
    # Remove self if running from %TEMP% copy
    try {
        if ($PSCommandPath -and $PSCommandPath.StartsWith($env:TEMP, [System.StringComparison]::OrdinalIgnoreCase)) {
            $safeSelf = $PSCommandPath.Replace("'", "''")
            Start-Process -FilePath "powershell.exe" -ArgumentList "-NoProfile","-WindowStyle","Hidden","-Command","Start-Sleep -Seconds 2; Remove-Item -LiteralPath '$safeSelf' -Force -ErrorAction SilentlyContinue" -WindowStyle Hidden | Out-Null
        }
    } catch {}
}
