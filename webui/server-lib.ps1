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

function global:ConvertTo-PlainGraph {
    param($Obj, [int]$Depth = 0)
    if ($null -eq $Obj -or $Depth -gt 24) { return $Obj }
    if ($Obj -is [System.Management.Automation.PSObject] -and $null -ne $Obj.BaseObject -and -not ($Obj.BaseObject -is [System.Management.Automation.PSCustomObject])) {
        $Obj = $Obj.BaseObject
    }
    if ($Obj -is [string] -or $Obj -is [ValueType]) { return $Obj }
    if ($Obj -is [System.Collections.IDictionary]) {
        $ht = @{}
        foreach ($k in $Obj.Keys) { $ht[[string]$k] = ConvertTo-PlainGraph -Obj $Obj[$k] -Depth ($Depth + 1) }
        return $ht
    }
    if ($Obj -is [System.Collections.IEnumerable]) {
        $arr = New-Object System.Collections.ArrayList
        foreach ($el in $Obj) { [void]$arr.Add((ConvertTo-PlainGraph -Obj $el -Depth ($Depth + 1))) }
        return ,($arr.ToArray())
    }
    # Convert PSCustomObject / PSObject cleanly to Hashtable so JavaScriptSerializer never hits circular PSMethod refs!
    if ($Obj.PSObject -and $Obj.PSObject.Properties) {
        $ht = @{}
        foreach ($p in $Obj.PSObject.Properties) {
            if ($p.MemberType -in @("NoteProperty","Property")) {
                $ht[$p.Name] = ConvertTo-PlainGraph -Obj $p.Value -Depth ($Depth + 1)
            }
        }
        return $ht
    }
    return $Obj
}

function global:ConvertTo-JsonLarge {
    param($InputObject)
    Add-Type -AssemblyName System.Web.Extensions -ErrorAction SilentlyContinue
    $plain = ConvertTo-PlainGraph -Obj $InputObject
    try {
        $ser = New-Object System.Web.Script.Serialization.JavaScriptSerializer
        $ser.MaxJsonLength = 67108864
        $ser.RecursionLimit = 100
        return $ser.Serialize($plain)
    } catch {
        return (ConvertTo-Json -InputObject $plain -Depth 24 -Compress)
    }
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
    while ($cur -and $depth -lt 10) {
        if ($cur -is [System.Net.WebException]) { $webEx = $cur; break }
        if ($cur -is [System.AggregateException] -and $cur.InnerExceptions -and $cur.InnerExceptions.Count -gt 0) {
            $cur = $cur.InnerExceptions[0]
        } else {
            $cur = $cur.InnerException
        }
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
                $respStream = $webEx.Response.GetResponseStream()
                if ($respStream) {
                    $errSr = New-Object System.IO.StreamReader($respStream, [System.Text.Encoding]::UTF8)
                    try {
                        $errBody = $errSr.ReadToEnd()
                    } finally {
                        $errSr.Close()
                    }
                    if ($errBody) {
                        try {
                            $ej = $errBody | ConvertFrom-Json
                            if ($ej.error) { $msg = [string]$ej.error } else { $msg = $errBody.Trim() }
                        } catch { $msg = $errBody.Trim() }
                    }
                }
            } catch {} finally {
                try { $webEx.Response.Close() } catch {}
            }
        }
    }
    if ($msg -match '^Exception calling "[^"]+" with "\d+" argument\(s\):\s*"(.*)"$') {
        $msg = $Matches[1]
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
# CRYPTO, REDACTION, RATE LIMITING, PROCESS TREE & DISK HELPERS
# ==============================================================================
function global:Format-StderrText {
    param([string]$ErrText = "")
    if ([string]::IsNullOrWhiteSpace($ErrText)) { return "" }
    $trimmed = $ErrText.Trim()
    if ($trimmed -notmatch '#<\s*CLIXML') { return $trimmed }
    $cleaned = $trimmed -replace '(?m)^#<\s*CLIXML\r?\n?', ''
    $cleaned = [regex]::Replace($cleaned, '(?s)<Objs\b[^>]*powershell/2004/04[^>]*>.*?(?:</Objs>|\z)', {
        param($block)
        $parts = New-Object System.Collections.ArrayList
        foreach ($m in [regex]::Matches($block.Value, '(?s)<S S="Error">(.*?)</S>')) {
            $seg = [System.Net.WebUtility]::HtmlDecode($m.Groups[1].Value)
            $seg = [regex]::Replace($seg, '_x([0-9A-Fa-f]{4})_', {
                param($hm)
                [string][char][Convert]::ToInt32($hm.Groups[1].Value, 16)
            })
            $seg = $seg -replace "`r`n", "`n" -replace "`r", ""
            if ($seg) { [void]$parts.Add($seg) }
        }
        return ($parts -join "")
    })
    return $cleaned.Trim()
}

function global:Get-Sha256Hex {
    param([string]$Text = "")
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        $bytes = [System.Text.Encoding]::UTF8.GetBytes([string]$Text)
        $hash = $sha.ComputeHash($bytes)
        return ([System.BitConverter]::ToString($hash)).Replace("-", "").ToLowerInvariant()
    } finally {
        $sha.Dispose()
    }
}

function global:Test-SecretEqual {
    param([string]$A, [string]$B)
    if ($null -eq $A -or $null -eq $B) { return $false }
    if ($A.Length -eq 0 -or $B.Length -eq 0) { return $false }
    # Compare fixed-length SHA-256 digests in constant time (hides both value and length)
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        $ha = $sha.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($A))
        $hb = $sha.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($B))
        $diff = 0
        for ($i = 0; $i -lt 32; $i++) {
            $diff = $diff -bor ($ha[$i] -bxor $hb[$i])
        }
        return ($diff -eq 0)
    } finally {
        $sha.Dispose()
    }
}

function global:Redact-SensitiveText {
    param($State, [string]$Text = "", [bool]$IsAuditLog = $true)
    if ([string]::IsNullOrEmpty($Text)) { return "" }
    $out = $Text
    # Scrub URL userinfo (http://user:pass@host)
    $out = [regex]::Replace($out, '(?i)(https?://)[^/@\s]+:[^/@\s]+@', '$1[REDACTED]@')
    # Scrub Bearer tokens & well-known API key prefixes / session cookies / PEM private keys
    $out = [regex]::Replace($out, '(?i)(Bearer\s+)[A-Za-z0-9._~+/=-]{8,}', '$1[REDACTED]')
    $out = [regex]::Replace($out, '(?i)(onyx_session\s*=\s*)[a-f0-9]{16,}', '$1[REDACTED]')
    $out = [regex]::Replace($out, '(?s)-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----[\s\S]*?-----END [A-Z0-9 ]*PRIVATE KEY-----', '[REDACTED_PRIVATE_KEY]')
    $out = [regex]::Replace($out, '\b(?:sk-[A-Za-z0-9_-]{20,}|ghp_[A-Za-z0-9]{20,}|github_pat_[A-Za-z0-9_]{20,}|AKIA[0-9A-Z]{16})\b', '[REDACTED_KEY]')
    # Scrub common key=value / key:value secrets
    $out = [regex]::Replace($out, '(?i)((?:api[_-]?key|access[_-]?token|auth[_-]?token|token|password|passwd|secret|x-studio-pin)\s*[:=]\s*["'']?)[^\s"'',;&|]+', '$1[REDACTED]')
    # Scrub known Admin / Guest PINs safely using cached values under lock (without corrupting normal ports/paths like rtx3080!)
    try {
        $pinsToScrub = @()
        if ($State) {
            if ($State.CachedAdminPin) { $pinsToScrub += [string]$State.CachedAdminPin }
            elseif ($State.PinFile) { $pinsToScrub += (Get-StudioPin -State $State) }
            if ($State.CachedGuestPin) { $pinsToScrub += [string]$State.CachedGuestPin }
            elseif ($State.GuestConfigFile) { $gc = Get-GuestConfig -State $State; if ($gc.pin) { $pinsToScrub += [string]$gc.pin } }
        }
        foreach ($pn in ($pinsToScrub | Where-Object { $_ -and $_.Length -ge 4 } | Select-Object -Unique)) {
            $escPin = [regex]::Escape($pn)
            if ($IsAuditLog) {
                $out = [regex]::Replace($out, "(?<![A-Za-z0-9_\\/-])$escPin(?![A-Za-z0-9_\\/-])", "[REDACTED_PIN]")
            } elseif ($pn.Length -ge 6) {
                $out = [regex]::Replace($out, "(?<![A-Za-z0-9_\\/-])$escPin(?![A-Za-z0-9_\\/-])", "[REDACTED_PIN]")
            } else {
                # For short 4-5 char PINs inside tool output, only redact in auth/pin contexts so paths & years stay intact
                $out = [regex]::Replace($out, "(?i)((?:pin|pass(?:word)?|secret|bearer|token|auth)[\s:=`"']{1,6})$escPin\b", '${1}[REDACTED_PIN]')
            }
        }
    } catch {}
    return $out
}

function global:Test-RateLimit {
    param($State, [string]$BucketName, [string]$Key, [int]$Limit = 20, [int]$WindowSec = 60)
    if (-not $State -or -not $State.RateLock) { return 0 }
    [System.Threading.Monitor]::Enter($State.RateLock)
    try {
        $now = [DateTime]::UtcNow
        $nowSec = [int64][Math]::Floor(($now - [DateTime]::new(1970, 1, 1, 0, 0, 0, [DateTimeKind]::Utc)).TotalSeconds)
        $cutoff = $nowSec - $WindowSec
        $fullKey = "${BucketName}:${Key}"
        if (-not $State.RateBuckets.ContainsKey($fullKey)) {
            $State.RateBuckets[$fullKey] = New-Object System.Collections.Generic.List[int64]
        }
        $list = $State.RateBuckets[$fullKey]
        while ($list.Count -gt 0 -and $list[0] -le $cutoff) { $list.RemoveAt(0) }
        if ($list.Count -ge $Limit) {
            $retryAfter = [int][Math]::Max(1, ($list[0] + $WindowSec) - $nowSec)
            return $retryAfter
        }
        $list.Add($nowSec)
        if ($State.RateBuckets.Count -gt 512) {
            $stale = @()
            foreach ($rk in $State.RateBuckets.Keys) {
                $rl = $State.RateBuckets[$rk]
                while ($rl.Count -gt 0 -and $rl[0] -le $cutoff) { $rl.RemoveAt(0) }
                if ($rl.Count -eq 0) { $stale += $rk }
            }
            foreach ($sk in $stale) { $State.RateBuckets.Remove($sk) | Out-Null }
        }
        return 0
    } finally {
        [System.Threading.Monitor]::Exit($State.RateLock)
    }
}

function global:Stop-ProcessTree {
    param($Process)
    if (-not $Process) { return }
    try {
        $procId = $Process.Id
        if ($procId -gt 0) {
            $psi = New-Object System.Diagnostics.ProcessStartInfo
            $psi.FileName = "taskkill.exe"
            $psi.Arguments = "/PID $procId /T /F"
            $psi.CreateNoWindow = $true
            $psi.UseShellExecute = $false
            $psi.RedirectStandardOutput = $true
            $psi.RedirectStandardError = $true
            $tk = $null
            try {
                $tk = [System.Diagnostics.Process]::Start($psi)
                [void]$tk.StandardOutput.ReadToEndAsync()
                [void]$tk.StandardError.ReadToEndAsync()
                [void]$tk.WaitForExit(4000)
            } finally {
                if ($tk) { try { $tk.Dispose() } catch {} }
            }
        }
    } catch {}
    try { if (-not $Process.HasExited) { $Process.Kill() } } catch {}
}

function global:Get-OllamaModelsDir {
    if ($env:OLLAMA_MODELS -and (Test-Path $env:OLLAMA_MODELS)) { return $env:OLLAMA_MODELS }
    $def = Join-Path $env:USERPROFILE ".ollama\models"
    if ($def -and (Test-Path $def)) { return $def }
    return $env:SystemDrive + "\"
}

function global:Get-FreeDiskGbForPath {
    param([string]$TargetPath)
    try {
        $root = [System.IO.Path]::GetPathRoot($TargetPath)
        if (-not $root) { return -1 }
        $di = New-Object System.IO.DriveInfo($root)
        if ($di.IsReady) {
            return [Math]::Round(($di.AvailableFreeSpace / 1GB), 1)
        }
    } catch {}
    return -1
}

function global:Register-ActiveChatStream {
    param($State, [string]$RequestId, $HttpRequest, [string]$OwnerScope = "admin")
    if ([string]::IsNullOrWhiteSpace($RequestId) -or -not $State.StreamLock) { return $true }
    $cleanId = $RequestId.Trim()
    [System.Threading.Monitor]::Enter($State.StreamLock)
    try {
        $now = [DateTime]::UtcNow
        $expired = @()
        foreach ($tk in $State.CancelTombstones.Keys) {
            if (($now - $State.CancelTombstones[$tk]).TotalSeconds -gt 30) { $expired += $tk }
        }
        foreach ($ek in $expired) { $State.CancelTombstones.Remove($ek) | Out-Null }
        if ($State.CancelTombstones.Count -gt 512) { $State.CancelTombstones.Clear() }

        if ($State.CancelTombstones.ContainsKey($cleanId)) {
            $State.CancelTombstones.Remove($cleanId) | Out-Null
            try { if ($HttpRequest) { $HttpRequest.Abort() } } catch {}
            return $false
        }
        $State.ActiveStreams[$cleanId] = @{ Request = $HttpRequest; Owner = $OwnerScope }
        return $true
    } finally {
        [System.Threading.Monitor]::Exit($State.StreamLock)
    }
}

function global:Unregister-ActiveChatStream {
    param($State, [string]$RequestId)
    if ([string]::IsNullOrWhiteSpace($RequestId) -or -not $State.StreamLock) { return }
    [System.Threading.Monitor]::Enter($State.StreamLock)
    try {
        if ($State.ActiveStreams.ContainsKey($RequestId.Trim())) {
            $State.ActiveStreams.Remove($RequestId.Trim()) | Out-Null
        }
    } finally {
        [System.Threading.Monitor]::Exit($State.StreamLock)
    }
}

function global:Request-CancelChatStream {
    param($State, [string]$RequestId, [string]$CallerScope = "admin")
    if ([string]::IsNullOrWhiteSpace($RequestId) -or -not $State.StreamLock) { return $false }
    $cleanId = $RequestId.Trim()
    $reqToAbort = $null
    $recordedTombstone = $false
    [System.Threading.Monitor]::Enter($State.StreamLock)
    try {
        if ($State.ActiveStreams.ContainsKey($cleanId)) {
            $entry = $State.ActiveStreams[$cleanId]
            $owner = if ($entry -is [System.Collections.IDictionary]) { [string]$entry.Owner } else { "admin" }
            if ($CallerScope -eq "admin" -or $owner -eq $CallerScope) {
                $reqToAbort = if ($entry -is [System.Collections.IDictionary]) { $entry.Request } else { $entry }
                $State.ActiveStreams.Remove($cleanId) | Out-Null
            } else {
                return $false
            }
        } else {
            if ($State.CancelTombstones.Count -lt 512) {
                $State.CancelTombstones[$cleanId] = [DateTime]::UtcNow
                $recordedTombstone = $true
            }
        }
    } finally {
        [System.Threading.Monitor]::Exit($State.StreamLock)
    }
    if ($reqToAbort) {
        try { $reqToAbort.Abort() } catch {}
        return $true
    }
    return $recordedTombstone
}

function global:Record-ModelLoadOutcome {
    param($State, [string]$ModelName, [string]$Status, [string]$ErrorText = "")
    if (-not $State -or -not $State.LoadOutcomeLock -or [string]::IsNullOrWhiteSpace($ModelName)) { return }
    $boundedErr = if ($ErrorText -and $ErrorText.Length -gt 1024) { $ErrorText.Substring(0, 1024) } else { [string]$ErrorText }
    [System.Threading.Monitor]::Enter($State.LoadOutcomeLock)
    try {
        $State.ModelLoadOutcomes[$ModelName] = @{
            model = $ModelName
            status = $Status
            error = $boundedErr
            at = [DateTime]::UtcNow.ToString("o")
        }
    } finally {
        [System.Threading.Monitor]::Exit($State.LoadOutcomeLock)
    }
}

function global:Get-ModelLoadOutcomeMap {
    param($State)
    if (-not $State -or -not $State.LoadOutcomeLock) { return @{} }
    [System.Threading.Monitor]::Enter($State.LoadOutcomeLock)
    try {
        $copy = @{}
        foreach ($k in $State.ModelLoadOutcomes.Keys) { $copy[$k] = $State.ModelLoadOutcomes[$k] }
        return $copy
    } finally {
        [System.Threading.Monitor]::Exit($State.LoadOutcomeLock)
    }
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
        $State.CachedAdminPin = $clean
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
        $State.CachedAdminPin = $clean
    } finally {
        [System.Threading.Monitor]::Exit($State.PinLock)
    }
}

function global:Get-GuestConfig {
    param($State)
    $def = @{ enabled = $false; pin = ""; allowUncensored = $false; allowWebSearch = $false; allowCloudModels = $false }
    if (-not $State.GuestConfigFile -or -not (Test-Path $State.GuestConfigFile)) { return $def }
    [System.Threading.Monitor]::Enter($State.GuestLock)
    try {
        $raw = [System.IO.File]::ReadAllText($State.GuestConfigFile, [System.Text.Encoding]::UTF8)
        $clean = ($raw -replace "^\uFEFF", "").Trim()
        if ([string]::IsNullOrWhiteSpace($clean)) { $State.CachedGuestPin = ""; return $def }
        $p = $clean | ConvertFrom-Json
        $pinStr = if ($p.pin) { ([string]$p.pin).Trim() } else { "" }
        $State.CachedGuestPin = $pinStr
        $isEnabled = [bool]$p.enabled -and ($pinStr.Length -ge 4)
        return @{
            enabled = $isEnabled
            pin = $pinStr
            allowUncensored = [bool]$p.allowUncensored
            allowWebSearch = [bool]$p.allowWebSearch
            allowCloudModels = [bool]$p.allowCloudModels
        }
    } catch {
        return $def
    } finally {
        [System.Threading.Monitor]::Exit($State.GuestLock)
    }
}

function global:Set-GuestConfig {
    param($State, [bool]$Enabled, [string]$Pin, [bool]$AllowUncensored, [bool]$AllowWebSearch, [bool]$AllowCloudModels = $false)
    $cleanPin = if ($Pin) { ($Pin -replace "^\uFEFF", "").Trim() } else { "" }
    $obj = @{
        enabled = ($Enabled -and $cleanPin.Length -ge 4)
        pin = $cleanPin
        allowUncensored = $AllowUncensored
        allowWebSearch = $AllowWebSearch
        allowCloudModels = $AllowCloudModels
    }
    $json = ConvertTo-JsonLarge -InputObject $obj
    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    [System.Threading.Monitor]::Enter($State.GuestLock)
    try {
        [System.IO.File]::WriteAllText($State.GuestConfigFile, $json, $utf8NoBom)
        $State.CachedGuestPin = $cleanPin
    } finally {
        [System.Threading.Monitor]::Exit($State.GuestLock)
    }
    return $obj
}

function global:Save-SessionsLockedInternal {
    param($State)
    if (-not $State.SessionsFile) { return }
    try {
        $out = @{}
        $now = [DateTime]::UtcNow
        foreach ($k in $State.Sessions.Keys) {
            $s = $State.Sessions[$k]
            if ($s.Expires -gt $now) {
                $rec = @{
                    Ip = [string]$s.Ip
                    Role = if ($s.Role) { [string]$s.Role } else { "admin" }
                    ExpiresUtc = $s.Expires.ToUniversalTime().ToString("o")
                }
                if ($s.UserId) { $rec.UserId = [string]$s.UserId }
                if ($s.Username) { $rec.Username = [string]$s.Username }
                if ($s.Permissions) { $rec.Permissions = $s.Permissions }
                $out[$k] = $rec
            }
        }
        $json = ConvertTo-JsonLarge -InputObject $out
        $tmp = "$($State.SessionsFile).tmp.$([System.Threading.Thread]::CurrentThread.ManagedThreadId)"
        [System.IO.File]::WriteAllText($tmp, $json, (New-Object System.Text.UTF8Encoding($false)))
        Move-Item -Path $tmp -Destination $State.SessionsFile -Force
    } catch {}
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
        Save-SessionsLockedInternal -State $State
    } finally {
        [System.Threading.Monitor]::Exit($State.AuthLock)
    }
}

function global:Revoke-AdminSessions {
    param($State, [string]$ExceptToken = "")
    $exceptHash = if ([string]::IsNullOrWhiteSpace($ExceptToken)) { "" } else { Get-Sha256Hex -Text $ExceptToken }
    [System.Threading.Monitor]::Enter($State.AuthLock)
    try {
        $toRemove = @()
        foreach ($k in $State.Sessions.Keys) {
            if ($State.Sessions[$k].Role -eq "admin" -and $k -ne $exceptHash) { $toRemove += $k }
        }
        foreach ($k in $toRemove) { $State.Sessions.Remove($k) | Out-Null }
        Save-SessionsLockedInternal -State $State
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
        $safeTarget = Redact-SensitiveText -State $State -Text ($Target -replace "`r|`n", " ")
        if ($safeTarget.Length -gt 240) { $safeTarget = $safeTarget.Substring(0, 240) + "..." }
        $line = "$ts | IP=$RemoteIp | ACTION=$Action | OK=$Ok | TARGET=$safeTarget`r`n"
        [System.Threading.Monitor]::Enter($State.LogLock)
        try {
            # Rotate audit log at 2 MB so disk usage stays bounded
            if ($State.AuditLogFile -and (Test-Path $State.AuditLogFile)) {
                $fi = Get-Item -Path $State.AuditLogFile -ErrorAction SilentlyContinue
                if ($fi -and $fi.Length -ge 2097152) {
                    $rotPath = "$($State.AuditLogFile).1"
                    Move-Item -Path $State.AuditLogFile -Destination $rotPath -Force -ErrorAction SilentlyContinue
                }
            }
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
    param($State, [string]$RemoteIp, [string]$Role = "admin", [string]$UserId = "", [string]$Username = "", $Permissions = $null)
    $bytes = New-Object byte[] 32
    $rng = [System.Security.Cryptography.RNGCryptoServiceProvider]::new()
    $rng.GetBytes($bytes)
    $rng.Dispose()
    $token = ([System.BitConverter]::ToString($bytes)).Replace("-", "").ToLowerInvariant()
    $tokenHash = Get-Sha256Hex -Text $token
    $normRole = if ($Role -in @("admin", "member", "guest")) { $Role } else { "admin" }

    [System.Threading.Monitor]::Enter($State.AuthLock)
    try {
        $now = [DateTime]::UtcNow
        $expired = @()
        foreach ($k in $State.Sessions.Keys) {
            if ($State.Sessions[$k].Expires -lt $now) { $expired += $k }
        }
        foreach ($k in $expired) { $State.Sessions.Remove($k) | Out-Null }
        $State.Sessions[$tokenHash] = @{
            Ip = $RemoteIp
            Role = $normRole
            UserId = $UserId
            Username = $Username
            Permissions = $Permissions
            Created = $now
            Expires = if ($normRole -eq "guest") { $now.AddHours(24) } else { $now.AddDays(7) }
        }
        Save-SessionsLockedInternal -State $State
    } finally {
        [System.Threading.Monitor]::Exit($State.AuthLock)
    }
    return $token
}

function global:Get-StudioSession {
    param($State, [string]$Token)
    if ([string]::IsNullOrWhiteSpace($Token)) { return @{ Valid = $false; Role = ""; UserId = ""; Username = ""; Permissions = $null } }
    $tokenHash = Get-Sha256Hex -Text $Token
    [System.Threading.Monitor]::Enter($State.AuthLock)
    try {
        if ($State.Sessions.ContainsKey($tokenHash)) {
            $s = $State.Sessions[$tokenHash]
            if ($s.Expires -gt [DateTime]::UtcNow) {
                $r = if ($s.Role) { [string]$s.Role } else { "admin" }
                return @{
                    Valid = $true; Role = $r
                    UserId = if ($s.UserId) { [string]$s.UserId } else { "" }
                    Username = if ($s.Username) { [string]$s.Username } else { "" }
                    Permissions = $s.Permissions
                }
            }
            $State.Sessions.Remove($tokenHash) | Out-Null
            Save-SessionsLockedInternal -State $State
        }
        return @{ Valid = $false; Role = ""; UserId = ""; Username = ""; Permissions = $null }
    } finally {
        [System.Threading.Monitor]::Exit($State.AuthLock)
    }
}

function global:Remove-StudioSession {
    param($State, [string]$Token)
    if ([string]::IsNullOrWhiteSpace($Token)) { return }
    $tokenHash = Get-Sha256Hex -Text $Token
    [System.Threading.Monitor]::Enter($State.AuthLock)
    try {
        if ($State.Sessions.ContainsKey($tokenHash)) {
            $State.Sessions.Remove($tokenHash) | Out-Null
            Save-SessionsLockedInternal -State $State
        }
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

function global:Test-IsBillableCloudModelId {
    param([string]$ModelId)
    if (-not $ModelId) { return $false }
    if ($ModelId -match '^provider:([^:]+):') {
        $pidCheck = $Matches[1]
        if ($pidCheck -in @("local-llama-server", "external-llama-server")) { return $false }
        return $true
    }
    return $false
}

function global:Get-DefaultRuntimeOpts {
    return @{
        numGpu = -1
        numThread = 0
        keepAlive = "5m"
        topP = $null
        topK = $null
        repeatPenalty = $null
        minP = $null
        dryMultiplier = $null
        seed = $null
        ollamaFlashAttn = $true
        ollamaKvCacheType = "q8_0"
    }
}

function global:ConvertTo-SanitizedRuntimeOpts {
    param($RawOpts, $BaseOpts = $null)
    $out = if ($BaseOpts) { $BaseOpts.Clone() } else { Get-DefaultRuntimeOpts }
    if (-not $RawOpts) { return $out }
    $readProp = {
        param($Obj, [string]$Name)
        if ($Obj -is [System.Collections.IDictionary]) {
            if ($Obj.ContainsKey($Name)) { return @{ Has = $true; Val = $Obj[$Name] } }
        } elseif ($Obj.PSObject -and $Obj.PSObject.Properties[$Name]) {
            return @{ Has = $true; Val = $Obj.PSObject.Properties[$Name].Value }
        }
        return @{ Has = $false; Val = $null }
    }
    $r = & $readProp $RawOpts "numGpu"
    if ($r.Has) { try { $out.numGpu = [Math]::Max(-1, [Math]::Min(256, [int]$r.Val)) } catch {} }
    $r = & $readProp $RawOpts "numThread"
    if ($r.Has) { try { $out.numThread = [Math]::Max(0, [Math]::Min(128, [int]$r.Val)) } catch {} }
    $r = & $readProp $RawOpts "keepAlive"
    if ($r.Has -and ([string]$r.Val -in @("0", "5m", "15m", "1h", "-1"))) { $out.keepAlive = [string]$r.Val }
    $r = & $readProp $RawOpts "topP"
    if ($r.Has) {
        if ($null -eq $r.Val -or [string]$r.Val -eq "") { $out.topP = $null }
        else { try { $out.topP = [Math]::Round([Math]::Max(0.05, [Math]::Min(1.0, [double]$r.Val)), 2) } catch {} }
    }
    $r = & $readProp $RawOpts "topK"
    if ($r.Has) {
        if ($null -eq $r.Val -or [string]$r.Val -eq "") { $out.topK = $null }
        else { try { $out.topK = [Math]::Max(1, [Math]::Min(200, [int]$r.Val)) } catch {} }
    }
    $r = & $readProp $RawOpts "repeatPenalty"
    if ($r.Has) {
        if ($null -eq $r.Val -or [string]$r.Val -eq "") { $out.repeatPenalty = $null }
        else { try { $out.repeatPenalty = [Math]::Round([Math]::Max(0.8, [Math]::Min(2.0, [double]$r.Val)), 2) } catch {} }
    }
    $r = & $readProp $RawOpts "minP"
    if ($r.Has) {
        if ($null -eq $r.Val -or [string]$r.Val -eq "") { $out.minP = $null }
        else { try { $out.minP = [Math]::Round([Math]::Max(0.0, [Math]::Min(0.5, [double]$r.Val)), 3) } catch {} }
    }
    $r = & $readProp $RawOpts "dryMultiplier"
    if ($r.Has) {
        if ($null -eq $r.Val -or [string]$r.Val -eq "") { $out.dryMultiplier = $null }
        else { try { $out.dryMultiplier = [Math]::Round([Math]::Max(0.0, [Math]::Min(2.0, [double]$r.Val)), 2) } catch {} }
    }
    $r = & $readProp $RawOpts "seed"
    if ($r.Has) {
        if ($null -eq $r.Val -or [string]$r.Val -eq "") { $out.seed = $null }
        else { try { $sv = [int]$r.Val; $out.seed = if ($sv -ge 0) { $sv } else { $null } } catch {} }
    }
    $r = & $readProp $RawOpts "ollamaFlashAttn"
    if ($r.Has) { $out.ollamaFlashAttn = [bool]$r.Val }
    $r = & $readProp $RawOpts "ollamaKvCacheType"
    if ($r.Has -and ([string]$r.Val -in @("f16", "q8_0", "q4_0"))) { $out.ollamaKvCacheType = [string]$r.Val }
    return $out
}

function global:Normalize-OllamaBaseUrl {
    param([string]$RawUrl)
    $u = ([string]$RawUrl).Trim()
    if (-not $u) { return "" }
    if ($u -notmatch '^[a-zA-Z][a-zA-Z0-9+.-]*://') { $u = "http://$u" }
    $u = $u.TrimEnd('/')
    $u = $u -replace '/(?:api|v1)$', ''
    $u = $u.TrimEnd('/')
    $parsed = $null
    if (-not [System.Uri]::TryCreate($u, [System.UriKind]::Absolute, [ref]$parsed)) { return $null }
    if ($parsed.Scheme -notin @("http", "https")) { return $null }
    if (-not $parsed.Host) { return $null }
    return $u
}

function global:Get-OllamaBaseUrl {
    param($State = $null)
    if ($State -and $State.SettingsFile -and (Test-Path -LiteralPath $State.SettingsFile)) {
        try {
            $srvCfgO = Get-ServerSettings -State $State
            if ($srvCfgO -and $srvCfgO.ollamaUrl) {
                $normS = Normalize-OllamaBaseUrl -RawUrl ([string]$srvCfgO.ollamaUrl)
                if ($normS) { return $normS }
            }
        } catch {}
    }
    if (-not [string]::IsNullOrWhiteSpace($env:ONYX_OLLAMA_URL)) {
        $normE = Normalize-OllamaBaseUrl -RawUrl $env:ONYX_OLLAMA_URL
        if ($normE) { return $normE }
    }
    if (-not [string]::IsNullOrWhiteSpace($env:OLLAMA_HOST)) {
        $oh = $env:OLLAMA_HOST.Trim() -replace '^0\.0\.0\.0(:|$)', '127.0.0.1$1'
        $normH = Normalize-OllamaBaseUrl -RawUrl $oh
        if ($normH) { return $normH }
    }
    return "http://127.0.0.1:11434"
}

function global:Test-IsLocalOllamaUrl {
    param([string]$BaseUrl)
    $norm = Normalize-OllamaBaseUrl -RawUrl $BaseUrl
    if (-not $norm) { return $true }
    $parsed = $null
    if (-not [System.Uri]::TryCreate($norm, [System.UriKind]::Absolute, [ref]$parsed)) { return $true }
    $h = $parsed.Host.ToLowerInvariant()
    return ($h -in @("127.0.0.1", "localhost", "::1", "0.0.0.0"))
}

function global:Test-IsOllamaInstalledLocal {
    $cmd = Get-Command ollama -ErrorAction SilentlyContinue
    if ($cmd -and $cmd.Source -and (Test-Path -LiteralPath $cmd.Source -PathType Leaf)) { return $true }
    foreach ($c in @(
        (Join-Path $env:LOCALAPPDATA "Programs\Ollama\ollama.exe"),
        (Join-Path $env:ProgramFiles "Ollama\ollama.exe"),
        (Join-Path ${env:ProgramFiles(x86)} "Ollama\ollama.exe")
    )) {
        if ($c -and (Test-Path -LiteralPath $c -PathType Leaf)) { return $true }
    }
    return $false
}

function global:Normalize-ExternalLlamaUrl {
    param([string]$RawUrl)
    if ([string]::IsNullOrWhiteSpace($RawUrl)) { return $null }
    $u = $RawUrl.Trim()
    if ($u -notmatch '^https?://') { $u = "http://$u" }
    $u = $u.TrimEnd('/')
    # Strip trailing /v1 so we store clean root URL and append /v1 consistently
    $root = ($u -replace '/v1$', '').TrimEnd('/')
    $parsed = $null
    if (-not [System.Uri]::TryCreate($root, [System.UriKind]::Absolute, [ref]$parsed)) { return $null }
    if ($parsed.Scheme -notin @("http", "https") -or -not $parsed.Host) { return $null }
    return @{ rootUrl = $root; apiBaseUrl = "$root/v1" }
}

function global:Test-ExternalLlamaServer {
    param([string]$Url, [string]$ApiKey = "", [int]$TimeoutMs = 3500)
    $norm = Normalize-ExternalLlamaUrl -RawUrl $Url
    if (-not $norm) { return @{ ok = $false; latencyMs = 0; models = @(); detectedCtx = 0; endpoint = ""; error = "Invalid URL. Use http://host:port or https://host." } }
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $models = New-Object System.Collections.ArrayList
    $detectedCtx = 0
    $req = $null; $resp = $null; $sr = $null
    try {
        $req = [System.Net.HttpWebRequest]::Create("$($norm.apiBaseUrl)/models")
        $req.Method = "GET"
        $req.Timeout = $TimeoutMs
        $req.ReadWriteTimeout = $TimeoutMs
        $req.Accept = "application/json"
        if ($ApiKey) { $req.Headers.Add("Authorization", "Bearer $ApiKey") }
        $resp = $req.GetResponse()
        $sr = New-Object System.IO.StreamReader($resp.GetResponseStream(), [System.Text.Encoding]::UTF8)
        $data = ConvertFrom-JsonLarge -JsonText ($sr.ReadToEnd())
        $arr = @()
        if ($data -is [System.Collections.IDictionary] -and $data.ContainsKey("data")) { $arr = @($data["data"]) }
        elseif ($data -is [System.Collections.IDictionary] -and $data.ContainsKey("models")) { $arr = @($data["models"]) }
        $seen = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
        foreach ($m in $arr) {
            $mid = ""
            if ($m -is [System.Collections.IDictionary]) {
                if ($m["id"]) { $mid = ([string]$m["id"]).Trim() }
                elseif ($m["name"]) { $mid = ([string]$m["name"]).Trim() }
            } elseif ($m -is [string]) { $mid = $m.Trim() }
            if ($mid -and $seen.Add($mid)) { [void]$models.Add($mid) }
            if ($models.Count -ge 100) { break }
        }
        $sw.Stop()
    } catch {
        $sw.Stop()
        $ei = Get-WebExceptionDetails -Exception $_.Exception
        return @{ ok = $false; latencyMs = [int]$sw.ElapsedMilliseconds; models = @(); detectedCtx = 0; endpoint = $norm.apiBaseUrl; error = $ei.Message }
    } finally {
        if ($sr) { try { $sr.Close() } catch {} }
        if ($resp) { try { $resp.Close() } catch {} }
    }
    # Best-effort /props context detection for llama-server / llama-swap backends
    try {
        $pReq = [System.Net.HttpWebRequest]::Create("$($norm.rootUrl)/props")
        $pReq.Method = "GET"; $pReq.Timeout = 1500; $pReq.ReadWriteTimeout = 1500
        if ($ApiKey) { $pReq.Headers.Add("Authorization", "Bearer $ApiKey") }
        $pResp = $pReq.GetResponse()
        $pSr = New-Object System.IO.StreamReader($pResp.GetResponseStream(), [System.Text.Encoding]::UTF8)
        $pObj = ConvertFrom-JsonLarge -JsonText ($pSr.ReadToEnd())
        $pSr.Close(); $pResp.Close()
        if ($pObj -is [System.Collections.IDictionary] -and $pObj["default_generation_settings"] -is [System.Collections.IDictionary] -and $pObj["default_generation_settings"]["n_ctx"]) {
            $detectedCtx = [int]$pObj["default_generation_settings"]["n_ctx"]
        }
    } catch {}
    return @{
        ok          = $true
        latencyMs   = [int]$sw.ElapsedMilliseconds
        models      = [string[]]@($models.ToArray())
        detectedCtx = $detectedCtx
        endpoint    = $norm.apiBaseUrl
        rootUrl     = $norm.rootUrl
        error       = ""
    }
}

function global:Get-ExternalLlamaModelsCached {
    param($State, [string]$BaseUrl = "", [bool]$ForceRefresh = $false)
    $sc = Get-ServerSettings -State $State
    $ext = $sc.externalLlama
    $targetUrl = if ($BaseUrl) { $BaseUrl } elseif ($ext -and $ext.url) { [string]$ext.url } else { "" }
    if (-not $targetUrl) { return @{ ok = $false; models = @(); detectedCtx = 0 } }
    $apiKey = if ($ext -and $ext.apiKey) { [string]$ext.apiKey } else { "" }
    $cache = $State.ExternalLlamaCache
    if ($cache -and (-not $ForceRefresh)) {
        $cUrl = [string]$cache["url"]
        $cTs = $cache["ts"]
        if ($cUrl -eq $targetUrl -and $cTs -is [DateTime] -and (([DateTime]::UtcNow - $cTs).TotalSeconds -lt 15)) {
            return @{ ok = [bool]$cache["ok"]; models = @($cache["models"]); detectedCtx = [int]$cache["detectedCtx"]; latencyMs = [int]$cache["latencyMs"] }
        }
    }
    $res = Test-ExternalLlamaServer -Url $targetUrl -ApiKey $apiKey -TimeoutMs 2000
    if ($cache) {
        $cache["url"] = $targetUrl
        $cache["ts"] = [DateTime]::UtcNow
        $cache["ok"] = [bool]$res.ok
        $cache["models"] = [string[]]@($res.models)
        $cache["detectedCtx"] = [int]$res.detectedCtx
        $cache["latencyMs"] = [int]$res.latencyMs
    }
    return $res
}

function global:Sync-ExternalLlamaProvider {
    param($State)
    if (-not (Get-Command Get-ProvidersConfig -ErrorAction SilentlyContinue)) { return }
    try {
        $sc = Get-ServerSettings -State $State
        $ext = $sc.externalLlama
        $list = @(Get-ProvidersConfig -State $State -MaskSecrets $false)
        $out = New-Object System.Collections.ArrayList
        foreach ($p in $list) {
            if ([string]$p.id -ne "external-llama-server") { [void]$out.Add($p) }
        }
        $norm = if ($ext -and $ext.url) { Normalize-ExternalLlamaUrl -RawUrl ([string]$ext.url) } else { $null }
        if ($norm) {
            $extName = if ($ext.name) { ([string]$ext.name).Trim() } else { "External llama-server" }
            $cached = Get-ExternalLlamaModelsCached -State $State -BaseUrl $norm.rootUrl -ForceRefresh $true
            $extModels = if ($cached -and $cached.models -and @($cached.models).Count -gt 0) { [object[]]@($cached.models) } else { [object[]]@() }
            [void]$out.Add(@{
                id = "external-llama-server"
                name = $extName
                kind = "openai"
                baseUrl = $norm.apiBaseUrl
                enabled = $true
                timeoutSec = 180
                apiKey = if ($ext.apiKey) { [string]$ext.apiKey } else { "" }
                headers = @{}
                models = $extModels
            })
        }
        [void](Save-ProvidersConfig -State $State -Providers ([object[]]@($out.ToArray())))
    } catch {}
}

function global:Get-ServerSettings {
    param($State)
    $defGroups = @{ files = $true; shell = $true; planning = $true; memory = $true; web = $true; desktop = $true; background = $true; git = $true; rag = $true }
    $defExt = @{ url = ""; apiKey = ""; name = "External llama-server"; ctxSize = 0 }
    $defPrimary = "ollama"
    $def = @{ vramMode = "total"; toolProfile = "auto"; enabledToolGroups = $defGroups; runtimeOpts = (Get-DefaultRuntimeOpts); modelContexts = @{}; ollamaUrl = ""; memoryEnabled = $true; primaryBackend = $defPrimary; externalLlama = $defExt }
    if (-not $State -or -not $State.SettingsFile -or -not (Test-Path -LiteralPath $State.SettingsFile)) {
        if (-not (Test-IsOllamaInstalledLocal)) {
            $def.primaryBackend = "llama-server"
        }
        return $def
    }
    $lk = if ($State.SettingsLock) { $State.SettingsLock } else { $State.SysLock }
    [System.Threading.Monitor]::Enter($lk)
    try {
        $raw = ([System.IO.File]::ReadAllText($State.SettingsFile, [System.Text.Encoding]::UTF8) -replace "^\uFEFF", "").Trim()
        if (-not $raw) { return $def }
        $p = $raw | ConvertFrom-Json
        if ($p -and $p.vramMode -in @("total", "free")) { $def.vramMode = [string]$p.vramMode }
        if ($p -and $p.toolProfile -in @("auto", "all", "custom")) { $def.toolProfile = [string]$p.toolProfile }
        if ($p -and $null -ne $p.memoryEnabled) { $def.memoryEnabled = [bool]$p.memoryEnabled }
        if ($p -and $p.ollamaUrl) {
            $normO = Normalize-OllamaBaseUrl -RawUrl ([string]$p.ollamaUrl)
            if ($normO) { $def.ollamaUrl = $normO }
        }
        if ($p -and $p.primaryBackend -in @("ollama", "llama-server", "external-llama")) {
            $def.primaryBackend = [string]$p.primaryBackend
        } elseif ((-not $def.ollamaUrl) -and (-not (Test-IsOllamaInstalledLocal))) {
            $def.primaryBackend = "llama-server"
        }
        if ($p -and $p.externalLlama) {
            $el = $p.externalLlama
            if ($el.url) {
                $ne = Normalize-ExternalLlamaUrl -RawUrl ([string]$el.url)
                if ($ne) { $def.externalLlama.url = $ne.rootUrl }
            }
            if ($el.apiKey) { $def.externalLlama.apiKey = ([string]$el.apiKey).Trim() }
            if ($el.name) { $def.externalLlama.name = ([string]$el.name).Trim() }
            if ($el.ctxSize) { $cx = 0; if ([int]::TryParse([string]$el.ctxSize, [ref]$cx) -and $cx -ge 2048) { $def.externalLlama.ctxSize = [Math]::Min(131072, $cx) } }
        }
        if ($p -and $p.enabledToolGroups) {
            foreach ($gk in @($defGroups.Keys)) {
                $prop = $p.enabledToolGroups.PSObject.Properties[$gk]
                if ($null -ne $prop) { $defGroups[$gk] = [bool]$prop.Value }
            }
        }
        if ($p -and $p.runtimeOpts) {
            $def.runtimeOpts = ConvertTo-SanitizedRuntimeOpts -RawOpts $p.runtimeOpts -BaseOpts $def.runtimeOpts
        }
        if ($p -and $p.modelContexts) {
            $mc = @{}
            foreach ($cp in $p.modelContexts.PSObject.Properties) {
                $cv = 0; try { $cv = [int]$cp.Value } catch {}
                if ($cp.Name -and $cv -ge 2048) { $mc[[string]$cp.Name] = [Math]::Min(131072, $cv) }
            }
            $def.modelContexts = $mc
        }
        return $def
    } catch {
        return $def
    } finally {
        [System.Threading.Monitor]::Exit($lk)
    }
}

function global:Save-ServerSettings {
    param($State, $Cfg)
    if (-not $State -or -not $State.SettingsFile) { return $Cfg }
    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    $lk = if ($State.SettingsLock) { $State.SettingsLock } else { $State.SysLock }
    [System.Threading.Monitor]::Enter($lk)
    try {
        $curGroups = @{ files = $true; shell = $true; planning = $true; memory = $true; web = $true; desktop = $true; background = $true; git = $true; rag = $true }
        $curRt = Get-DefaultRuntimeOpts
        $curMc = @{}
        $curExt = @{ url = ""; apiKey = ""; name = "External llama-server"; ctxSize = 0 }
        $cur = @{ vramMode = "total"; toolProfile = "auto"; enabledToolGroups = $curGroups; runtimeOpts = $curRt; modelContexts = $curMc; ollamaUrl = ""; memoryEnabled = $true; primaryBackend = "ollama"; externalLlama = $curExt }
        $hasOldPrimary = $false
        if (Test-Path -LiteralPath $State.SettingsFile) {
            try {
                $rawOld = ([System.IO.File]::ReadAllText($State.SettingsFile, [System.Text.Encoding]::UTF8) -replace "^\uFEFF", "").Trim()
                if ($rawOld) {
                    $pOld = $rawOld | ConvertFrom-Json
                    if ($pOld.vramMode -in @("total", "free")) { $cur.vramMode = [string]$pOld.vramMode }
                    if ($pOld.toolProfile -in @("auto", "all", "custom")) { $cur.toolProfile = [string]$pOld.toolProfile }
                    if ($null -ne $pOld.memoryEnabled) { $cur.memoryEnabled = [bool]$pOld.memoryEnabled }
                    if ($pOld.primaryBackend -in @("ollama", "llama-server", "external-llama")) { $cur.primaryBackend = [string]$pOld.primaryBackend; $hasOldPrimary = $true }
                    if ($pOld.ollamaUrl) {
                        $normOld = Normalize-OllamaBaseUrl -RawUrl ([string]$pOld.ollamaUrl)
                        if ($normOld) { $cur.ollamaUrl = $normOld }
                    }
                    if ($pOld.externalLlama) {
                        $eo = $pOld.externalLlama
                        if ($eo.url) { $neo = Normalize-ExternalLlamaUrl -RawUrl ([string]$eo.url); if ($neo) { $curExt.url = $neo.rootUrl } }
                        if ($eo.apiKey) { $curExt.apiKey = ([string]$eo.apiKey).Trim() }
                        if ($eo.name) { $curExt.name = ([string]$eo.name).Trim() }
                        if ($eo.ctxSize) { $cxo = 0; if ([int]::TryParse([string]$eo.ctxSize, [ref]$cxo) -and $cxo -ge 2048) { $curExt.ctxSize = [Math]::Min(131072, $cxo) } }
                    }
                    if ($pOld.enabledToolGroups) {
                        foreach ($gk in @($curGroups.Keys)) {
                            $pr = $pOld.enabledToolGroups.PSObject.Properties[$gk]
                            if ($null -ne $pr) { $curGroups[$gk] = [bool]$pr.Value }
                        }
                    }
                    if ($pOld.runtimeOpts) {
                        $curRt = ConvertTo-SanitizedRuntimeOpts -RawOpts $pOld.runtimeOpts -BaseOpts $curRt
                    }
                    if ($pOld.modelContexts) {
                        foreach ($cp in $pOld.modelContexts.PSObject.Properties) {
                            $cv = 0; try { $cv = [int]$cp.Value } catch {}
                            if ($cp.Name -and $cv -ge 2048) { $curMc[[string]$cp.Name] = [Math]::Min(131072, $cv) }
                        }
                    }
                }
            } catch {}
        }
        if ($Cfg) {
            if ($Cfg.ContainsKey("vramMode") -and $Cfg.vramMode -in @("total", "free")) { $cur.vramMode = [string]$Cfg.vramMode }
            if ($Cfg.ContainsKey("toolProfile") -and $Cfg.toolProfile -in @("auto", "all", "custom")) { $cur.toolProfile = [string]$Cfg.toolProfile }
            if ($Cfg.ContainsKey("memoryEnabled")) { $cur.memoryEnabled = [bool]$Cfg.memoryEnabled }
            if ($Cfg.ContainsKey("primaryBackend") -and $Cfg.primaryBackend -in @("ollama", "llama-server", "external-llama")) { $cur.primaryBackend = [string]$Cfg.primaryBackend }
            elseif ((-not $hasOldPrimary) -and (-not $cur.ollamaUrl) -and (-not (Test-IsOllamaInstalledLocal))) { $cur.primaryBackend = "llama-server" }
            if ($Cfg.ContainsKey("externalLlama") -and $Cfg.externalLlama) {
                $inExt = $Cfg.externalLlama
                $getE = {
                    param([string]$K)
                    if ($inExt -is [System.Collections.IDictionary]) {
                        if ($inExt.ContainsKey($K)) { return @{ Has = $true; Val = $inExt[$K] } }
                    } elseif ($inExt.PSObject -and $inExt.PSObject.Properties[$K]) {
                        return @{ Has = $true; Val = $inExt.PSObject.Properties[$K].Value }
                    }
                    return @{ Has = $false; Val = $null }
                }
                $ue = & $getE "url"
                if ($ue.Has) {
                    $rawEU = ([string]$ue.Val).Trim()
                    if (-not $rawEU) { $curExt.url = "" }
                    else { $neN = Normalize-ExternalLlamaUrl -RawUrl $rawEU; if ($neN) { $curExt.url = $neN.rootUrl } }
                }
                $ue = & $getE "name"
                if ($ue.Has) {
                    $nn = ([string]$ue.Val).Trim()
                    $curExt.name = if ($nn) { if ($nn.Length -gt 60) { $nn.Substring(0, 60) } else { $nn } } else { "External llama-server" }
                }
                $ue = & $getE "clearApiKey"
                $clearKey = ($ue.Has -and [bool]$ue.Val)
                if ($clearKey) {
                    $curExt.apiKey = ""
                } else {
                    $ue = & $getE "apiKey"
                    if ($ue.Has) {
                        $nk = ([string]$ue.Val).Trim()
                        if ($nk -and $nk -ne "••••••") { $curExt.apiKey = $nk }
                    }
                }
                $ue = & $getE "ctxSize"
                if ($ue.Has) {
                    $cxn = 0; [void][int]::TryParse([string]$ue.Val, [ref]$cxn)
                    $curExt.ctxSize = if ($cxn -ge 2048) { [Math]::Min(131072, $cxn) } else { 0 }
                }
            }
            if ($Cfg.ContainsKey("ollamaUrl")) {
                $rawNewUrl = ([string]$Cfg.ollamaUrl).Trim()
                if (-not $rawNewUrl) { $cur.ollamaUrl = "" }
                else {
                    $normNew = Normalize-OllamaBaseUrl -RawUrl $rawNewUrl
                    if ($normNew) { $cur.ollamaUrl = $normNew }
                }
            }
            if ($Cfg.ContainsKey("enabledToolGroups") -and $Cfg.enabledToolGroups) {
                $inG = $Cfg.enabledToolGroups
                foreach ($gk in @($curGroups.Keys)) {
                    if ($inG -is [System.Collections.IDictionary] -and $inG.ContainsKey($gk)) {
                        $curGroups[$gk] = [bool]$inG[$gk]
                    } elseif ($inG.PSObject -and $inG.PSObject.Properties[$gk]) {
                        $curGroups[$gk] = [bool]$inG.PSObject.Properties[$gk].Value
                    }
                }
            }
            if ($Cfg.ContainsKey("runtimeOpts") -and $Cfg.runtimeOpts) {
                $curRt = ConvertTo-SanitizedRuntimeOpts -RawOpts $Cfg.runtimeOpts -BaseOpts $curRt
            }
            if ($Cfg.ContainsKey("modelContexts") -and ($Cfg.modelContexts -is [System.Collections.IDictionary])) {
                foreach ($mk in @($Cfg.modelContexts.Keys)) {
                    $ms = ([string]$mk).Trim()
                    if (-not $ms) { continue }
                    $mv = 0; try { $mv = [int]$Cfg.modelContexts[$mk] } catch {}
                    if ($mv -le 0) { if ($curMc.ContainsKey($ms)) { $curMc.Remove($ms) } }
                    else { $curMc[$ms] = [Math]::Max(2048, [Math]::Min(131072, $mv)) }
                }
            }
        }
        $cur.enabledToolGroups = $curGroups
        $cur.runtimeOpts = $curRt
        $cur.modelContexts = $curMc
        $cur.externalLlama = $curExt
        $tmp = "$($State.SettingsFile).tmp.$([System.Threading.Thread]::CurrentThread.ManagedThreadId)"
        [System.IO.File]::WriteAllText($tmp, ($cur | ConvertTo-Json -Depth 5 -Compress), $utf8NoBom)
        Move-Item -Path $tmp -Destination $State.SettingsFile -Force
        if ($curExt.apiKey -and (Get-Command Protect-PrivateFileAcl -ErrorAction SilentlyContinue)) {
            Protect-PrivateFileAcl $State.SettingsFile
        }
        return $cur
    } finally {
        [System.Threading.Monitor]::Exit($lk)
    }
}

function global:Get-SystemHardwareProfile {
    param($State)
    [System.Threading.Monitor]::Enter($State.SysLock)
    try {
        if ($State.SystemProfileCache) {
            $liveClone = $State.SystemProfileCache.Clone()
            $liveClone.freeDiskGb = Get-FreeDiskGbForPath -TargetPath ([string]$liveClone.modelsDir)
            return $liveClone
        }

        $srvCfg = Get-ServerSettings -State $State
        $vramMode = if ($srvCfg -and $srvCfg.vramMode -eq "free") { "free" } else { "total" }

        $osName = "Windows"
        $ramGb = 8
        $cpuName = "CPU"
        $cpuCores = [Environment]::ProcessorCount
        $gpuName = ""
        $gpuVendor = "CPU"
        $vramMb = 0
        $vramFreeMb = 0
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

        # 1. Preferred: nvidia-smi for exact NVIDIA GPU name, total VRAM & free VRAM at launch
        try {
            $smiExe = Get-Command nvidia-smi -ErrorAction SilentlyContinue
            if ($smiExe) {
                $smiName = & nvidia-smi --query-gpu=name,memory.total,memory.free --format=csv,noheader,nounits 2>$null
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
                            if ($parts.Length -ge 3) {
                                $fVal = 0.0
                                if ([double]::TryParse($parts[2], $ns, $inv, [ref]$fVal) -and $fVal -ge 0) {
                                    $vramFreeMb = [int][Math]::Round($fVal, 0)
                                }
                            }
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
        $useFree = ($vramMode -eq "free" -and $hasDedicatedGpu -and $vramFreeMb -gt 0)
        $tuningVramMb = if ($useFree) { $vramFreeMb } else { $vramMb }
        $tuningVramGb = [math]::Round(($tuningVramMb / 1024.0), 1)
        $desktopReserveGb = if ($hasDedicatedGpu -and $useFree) {
            if ($tuningVramGb -ge 4.0) { 0.5 } else { 0.0 }
        } elseif ($hasDedicatedGpu -and $vramGb -ge 4) { 1.0 } else { 0.0 }
        $usableVramGb = if ($hasDedicatedGpu -and $tuningVramGb -gt $desktopReserveGb) { [math]::Round(($tuningVramGb - $desktopReserveGb), 1) } else { 0.0 }
        $effectiveMemGb = if ($hasDedicatedGpu -and $tuningVramGb -ge 2) { [math]::Max(1, [math]::Floor($usableVramGb)) } else { [math]::Floor($ramGb * 0.60) }
        $modelsDir = Get-OllamaModelsDir
        $freeDiskGb = Get-FreeDiskGbForPath -TargetPath $modelsDir

        $tier = if ($hasDedicatedGpu -and $tuningVramMb -ge 22000) { "ultra" }
            elseif ($hasDedicatedGpu -and $tuningVramMb -ge 13500) { "high" }
            elseif ($hasDedicatedGpu -and $tuningVramMb -ge 7500) { "mid" }
            elseif (($hasDedicatedGpu -and $tuningVramMb -ge 3500) -or $ramGb -ge 14) { "entry" }
            else { "minimal" }

        $tierLabel = switch ($tier) {
            "ultra"   { "Ultra (24 GB+)" }
            "high"    { "High (14–22 GB)" }
            "mid"     { "Mid-Range (8–12 GB)" }
            "entry"   { "Entry (4–7 GB / CPU)" }
            default   { "Compact (CPU / Low RAM)" }
        }

        $shortLabel = if ($hasDedicatedGpu -and $useFree) { "$gpuName · ${tuningVramGb} GB free / ${vramGb} GB" }
                      elseif ($hasDedicatedGpu -and $vramGb -gt 0) { "$gpuName · ${vramGb} GB" }
                      else { "CPU · ${ramGb} GB RAM" }

        $sysLocale = Get-SystemLocaleCode
        $profile = @{
            os = $osName
            cpu = $cpuName
            cpuCores = $cpuCores
            ramGb = $ramGb
            gpuName = $gpuName
            gpuVendor = $gpuVendor
            vramMode = $vramMode
            vramFreeSupported = ($hasDedicatedGpu -and $isNvidia)
            vramTotalMb = $vramMb
            vramFreeMb = $vramFreeMb
            tuningVramMb = $tuningVramMb
            tuningVramGb = $tuningVramGb
            vramGb = [int]$vramGb
            desktopReserveGb = $desktopReserveGb
            usableVramGb = $usableVramGb
            freeDiskGb = $freeDiskGb
            modelsDir = $modelsDir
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

function global:Test-BlockedIpAddress {
    param([System.Net.IPAddress]$Ip)
    if ($null -eq $Ip) { return $true }
    if ($Ip.IsIPv4MappedToIPv6) {
        try { $Ip = $Ip.MapToIPv4() } catch {}
    }
    if ([System.Net.IPAddress]::IsLoopback($Ip)) { return $true }
    $str = $Ip.ToString().ToLowerInvariant()
    if ($str -in @("0.0.0.0", "::", "169.254.169.254", "169.254.170.2", "169.254.170.23", "169.254.0.23", "100.100.100.200", "192.0.0.192", "168.63.129.16", "fd00:ec2::254")) {
        return $true
    }
    $bytes = $Ip.GetAddressBytes()
    if ($Ip.AddressFamily -eq [System.Net.Sockets.AddressFamily]::InterNetwork -and $bytes.Length -eq 4) {
        $b0 = [int]$bytes[0]; $b1 = [int]$bytes[1]
        if ($b0 -eq 0) { return $true }                                       # 0.0.0.0/8
        if ($b0 -eq 10) { return $true }                                      # 10.0.0.0/8
        if ($b0 -eq 127) { return $true }                                     # 127.0.0.0/8
        if ($b0 -eq 169 -and $b1 -eq 254) { return $true }                    # link-local / cloud IMDS
        if ($b0 -eq 172 -and $b1 -ge 16 -and $b1 -le 31) { return $true }     # 172.16.0.0/12
        if ($b0 -eq 192 -and $b1 -eq 168) { return $true }                    # 192.168.0.0/16
        if ($b0 -eq 100 -and $b1 -ge 64 -and $b1 -le 127) { return $true }    # CGNAT / Tailscale 100.64.0.0/10
        if ($b0 -ge 224) { return $true }                                     # multicast / reserved
        return $false
    }
    if ($Ip.AddressFamily -eq [System.Net.Sockets.AddressFamily]::InterNetworkV6 -and $bytes.Length -eq 16) {
        $b0 = [int]$bytes[0]; $b1 = [int]$bytes[1]
        if ($Ip.IsIPv6LinkLocal -or $Ip.IsIPv6SiteLocal -or $Ip.IsIPv6Multicast) { return $true }
        if (($b0 -band 0xFE) -eq 0xFC) { return $true }                       # fc00::/7 ULA
        if ($b0 -eq 0x20 -and $b1 -eq 0x02) { return $true }                  # 6to4
        if ($b0 -eq 0x20 -and $b1 -eq 0x01 -and $bytes[2] -eq 0 -and $bytes[3] -eq 0) { return $true } # Teredo 2001::/32
        if ($b0 -eq 0x00 -and $b1 -eq 0x64 -and $bytes[2] -eq 0xFF -and $bytes[3] -eq 0x9B) { return $true } # NAT64 64:ff9b::/96
        # IPv4-compatible IPv6 ::a.b.c.d (first 12 bytes zero) -> map last 4 bytes and test as IPv4!
        $allZero12 = $true
        for ($zi = 0; $zi -lt 12; $zi++) { if ($bytes[$zi] -ne 0) { $allZero12 = $false; break } }
        if ($allZero12) {
            $v4 = New-Object System.Net.IPAddress(,([byte[]]@($bytes[12],$bytes[13],$bytes[14],$bytes[15])))
            return (Test-BlockedIpAddress -Ip $v4)
        }
        return $false
    }
    return $true
}

function global:Test-SafePublicUrl {
    param([string]$Url)
    if ([string]::IsNullOrWhiteSpace($Url)) { return @{ Safe = $false; Reason = "Empty URL." } }
    $uri = $null
    try { $uri = [uri]$Url } catch { return @{ Safe = $false; Reason = "Malformed URL." } }
    if ($uri.Scheme -notin @("http", "https")) { return @{ Safe = $false; Reason = "Only http:// and https:// URLs are allowed." } }
    if (-not [string]::IsNullOrEmpty($uri.UserInfo)) { return @{ Safe = $false; Reason = "URLs with embedded credentials are blocked." } }
    $h = $uri.DnsSafeHost.TrimEnd(".").ToLowerInvariant()
    if (-not $h) { return @{ Safe = $false; Reason = "Missing host." } }
    if ($h -eq "localhost" -or $h.EndsWith(".localhost") -or $h.EndsWith(".local") -or $h.EndsWith(".internal") -or $h -eq "metadata.google.internal") {
        return @{ Safe = $false; Reason = "Blocked local or internal hostname." }
    }
    $parsedIp = $null
    if ([System.Net.IPAddress]::TryParse($h, [ref]$parsedIp)) {
        if (Test-BlockedIpAddress -Ip $parsedIp) {
            return @{ Safe = $false; Reason = "Blocked private, loopback, or metadata IP address." }
        }
        return @{ Safe = $true; Uri = $uri }
    }
    try {
        $addrs = [System.Net.Dns]::GetHostAddresses($h)
        if (-not $addrs -or $addrs.Count -eq 0) {
            return @{ Safe = $false; Reason = "Could not resolve hostname." }
        }
        foreach ($addr in $addrs) {
            if (Test-BlockedIpAddress -Ip $addr) {
                return @{ Safe = $false; Reason = "Hostname resolves to a blocked private or loopback address." }
            }
        }
    } catch {
        return @{ Safe = $false; Reason = "DNS resolution failed." }
    }
    return @{ Safe = $true; Uri = $uri }
}

function global:Invoke-FetchWebpage {
    param([string]$Url)
    if ([string]::IsNullOrWhiteSpace($Url) -or ($Url -notmatch '^https?://')) {
        return @{ ok = $false; text = "Invalid URL: must start with http:// or https://" }
    }
    $currentUrl = $Url
    $maxRedirects = 5
    for ($hop = 0; $hop -le $maxRedirects; $hop++) {
        $check = Test-SafePublicUrl -Url $currentUrl
        if (-not $check.Safe) {
            $prefix = if ($hop -gt 0) { "Redirect blocked (SSRF guard): " } else { "URL blocked (SSRF guard): " }
            return @{ ok = $false; text = "$prefix$($check.Reason)" }
        }
        $resp = $null
        try {
            $req = [System.Net.HttpWebRequest]::Create($check.Uri)
            $req.Method = "GET"
            $req.UserAgent = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36"
            $req.Headers.Add("Accept-Language", "en-US,en;q=0.9")
            $req.AllowAutoRedirect = $false
            $req.Timeout = 12000
            $req.ReadWriteTimeout = 12000
            $resp = $req.GetResponse()
            $code = [int]$resp.StatusCode
            if ($code -in @(301, 302, 303, 307, 308)) {
                $loc = [string]$resp.Headers["Location"]
                if (-not $loc) { return @{ ok = $false; text = "Redirect without Location header." } }
                $currentUrl = (New-Object System.Uri($check.Uri, $loc)).AbsoluteUri
                $resp.Close()
                continue
            }
            $ctype = [string]$resp.ContentType
            if ($ctype -and ($ctype -match '(?i)^(?:image|audio|video|application/octet-stream|application/pdf|application/zip|font)/')) {
                $resp.Close()
                return @{ ok = $false; text = "Skipped non-text resource (Content-Type: $ctype)." }
            }
            $rs = $resp.GetResponseStream()
            $ms = New-Object System.IO.MemoryStream
            $buf = New-Object byte[] 16384
            $maxBytes = 1048576
            while ($ms.Length -lt $maxBytes) {
                $n = $rs.Read($buf, 0, $buf.Length)
                if ($n -le 0) { break }
                $ms.Write($buf, 0, $n)
            }
            $rawHtml = [System.Text.Encoding]::UTF8.GetString($ms.ToArray())
            $ms.Dispose()
            $resp.Close()
            $clean = Clean-WebText $rawHtml
            if ($clean.Length -gt 28000) { $clean = $clean.Substring(0, 28000) + "`n...[Truncated at 28000 chars]..." }
            if ([string]::IsNullOrWhiteSpace($clean)) { return @{ ok = $false; text = "Page returned no readable text." } }
            return @{ ok = $true; text = $clean }
        } catch [System.Net.WebException] {
            if ($_.Exception.Response) {
                $rErr = [System.Net.HttpWebResponse]$_.Exception.Response
                $cErr = [int]$rErr.StatusCode
                if ($cErr -in @(301, 302, 303, 307, 308)) {
                    $loc = [string]$rErr.Headers["Location"]
                    $rErr.Close()
                    if (-not $loc) { return @{ ok = $false; text = "Redirect without Location header." } }
                    $currentUrl = (New-Object System.Uri($check.Uri, $loc)).AbsoluteUri
                    continue
                }
                $statusDesc = [string]$rErr.StatusDescription
                $errSnippet = ""
                try {
                    $esr = New-Object System.IO.StreamReader($rErr.GetResponseStream(), [System.Text.Encoding]::UTF8)
                    $ebuf = New-Object char[] 512
                    $en = $esr.Read($ebuf, 0, $ebuf.Length)
                    if ($en -gt 0) { $errSnippet = New-Object string($ebuf, 0, $en) }
                    $esr.Close()
                } catch {}
                try { $rErr.Close() } catch {}
                if ($cErr -eq 403 -and $errSnippet -match '(?i)Just a moment|cf-chl|cloudflare|captcha|turnstile') {
                    return @{ ok = $false; text = "HTTP 403 Forbidden (site blocked automated access or requires a browser check, try another URL)." }
                }
                if ($errSnippet -match '(?i)<!doctype|<html') {
                    return @{ ok = $false; text = "HTTP $cErr $statusDesc fetching URL." }
                }
                $shortErr = ($errSnippet -replace '\s+', ' ').Trim()
                if ($shortErr.Length -gt 160) { $shortErr = $shortErr.Substring(0, 160) + "..." }
                $msgOut = if ($shortErr) { "HTTP $cErr ${statusDesc}: $shortErr" } else { "HTTP $cErr $statusDesc fetching URL." }
                return @{ ok = $false; text = $msgOut }
            }
            $ei = Get-WebExceptionDetails -Exception $_.Exception
            return @{ ok = $false; text = "Failed to fetch URL: $($ei.Message)" }
        } catch {
            return @{ ok = $false; text = "Failed to fetch URL: $($_.Exception.Message)" }
        } finally {
            if ($resp) { try { $resp.Close() } catch {} }
        }
    }
    return @{ ok = $false; text = "Too many redirects." }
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
        $srvCfgTel = Get-ServerSettings -State $State
        $primB = if ($srvCfgTel.primaryBackend) { [string]$srvCfgTel.primaryBackend } else { "ollama" }
        $skipOlProbe = $false
        if ($primB -ne "ollama" -and $State.OllamaDownUntilUtc) {
            try { if ([DateTime]::UtcNow -lt [DateTime]$State.OllamaDownUntilUtc) { $skipOlProbe = $true } } catch {}
        }
        if (-not $skipOlProbe) {
            $olTimeoutSec = if ($primB -eq "ollama") { 2 } else { 1 }
            try {
                $olBasePs = Get-OllamaBaseUrl -State $State
                $psResp = Invoke-RestMethod -Uri "$olBasePs/api/ps" -Method GET -TimeoutSec $olTimeoutSec -ErrorAction Stop
                $ollamaOnline = $true
                $State.OllamaDownUntilUtc = $null
                if ($psResp -and $psResp.models) {
                    foreach ($m in $psResp.models) {
                        $sv = if ($m.size_vram) { [double]$m.size_vram } else { 0.0 }
                        $ollamaVramBytes += $sv
                        $loadedModels += @{
                            name = [string]$m.name
                            sizeGb = [math]::Round(($sv / 1GB), 1)
                            context = [int]$m.context_length
                            backend = "ollama"
                        }
                    }
                }
            } catch {
                if ($primB -ne "ollama") {
                    try { $State.OllamaDownUntilUtc = [DateTime]::UtcNow.AddSeconds(30) } catch {}
                }
            }
        }

        $llamaRunning = $false
        $llamaInstalled = $false
        $llamaActiveModel = ""
        $llamaCtx = 0
        $llamaJobAttached = $false
        if (Get-Command Get-LlamaServerExeInfo -ErrorAction SilentlyContinue) {
            try { $llamaInstalled = ((Get-LlamaServerExeInfo -State $State).path.Length -gt 0) } catch {}
        }
        if ($State.LlamaProc) {
            try {
                if (-not $State.LlamaProc.HasExited) {
                    $llamaRunning = $true
                    $llamaActiveModel = [string]$State.LlamaActiveModel
                    $llamaJobAttached = [bool]$State.LlamaJobAttached
                    $cfgL = Get-LlamaServerConfig -State $State
                    $llamaCtx = [int]$cfgL.ctxSize
                    $loadedModels += @{
                        name = "provider:local-llama-server:$llamaActiveModel"
                        displayName = $llamaActiveModel
                        sizeGb = 0
                        context = $llamaCtx
                        backend = "llama-server"
                    }
                }
            } catch {}
        }

        $extOnline = $false
        $extLabel = if ($srvCfgTel.externalLlama -and $srvCfgTel.externalLlama.name) { [string]$srvCfgTel.externalLlama.name } else { "External llama-server" }
        if ($primB -eq "external-llama" -and $srvCfgTel.externalLlama -and $srvCfgTel.externalLlama.url) {
            try {
                $extCheck = Get-ExternalLlamaModelsCached -State $State -BaseUrl ([string]$srvCfgTel.externalLlama.url)
                $extOnline = [bool]$extCheck.ok
            } catch {}
        }

        $activeBackendLabel = switch ($primB) {
            "llama-server"   { "llama-server" }
            "external-llama" { $extLabel }
            default          { "Ollama" }
        }
        $backendOnline = switch ($primB) {
            "llama-server"   { $llamaRunning }
            "external-llama" { $extOnline }
            default          { $ollamaOnline }
        }
        $anyLocalOnline = ($ollamaOnline -or $llamaRunning -or $extOnline)

        # Non-NVIDIA GPUs / CPU mode: report active model memory from Ollama /api/ps
        if (-not $sys.isNvidia) {
            $res.memUsed = [int][math]::Round(($ollamaVramBytes / 1MB), 0)
            if (-not $res.hasDedicatedGpu -or $res.memTotal -le 0) {
                $res.memTotal = [int]($sys.ramGb * 1024)
            }
        }

        $res.ollamaOnline = $ollamaOnline
        $res.llamaInstalled = $llamaInstalled
        $res.llamaRunning = $llamaRunning
        $res.llamaActiveModel = $llamaActiveModel
        $res.llamaJobAttached = $llamaJobAttached
        $res.externalLlamaOnline = $extOnline
        $res.primaryBackend = $primB
        $res.activeBackendLabel = $activeBackendLabel
        $res.backendOnline = $backendOnline
        $res.anyLocalOnline = $anyLocalOnline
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

function global:Get-ModelShowInfoCached {
    param($State, [string]$ModelName, [string]$Digest = "")
    if ([string]::IsNullOrWhiteSpace($ModelName)) { return $null }
    $olBaseSh = Get-OllamaBaseUrl -State $State
    $cacheKey = "$olBaseSh|$ModelName|$Digest"
    if ($State -and $State.ShowCacheLock) {
        [System.Threading.Monitor]::Enter($State.ShowCacheLock)
        try {
            if ($State.ModelShowCache.ContainsKey($cacheKey)) {
                return $State.ModelShowCache[$cacheKey]
            }
        } finally {
            [System.Threading.Monitor]::Exit($State.ShowCacheLock)
        }
    }
    try {
        $body = (@{ model = $ModelName } | ConvertTo-Json -Compress)
        $showResp = Invoke-RestMethod -Uri "$olBaseSh/api/show" -Method POST -Body ([System.Text.Encoding]::UTF8.GetBytes($body)) -ContentType "application/json; charset=utf-8" -TimeoutSec 3
        $caps = @()
        if ($showResp.capabilities) { $caps = @($showResp.capabilities | ForEach-Object { ([string]$_).ToLowerInvariant() }) }
        $ctxMax = 0
        $blockCount = 0
        $kvHeadCount = 0
        $embLen = 0
        if ($showResp.model_info) {
            foreach ($prop in $showResp.model_info.PSObject.Properties) {
                if ($prop.Name -match '\.context_length$' -and $prop.Value) {
                    try { $ctxMax = [Math]::Max($ctxMax, [int]$prop.Value) } catch {}
                } elseif ($prop.Name -match '\.block_count$' -and $prop.Value) {
                    try { $blockCount = [Math]::Max($blockCount, [int]$prop.Value) } catch {}
                } elseif ($prop.Name -match '\.attention\.head_count_kv$' -and $prop.Value) {
                    try { $kvHeadCount = [Math]::Max($kvHeadCount, [int]$prop.Value) } catch {}
                } elseif ($prop.Name -match '\.embedding_length$' -and $prop.Value) {
                    try { $embLen = [Math]::Max($embLen, [int]$prop.Value) } catch {}
                }
            }
        }
        $paramSize = if ($showResp.details -and $showResp.details.parameter_size) { [string]$showResp.details.parameter_size } else { "" }
        $quantLevel = if ($showResp.details -and $showResp.details.quantization_level) { [string]$showResp.details.quantization_level } else { "" }
        $configuredCtx = 0
        if ($showResp.parameters -and ([string]$showResp.parameters -match '(?im)^\s*num_ctx\s+(\d+)')) {
            $configuredCtx = [int]$Matches[1]
        }
        $entry = @{
            capabilities = $caps
            modelMaxCtx = $ctxMax
            configuredCtx = $configuredCtx
            blockCount = $blockCount
            kvHeadCount = $kvHeadCount
            embLen = $embLen
            kvValuesPerToken = 0
            paramSize = $paramSize
            quantLevel = $quantLevel
        }
        if (Get-Command Get-OllamaModelGgufLayout -ErrorAction SilentlyContinue) {
            $gLay = Get-OllamaModelGgufLayout -ModelName $ModelName -State $State
            if ($gLay -and $gLay.ContainsKey("kvValuesPerToken") -and [int]$gLay.kvValuesPerToken -gt 0) {
                $entry.kvValuesPerToken = [int]$gLay.kvValuesPerToken
                if ($gLay.blockCount -and $entry.blockCount -le 0) { $entry.blockCount = [int]$gLay.blockCount }
                if ($gLay.kvHeadCount -and $entry.kvHeadCount -le 0) { $entry.kvHeadCount = [int]$gLay.kvHeadCount }
                if ($gLay.embeddingLength -and $entry.embLen -le 0) { $entry.embLen = [int]$gLay.embeddingLength }
                if ($gLay.contextLength -and $entry.modelMaxCtx -le 0) { $entry.modelMaxCtx = [int]$gLay.contextLength }
            }
        }
        if ($State -and $State.ShowCacheLock) {
            [System.Threading.Monitor]::Enter($State.ShowCacheLock)
            try {
                if ($State.ModelShowCache.Count -gt 128) { $State.ModelShowCache.Clear() }
                $State.ModelShowCache[$cacheKey] = $entry
            } finally {
                [System.Threading.Monitor]::Exit($State.ShowCacheLock)
            }
        }
        return $entry
    } catch {
        return $null
    }
}

function global:Get-AvailableModels {
    param($State, [bool]$AllowUncensored = $true, [bool]$AllowCloudModels = $true)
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
    $outcomes = Get-ModelLoadOutcomeMap -State $State

    $ollamaOnline = $false
    $models = New-Object System.Collections.ArrayList
    $idx = 0
    $srvCfgFitL = Get-ServerSettings -State $State
    $primBM = if ($srvCfgFitL.primaryBackend) { [string]$srvCfgFitL.primaryBackend } else { "ollama" }
    $kvTypeL = if ($srvCfgFitL.runtimeOpts -and $srvCfgFitL.runtimeOpts.ollamaKvCacheType) { [string]$srvCfgFitL.runtimeOpts.ollamaKvCacheType } else { "q8_0" }
    $olTagsTimeout = if ($primBM -eq "ollama") { 3 } else { 1 }
    $shouldQueryOllama = ($primBM -eq "ollama") -or ([bool]$srvCfgFitL.ollamaUrl) -or (Test-IsOllamaInstalledLocal)
    if ($shouldQueryOllama) {
        try {
            $olBaseM = Get-OllamaBaseUrl -State $State
            $tagsResp = Invoke-RestMethod -Uri "$olBaseM/api/tags" -Method GET -TimeoutSec $olTagsTimeout
            $ollamaOnline = $true
        if ($tagsResp -and $tagsResp.models) {
            foreach ($tm in $tagsResp.models) {
                $id = [string]$tm.name
                if (-not $id) { continue }
                $isUnc = ($id -match 'uncensored|abliterated')
                if ((-not $AllowUncensored) -and $isUnc) { continue }
                $sizeGb = if ($tm.size) { [math]::Round(([double]$tm.size / 1GB), 1) } else { 0 }
                $digest = if ($tm.digest) { [string]$tm.digest } else { "" }
                $lookupId = ($id -replace ':latest$', '')

                # Prefer Ollama's real capabilities + cached /api/show metadata over regex guesses
                $tagCaps = @()
                if ($tm.capabilities) { $tagCaps = @($tm.capabilities | ForEach-Object { ([string]$_).ToLowerInvariant() }) }
                $showInfo = Get-ModelShowInfoCached -State $State -ModelName $id -Digest $digest
                $caps = if ($tagCaps.Count -gt 0) { $tagCaps } elseif ($showInfo -and $showInfo.capabilities.Count -gt 0) { $showInfo.capabilities } else { @() }
                $hasCapsMeta = ($caps.Count -gt 0)

                $matched = if ($recMap.ContainsKey($id)) { $recMap[$id] }
                           elseif ($recMap.ContainsKey($lookupId)) { $recMap[$lookupId] }
                           else { $null }

                $isVis = if ($hasCapsMeta) { $caps -contains "vision" }
                         elseif ($matched) { [bool]$matched.vision }
                         else { ($id -match 'vl|vision|gemma3:(4|12|27)b|gemma4|llava|minicpm-v|pixtral|qwen3\.5|moondream|llama4') }

                $supportsThink = if ($hasCapsMeta) { $caps -contains "thinking" }
                                 elseif ($matched) { [bool]$matched.supportsThink }
                                 else { ($id -match 'qwen3|deepseek-r1|gpt-oss|gemma4|think|qwq|magistral') -and ($id -notmatch 'qwen2\.5-coder|qwen25-coder|ministral') }

                $supportsTools = if ($hasCapsMeta) { $caps -contains "tools" } else { $true }
                $modelMaxCtx = if ($showInfo -and $showInfo.modelMaxCtx -gt 0) { [int]$showInfo.modelMaxCtx } elseif ($tm.details -and $tm.details.context_length) { [int]$tm.details.context_length } else { 0 }
                $baseCtx = if ($matched) { [int]$matched.ctx } else { [int]$sys.defaultCtx }
                if ($showInfo -and $showInfo.configuredCtx -gt 0) { $baseCtx = [Math]::Min($showInfo.configuredCtx, [Math]::Max($baseCtx, 4096)) }
                if ($modelMaxCtx -gt 0) { $baseCtx = [Math]::Min($baseCtx, $modelMaxCtx) }

                $lastOut = if ($outcomes.ContainsKey($id)) { $outcomes[$id] } else { $null }
                $bcVal = if ($showInfo) { [int]$showInfo.blockCount } else { 0 }
                $kvHVal = if ($showInfo) { [int]$showInfo.kvHeadCount } else { 0 }
                $embVal = if ($showInfo) { [int]$showInfo.embLen } else { 0 }
                $kvVptVal = if ($showInfo -and $showInfo.kvValuesPerToken) { [int]$showInfo.kvValuesPerToken } else { 0 }
                $pSizeStr = if ($showInfo) { [string]$showInfo.paramSize } else { "" }
                $pBill = 0.0
                if ($pSizeStr -match '([\d.]+)\s*B') { [void][double]::TryParse($Matches[1], [System.Globalization.NumberStyles]::Any, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$pBill) }
                $savedCtxL = if ($srvCfgFitL.modelContexts -and $srvCfgFitL.modelContexts.ContainsKey($id)) { [int]$srvCfgFitL.modelContexts[$id] } else { 0 }
                $effFitCtxL = if ($savedCtxL -ge 2048) { $savedCtxL } else { $baseCtx }
                $fitLocal = Get-ModelFitEstimate -WeightGb $sizeGb -ParamBillions $pBill -CtxTokens $effFitCtxL -KvType $kvTypeL -SysProfile $sys -LiveUsableVramGb ([double]$sys.usableVramGb) -BlockCount $bcVal -KvHeadCount $kvHVal -EmbLen $embVal -KvValuesPerToken $kvVptVal

                if ($matched) {
                    [void]$models.Add(@{
                        id = $id
                        shortName = $matched.shortName
                        reason = $matched.reason
                        title = "$($matched.shortName) $($matched.reason)"
                        badge = $matched.shortName
                        meta = "$([int][Math]::Round($effFitCtxL / 1024))K"
                        color = $matched.color
                        ctx = $baseCtx
                        savedCtx = $savedCtxL
                        modelMaxCtx = $modelMaxCtx
                        uncensored = $isUnc
                        vision = $isVis
                        supportsThink = $supportsThink
                        supportsTools = $supportsTools
                        capabilities = $caps
                        lastLoadOutcome = $lastOut
                        sizeGb = $sizeGb
                        blockCount = $bcVal
                        kvHeadCount = $kvHVal
                        embLen = $embVal
                        kvValuesPerToken = $kvVptVal
                        paramSize = $pSizeStr
                        quantLevel = if ($showInfo) { [string]$showInfo.quantLevel } else { "" }
                        fitDetail = $fitLocal
                        isCloud = $false
                        order = [int]$matched.order
                        recommended = $true
                    })
                } else {
                    $shortName = Format-ModelShortName -ModelId $id
                    $reason = if ($isUnc) { "(Uncensored)" }
                              elseif ($isVis) { "(Vision)" }
                              elseif ($id -match 'coder|code') { "(Coding)" }
                              elseif ($supportsThink -or $id -match 'r1|qwq|think') { "(Reasoning)" }
                              else { "(Local)" }
                    $color = if ($isUnc) { "#ef4444" } else { Get-ModelColorPalette -Index $idx }
                    [void]$models.Add(@{
                        id = $id
                        shortName = $shortName
                        reason = $reason
                        title = "$shortName $reason"
                        badge = $shortName
                        meta = "$([int][Math]::Round($effFitCtxL / 1024))K"
                        color = $color
                        ctx = $baseCtx
                        savedCtx = $savedCtxL
                        modelMaxCtx = $modelMaxCtx
                        uncensored = $isUnc
                        vision = $isVis
                        supportsThink = $supportsThink
                        supportsTools = $supportsTools
                        capabilities = $caps
                        lastLoadOutcome = $lastOut
                        sizeGb = $sizeGb
                        blockCount = $bcVal
                        kvHeadCount = $kvHVal
                        embLen = $embVal
                        kvValuesPerToken = $kvVptVal
                        paramSize = $pSizeStr
                        quantLevel = if ($showInfo) { [string]$showInfo.quantLevel } else { "" }
                        fitDetail = $fitLocal
                        isCloud = $false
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
    }
    $llamaRunningM = $false
    $llamaInstalledM = $false
    $llamaActiveModelM = ""
    $localGgufModels = @()
    if (Get-Command Get-LlamaServerExeInfo -ErrorAction SilentlyContinue) {
        try { $llamaInstalledM = ((Get-LlamaServerExeInfo -State $State).path.Length -gt 0) } catch {}
    }
    if (Get-Command Get-LocalGgufModels -ErrorAction SilentlyContinue) {
        try {
            $activePathM = if ($State.LlamaActiveModelPath) { [string]$State.LlamaActiveModelPath } else { "" }
            if ($State.LlamaProc) {
                try { if (-not $State.LlamaProc.HasExited) { $llamaRunningM = $true; $llamaActiveModelM = [string]$State.LlamaActiveModel } } catch {}
            }
            $localGgufModels = @((Get-LocalGgufModels -State $State) | ForEach-Object {
                @{
                    name       = [string]$_.name
                    path       = [string]$_.path
                    sizeGb     = [double]$_.sizeGb
                    quant      = [string]$_.quant
                    hasVision  = [bool]$_.hasVision
                    mmprojPath = [string]$_.mmprojPath
                    isExternal = [bool]$_.isExternal
                    sourceDir  = [string]$_.sourceDir
                    extraArgs  = [string]$_.extraArgs
                    isLoaded   = ($llamaRunningM -and $activePathM -and ($activePathM.ToLowerInvariant() -eq ([string]$_.path).ToLowerInvariant()))
                }
            })
        } catch {}
    }
    $extOnlineM = $false
    if (Get-Command Get-EnabledCloudModels -ErrorAction SilentlyContinue) {
        try {
            foreach ($cm in @(Get-EnabledCloudModels -State $State)) {
                # Guests/Members can use local & external llama-server; only block billable cloud APIs when AllowCloudModels is false
                if ((-not $AllowCloudModels) -and [bool]$cm.isCloud) { continue }
                $ord = if ($cm.tierOrder) { [int]$cm.tierOrder } else { 200 }
                if ($cm.isExternalLlama) { $extOnlineM = $true }
                if ($primBM -eq "llama-server" -and $cm.isLocalLlama) { $ord = 0 }
                elseif ($primBM -eq "external-llama" -and $cm.isExternalLlama) { $ord = 0 }
                [void]$models.Add(@{
                    id = [string]$cm.id
                    providerModelId = [string]$cm.providerModelId
                    providerId = [string]$cm.providerId
                    providerName = [string]$cm.providerName
                    providerKind = [string]$cm.providerKind
                    isCloud = [bool]$cm.isCloud
                    isLocalLlama = [bool]$cm.isLocalLlama
                    isExternalLlama = [bool]$cm.isExternalLlama
                    backend = if ($cm.backend) { [string]$cm.backend } else { "cloud" }
                    shortName = [string]$cm.shortName
                    reason = [string]$cm.reason
                    title = if ($cm.isLocalLlama) { "$($cm.shortName) (llama-server)" } else { "$($cm.shortName) ($($cm.providerName))" }
                    badge = [string]$cm.badge
                    meta = [string]$cm.meta
                    color = [string]$cm.color
                    ctx = [int]$cm.ctx
                    modelMaxCtx = [int]$cm.modelMaxCtx
                    uncensored = $false
                    vision = [bool]$cm.vision
                    supportsThink = [bool]$cm.supportsThink
                    supportsTools = [bool]$cm.supportsTools
                    capabilities = @()
                    lastLoadOutcome = $null
                    sizeGb = 0
                    blockCount = 0
                    order = $ord
                    recommended = $false
                })
            }
        } catch {}
    }
    $backendOnlineM = switch ($primBM) {
        "llama-server"   { $llamaRunningM }
        "external-llama" { $extOnlineM }
        default          { $ollamaOnline }
    }
    $activeBackendLabelM = switch ($primBM) {
        "llama-server"   { "llama-server" }
        "external-llama" { if ($srvCfgFitL.externalLlama -and $srvCfgFitL.externalLlama.name) { [string]$srvCfgFitL.externalLlama.name } else { "External llama-server" } }
        default          { "Ollama" }
    }
    $sorted = @($models.ToArray() | Sort-Object -Property @{Expression={[int]$_.order}}, @{Expression={[string]$_.shortName}})
    return @{
        ollamaOnline        = $ollamaOnline
        llamaInstalled      = $llamaInstalledM
        llamaRunning        = $llamaRunningM
        llamaActiveModel    = $llamaActiveModelM
        externalLlamaOnline = $extOnlineM
        primaryBackend      = $primBM
        backendOnline       = $backendOnlineM
        activeBackendLabel  = $activeBackendLabelM
        localGgufModels     = [object[]]@($localGgufModels)
        models              = $sorted
    }
}

function global:Invoke-PullOllamaModelStream {
    param($State, $ClientStream, [string]$ModelName)
    $header = "HTTP/1.1 200 OK`r`n" +
              "Content-Type: application/x-ndjson; charset=utf-8`r`n" +
              "Cache-Control: no-cache, no-store, no-transform`r`n" +
              "X-Accel-Buffering: no`r`n" +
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
        $olBasePull = Get-OllamaBaseUrl -State $State
        $httpReq = [System.Net.HttpWebRequest]::Create("$olBasePull/api/pull")
        $httpReq.Method = "POST"
        $httpReq.ContentType = "application/json; charset=utf-8"
        $httpReq.Timeout = 1800000
        $httpReq.ReadWriteTimeout = 90000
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
        if ($State.ShowCacheLock) {
            [System.Threading.Monitor]::Enter($State.ShowCacheLock)
            try {
                $invKeys = @($State.ModelShowCache.Keys | Where-Object { $_ -like "*|$ModelName|*" })
                foreach ($ik in $invKeys) { $State.ModelShowCache.Remove($ik) | Out-Null }
            } finally { [System.Threading.Monitor]::Exit($State.ShowCacheLock) }
        }
        if ($httpReq) { try { $httpReq.Abort() } catch {} }
        if ($reader) { try { $reader.Close() } catch {} }
        if ($resp) { try { $resp.Close() } catch {} }
    }
}

function global:Invoke-UnloadAllOllamaModels {
    param($State)
    $unloaded = @()
    # Stop Onyx-managed native llama-server first if running
    if (Get-Command Stop-LlamaServerProcess -ErrorAction SilentlyContinue) {
        try {
            $wasModel = [string]$State.LlamaActiveModel
            $lsStop = Stop-LlamaServerProcess -State $State
            if ($lsStop -and $lsStop.stopped) {
                $unloaded += if ($wasModel) { "llama-server: $wasModel" } else { "llama-server" }
            }
        } catch {}
    }
    try {
        $olBaseUnl = Get-OllamaBaseUrl -State $State
        $psResp = Invoke-RestMethod -Uri "$olBaseUnl/api/ps" -Method GET -TimeoutSec 2
        if ($psResp -and $psResp.models) {
            foreach ($m in $psResp.models) {
                $mName = [string]$m.name
                if (-not $mName) { continue }
                try {
                    $bodyJson = (@{ model = $mName; messages = @(); keep_alive = 0 } | ConvertTo-Json -Compress)
                    Invoke-RestMethod -Uri "$olBaseUnl/api/chat" -Method POST -Body ([System.Text.Encoding]::UTF8.GetBytes($bodyJson)) -ContentType "application/json; charset=utf-8" -TimeoutSec 5 | Out-Null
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
# THREAD-SAFE PER-CHAT STORAGE (O(1) WRITES, LEGACY chats.json AUTO-MIGRATION)
# ==============================================================================
function global:Get-SafeChatFileName {
    param([string]$ChatId)
    $clean = ($ChatId -replace '[^a-zA-Z0-9._-]', '_')
    if (-not $clean) { $clean = "chat_" + (Get-Sha256Hex -Text $ChatId).Substring(0, 12) }
    if ($clean.Length -gt 120) { $clean = $clean.Substring(0, 80) + "_" + (Get-Sha256Hex -Text $ChatId).Substring(0, 16) }
    return "$clean.json"
}

function global:Ensure-ChatsMigratedLocked {
    param($State, [string]$ChatsDirOverride = "")
    $targetDir = if ($ChatsDirOverride) { $ChatsDirOverride } else { $State.ChatsDir }
    if (-not $targetDir) { return }
    if (-not (Test-Path $targetDir)) {
        New-Item -ItemType Directory -Path $targetDir -Force | Out-Null
    }
    if ($ChatsDirOverride) { return }
    if ($State.ChatsFile -and (Test-Path $State.ChatsFile)) {
        $raw = ""
        try { $raw = [System.IO.File]::ReadAllText($State.ChatsFile, [System.Text.Encoding]::UTF8) } catch {}
        $trimmed = ($raw -replace "^\uFEFF", "").Trim()
        if ($trimmed -and $trimmed -ne "[]") {
            try {
                $parsed = ConvertFrom-JsonLarge -JsonText $trimmed
                $legacy = @(Get-FlatChatsList -Node $parsed)
                $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
                foreach ($c in $legacy) {
                    $cid = [string]$c.id
                    if (-not $cid) { continue }
                    $dest = Join-Path $State.ChatsDir (Get-SafeChatFileName -ChatId $cid)
                    if (-not (Test-Path $dest)) {
                        $tmp = "$dest.tmp.$([System.Threading.Thread]::CurrentThread.ManagedThreadId)"
                        [System.IO.File]::WriteAllText($tmp, (ConvertTo-JsonLarge -InputObject $c), $utf8NoBom)
                        Move-Item -Path $tmp -Destination $dest -Force
                    }
                }
                Move-Item -Path $State.ChatsFile -Destination "$($State.ChatsFile).migrated" -Force -ErrorAction SilentlyContinue
                Write-AgentAuditLog -State $State -RemoteIp "local" -Action "CHATS_MIGRATED" -Target "$($legacy.Count) chat(s) -> data/chats/" -Ok $true
            } catch {
                try {
                    $bakPath = "$($State.ChatsFile).corrupt.$((Get-Date).ToString('yyyyMMddHHmmss'))"
                    Move-Item -Path $State.ChatsFile -Destination $bakPath -Force -ErrorAction SilentlyContinue
                    Write-AgentAuditLog -State $State -RemoteIp "local" -Action "CHATS_CORRUPT_BACKUP" -Target $bakPath -Ok $false
                } catch {}
            }
        }
    }
}

function global:Read-ChatsArrayInternal {
    param($State, [string]$ChatsDirOverride = "")
    $targetDir = if ($ChatsDirOverride) { $ChatsDirOverride } else { $State.ChatsDir }
    Ensure-ChatsMigratedLocked -State $State -ChatsDirOverride $ChatsDirOverride
    $out = New-Object System.Collections.ArrayList
    if ($targetDir -and (Test-Path $targetDir)) {
        $files = Get-ChildItem -Path $targetDir -Filter "*.json" -File -ErrorAction SilentlyContinue
        foreach ($f in $files) {
            try {
                $raw = [System.IO.File]::ReadAllText($f.FullName, [System.Text.Encoding]::UTF8)
                if ([string]::IsNullOrWhiteSpace($raw)) { continue }
                $obj = ConvertFrom-JsonLarge -JsonText $raw
                if ($obj -and $obj.id) { [void]$out.Add($obj) }
            } catch {
                try {
                    $bak = "$($f.FullName).corrupt.$((Get-Date).ToString('yyyyMMddHHmmss'))"
                    Move-Item -Path $f.FullName -Destination $bak -Force -ErrorAction SilentlyContinue
                    Write-AgentAuditLog -State $State -RemoteIp "local" -Action "CHAT_FILE_CORRUPT" -Target $f.Name -Ok $false
                } catch {}
            }
        }
    }
    if ($out.Count -le 1) { return @($out.ToArray()) }
    # Sort using plain .NET arrays so Dictionaries are never wrapped in PSObject (prevents JavaScriptSerializer circular ref error!)
    $items = $out.ToArray()
    $keys = New-Object double[] $items.Length
    for ($k = 0; $k -lt $items.Length; $k++) {
        $item = $items[$k]
        $tsVal = $null
        if ($item -is [System.Collections.IDictionary]) {
            if ($item.ContainsKey("updatedTs") -and $null -ne $item["updatedTs"]) { $tsVal = $item["updatedTs"] }
            elseif ($item.ContainsKey("updatedAt") -and $null -ne $item["updatedAt"]) { $tsVal = $item["updatedAt"] }
        } else {
            if ($null -ne $item.updatedTs) { $tsVal = $item.updatedTs }
            elseif ($null -ne $item.updatedAt) { $tsVal = $item.updatedAt }
        }
        try { $keys[$k] = if ($null -ne $tsVal) { [double]$tsVal } else { 0.0 } } catch { $keys[$k] = 0.0 }
    }
    [System.Array]::Sort($keys, $items)
    [System.Array]::Reverse($items)
    return $items
}

function global:Get-AllChatsLocked {
    param($State, [string]$ChatsDirOverride = "")
    [System.Threading.Monitor]::Enter($State.ChatsLock)
    try {
        return @(Read-ChatsArrayInternal -State $State -ChatsDirOverride $ChatsDirOverride)
    } finally {
        [System.Threading.Monitor]::Exit($State.ChatsLock)
    }
}

function global:Write-SingleChatFileAtomic {
    param($State, $ChatObj, [string]$ChatsDirOverride = "")
    $targetDir = if ($ChatsDirOverride) { $ChatsDirOverride } else { $State.ChatsDir }
    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    if (-not (Test-Path $targetDir)) {
        New-Item -ItemType Directory -Path $targetDir -Force | Out-Null
    }
    $dest = Join-Path $targetDir (Get-SafeChatFileName -ChatId ([string]$ChatObj.id))
    $tmp = "$dest.tmp.$([System.Threading.Thread]::CurrentThread.ManagedThreadId)"
    [System.IO.File]::WriteAllText($tmp, (ConvertTo-JsonLarge -InputObject $ChatObj), $utf8NoBom)
    Move-Item -Path $tmp -Destination $dest -Force
}

function global:Write-ChatsFileAtomic {
    param($State, [array]$ChatsArray, [string]$ChatsDirOverride = "")
    $targetDir = if ($ChatsDirOverride) { $ChatsDirOverride } else { $State.ChatsDir }
    Ensure-ChatsMigratedLocked -State $State -ChatsDirOverride $ChatsDirOverride
    $cleanList = @(Get-FlatChatsList -Node $ChatsArray)
    if ($cleanList.Count -eq 0) {
        if ($targetDir -and (Test-Path $targetDir)) {
            Get-ChildItem -Path $targetDir -Filter "*.json" -File -ErrorAction SilentlyContinue | Remove-Item -Force -ErrorAction SilentlyContinue
        }
        return
    }
    foreach ($c in $cleanList) {
        if ($c -and $c.id) { Write-SingleChatFileAtomic -State $State -ChatObj $c -ChatsDirOverride $ChatsDirOverride }
    }
}

function global:Save-SingleChatLocked {
    param($State, $ChatObj, [string]$ChatsDirOverride = "")
    if (-not $ChatObj -or [string]::IsNullOrWhiteSpace([string]$ChatObj.id)) { return $false }
    [System.Threading.Monitor]::Enter($State.ChatsLock)
    try {
        Ensure-ChatsMigratedLocked -State $State -ChatsDirOverride $ChatsDirOverride
        Write-SingleChatFileAtomic -State $State -ChatObj $ChatObj -ChatsDirOverride $ChatsDirOverride
        return $true
    } finally {
        [System.Threading.Monitor]::Exit($State.ChatsLock)
    }
}

function global:Remove-SingleChatLocked {
    param($State, [string]$ChatId, [string]$ChatsDirOverride = "")
    if ([string]::IsNullOrWhiteSpace($ChatId)) { return $false }
    $targetDir = if ($ChatsDirOverride) { $ChatsDirOverride } else { $State.ChatsDir }
    [System.Threading.Monitor]::Enter($State.ChatsLock)
    try {
        Ensure-ChatsMigratedLocked -State $State -ChatsDirOverride $ChatsDirOverride
        $dest = Join-Path $targetDir (Get-SafeChatFileName -ChatId $ChatId)
        if (Test-Path $dest) { Remove-Item -Path $dest -Force -ErrorAction SilentlyContinue }
        if ((-not $ChatsDirOverride) -and (Get-Command Remove-AgentNotesFile -ErrorAction SilentlyContinue)) { Remove-AgentNotesFile -State $State -ChatId $ChatId }
        return $true
    } finally {
        [System.Threading.Monitor]::Exit($State.ChatsLock)
    }
}

function global:Merge-BulkChatsLocked {
    param($State, [array]$IncomingChats, [string]$ChatsDirOverride = "")
    $targetDir = if ($ChatsDirOverride) { $ChatsDirOverride } else { $State.ChatsDir }
    [System.Threading.Monitor]::Enter($State.ChatsLock)
    try {
        Ensure-ChatsMigratedLocked -State $State -ChatsDirOverride $ChatsDirOverride
        foreach ($inc in @(Get-FlatChatsList -Node $IncomingChats)) {
            if (-not $inc.id) { continue }
            $dest = Join-Path $targetDir (Get-SafeChatFileName -ChatId ([string]$inc.id))
            $shouldWrite = $true
            if (Test-Path $dest) {
                try {
                    $ex = ConvertFrom-JsonLarge -JsonText ([System.IO.File]::ReadAllText($dest, [System.Text.Encoding]::UTF8))
                    $exTs = if ($ex -and $null -ne $ex.updatedTs) { [double]$ex.updatedTs } else { 0 }
                    $inTs = if ($null -ne $inc.updatedTs) { [double]$inc.updatedTs } else { 0 }
                    if ($inTs -lt $exTs) { $shouldWrite = $false }
                } catch {}
            }
            if ($shouldWrite) { Write-SingleChatFileAtomic -State $State -ChatObj $inc -ChatsDirOverride $ChatsDirOverride }
        }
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
        if (-not (Test-SecretEqual -A ([string]$Payload.pin) -B $savedPin)) {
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
            # PS 5.1 UTF-8 defaults prevent ANSI/UTF-16 corruption on Get-Content/Set-Content/Out-File
            $utf8Boot = "[Console]::InputEncoding = [Text.UTF8Encoding]::new(`$false); [Console]::OutputEncoding = [Text.UTF8Encoding]::new(`$false); `$OutputEncoding = [Console]::OutputEncoding; `$ProgressPreference = 'SilentlyContinue'; if (`$PSVersionTable.PSVersion.Major -lt 6) { `$PSDefaultParameterValues = @{ 'Get-Content:Encoding'='UTF8'; 'Set-Content:Encoding'='UTF8'; 'Add-Content:Encoding'='UTF8'; 'Out-File:Encoding'='UTF8' } }"
            $scriptBlock = "$utf8Boot; $cmd"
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
                # Kill full process tree (child python/node/msedge processes never remain orphaned)
                Stop-ProcessTree -Process $proc
                $partialOut = if ($outTask.IsCompleted) { $outTask.Result } else { "" }
                if ($partialOut.Length -gt 7000) { $partialOut = $partialOut.Substring(0, 7000) + "`n...[Truncated]..." }
                Write-AgentAuditLog -State $State -RemoteIp $RemoteIp -Action $action -Target $cmd -Ok $false
                return @{ ok = $false; exitCode = -1; output = ($partialOut + "`n[TIMEOUT after ${timeoutSec}s — process tree terminated]").Trim() }
            }
            $rawOut = $outTask.Result
            $errStr = Format-StderrText -ErrText $errTask.Result
            $combined = $rawOut
            if ($errStr) { $combined += "`n[STDERR]:`n" + $errStr }
            if ([string]::IsNullOrWhiteSpace($combined)) {
                $combined = if ($proc.ExitCode -eq 0) { "(Executed cleanly with no output. ExitCode: 0)" } else { "(Command failed with no output. ExitCode: $($proc.ExitCode))" }
            }
            # Spill large outputs (>7000 chars) to a temp capture file (cleaned after 24h) so agent can inspect via read_file
            $captureNote = ""
            if ($combined.Length -gt 7000) {
                try {
                    $capMax = [Math]::Min($combined.Length, 4194304) # 4 MB disk cap
                    $capPath = Join-Path $env:TEMP ("onyx_cmd_" + [guid]::NewGuid().ToString("N").Substring(0, 12) + ".txt")
                    [System.IO.File]::WriteAllText($capPath, $combined.Substring(0, $capMax), (New-Object System.Text.UTF8Encoding($false)))
                    $captureNote = "`n...[Truncated at 7000 chars. Full output ($capMax chars) saved to: $capPath]..."
                } catch {
                    $captureNote = "`n...[Truncated at 7000 chars]..."
                }
                $combined = $combined.Substring(0, 7000) + $captureNote
            }
            $ok = ($proc.ExitCode -eq 0)
            Write-AgentAuditLog -State $State -RemoteIp $RemoteIp -Action $action -Target $cmd -Ok $ok
            return @{ ok = $ok; exitCode = $proc.ExitCode; output = "EXITCODE=$($proc.ExitCode)`n$($combined.Trim())" }
        }
        elseif ($action -eq "list_dir") {
            $dir = if ([string]::IsNullOrWhiteSpace([string]$Payload.path)) { [Environment]::GetFolderPath("Desktop") } else { [string]$Payload.path }
            if (-not (Test-Path -LiteralPath $dir)) { return @{ ok = $false; output = "Directory not found: $dir" } }
            $rec = [bool]$Payload.recursive
            $flt = if ($Payload.filter) { [string]$Payload.filter } else { "*" }
            $items = Get-ChildItem -LiteralPath $dir -Filter $flt -Recurse:$rec -ErrorAction SilentlyContinue | Select-Object -First 150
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
            if ([string]::IsNullOrWhiteSpace($p)) {
                Write-AgentAuditLog -State $State -RemoteIp $RemoteIp -Action $action -Target $p -Ok $false
                return @{ ok = $false; validationError = $true; output = "Missing required 'path' parameter for read_file." }
            }
            if (Test-Path -LiteralPath $p -PathType Container) {
                Write-AgentAuditLog -State $State -RemoteIp $RemoteIp -Action $action -Target $p -Ok $false
                return @{ ok = $false; output = "Path is a directory, not a file. Use list_dir instead: $p" }
            }
            if (-not (Test-Path -LiteralPath $p -PathType Leaf)) {
                Write-AgentAuditLog -State $State -RemoteIp $RemoteIp -Action $action -Target $p -Ok $false
                return @{ ok = $false; output = "File not found: $p" }
            }
            $fi = Get-Item -LiteralPath $p
            # Reject binary files (NUL byte sniff on first 1024 bytes) & cap unsliced file reads at 10 MB (chatbox bounded-file-read pattern)
            $fsCheck = [System.IO.File]::OpenRead($p)
            $isBin = $false
            try {
                $sniff = New-Object byte[] ([Math]::Min(1024, [int][Math]::Min([int64]1024, $fsCheck.Length)))
                if ($sniff.Length -gt 0) {
                    $nr = $fsCheck.Read($sniff, 0, $sniff.Length)
                    for ($bi = 0; $bi -lt $nr; $bi++) { if ($sniff[$bi] -eq 0) { $isBin = $true; break } }
                }
            } finally { $fsCheck.Close(); $fsCheck.Dispose() }
            if ($isBin) { return @{ ok = $false; output = "Cannot read binary file as UTF-8 text: $p ($($fi.Length) bytes)." } }

            $hasSlice = ($null -ne $Payload.start_line -or $null -ne $Payload.end_line)
            if ((-not $hasSlice) -and $fi.Length -gt 10485760) {
                return @{ ok = $false; output = "File is too large for full read ($($fi.Length) bytes > 10 MB). Specify start_line and end_line." }
            }
            $sLine = if ($hasSlice -and $null -ne $Payload.start_line -and [int]$Payload.start_line -gt 0) { [int]$Payload.start_line } else { 1 }
            $eLine = if ($hasSlice -and $null -ne $Payload.end_line -and [int]$Payload.end_line -gt 0) { [int]$Payload.end_line } else { 0 }
            $sbOut = New-Object System.Text.StringBuilder
            $lineNo = 0; $collected = 0; $charBudget = 28000; $hitCap = $false
            $sr = New-Object System.IO.StreamReader($p, [System.Text.Encoding]::UTF8, $true)
            try {
                while ($null -ne ($ln = $sr.ReadLine())) {
                    $lineNo++
                    if ($hasSlice) {
                        if ($lineNo -lt $sLine) { continue }
                        if ($eLine -gt 0 -and $lineNo -gt $eLine) { break }
                    }
                    if ($sbOut.Length -lt $charBudget) {
                        if ($collected -gt 0) { [void]$sbOut.Append("`n") }
                        if ($hasSlice) { [void]$sbOut.Append("$lineNo`: $ln") } else { [void]$sbOut.Append($ln) }
                        $collected++
                    } else {
                        $hitCap = $true
                        if ($fi.Length -gt 2097152) { break }
                    }
                }
            } finally { $sr.Close(); $sr.Dispose() }
            if ($lineNo -eq 0) {
                $content = "File: $p (empty file)"
            } elseif ($hasSlice) {
                if ($sLine -gt $lineNo) {
                    $tailStart = if ($lineNo -le 60) { 1 } else { $lineNo - 24 }
                    $tailSb = New-Object System.Text.StringBuilder
                    $tNo = 0; $tCol = 0
                    $tsr = New-Object System.IO.StreamReader($p, [System.Text.Encoding]::UTF8, $true)
                    try {
                        while ($null -ne ($tln = $tsr.ReadLine())) {
                            $tNo++
                            if ($tNo -lt $tailStart) { continue }
                            if ($tCol -gt 0) { [void]$tailSb.Append("`n") }
                            [void]$tailSb.Append("$tNo`: $tln")
                            $tCol++
                        }
                    } finally { $tsr.Close(); $tsr.Dispose() }
                    Write-AgentAuditLog -State $State -RemoteIp $RemoteIp -Action $action -Target $p -Ok $true
                    return @{ ok = $true; output = "Requested start_line=$sLine exceeds file length ($lineNo lines) — showing lines $tailStart-$lineNo`:`n" + $tailSb.ToString() }
                }
                $endShown = if ($eLine -gt 0) { [Math]::Min($lineNo, $eLine) } else { $lineNo }
                $content = "File: $p (Lines $sLine-$endShown of $lineNo)`n" + $sbOut.ToString()
            } else {
                $content = "File: $p ($lineNo lines, $($fi.Length) bytes)`n`n" + $sbOut.ToString()
            }
            if ($hitCap) { $content += "`n...[Truncated; use start_line/end_line to inspect further]..." }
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
            if ([string]::IsNullOrWhiteSpace($htmlP) -or -not (Test-Path -LiteralPath $htmlP -PathType Leaf)) {
                return @{ ok = $false; output = "Source HTML not found: $htmlP" }
            }
            if ([string]::IsNullOrWhiteSpace($pdfP)) {
                $pdfP = [System.IO.Path]::ChangeExtension($htmlP, ".pdf")
            } elseif (Test-Path -LiteralPath $pdfP -PathType Container) {
                $pdfP = Join-Path $pdfP ([System.IO.Path]::GetFileNameWithoutExtension($htmlP) + ".pdf")
            }
            $pdfParent = Split-Path -Parent $pdfP
            if ($pdfParent -and -not (Test-Path -LiteralPath $pdfParent)) { New-Item -ItemType Directory -Force -Path $pdfParent | Out-Null }
            $browserExe = @(
                "${env:ProgramFiles(x86)}\Microsoft\Edge\Application\msedge.exe",
                "$env:ProgramFiles\Microsoft\Edge\Application\msedge.exe",
                "$env:ProgramFiles\Google\Chrome\Application\chrome.exe",
                "${env:ProgramFiles(x86)}\Google\Chrome\Application\chrome.exe"
            ) | Where-Object { Test-Path $_ } | Select-Object -First 1
            if (-not $browserExe) { return @{ ok = $false; output = "Microsoft Edge or Google Chrome is required for PDF export." } }
            $fileUri = ([uri](Resolve-Path -LiteralPath $htmlP).Path).AbsoluteUri
            $tmpProf = Join-Path $env:TEMP ("onyx_pdf_" + [guid]::NewGuid().ToString("N").Substring(0, 8))
            $tmpPdf = Join-Path $tmpProf "export.pdf"
            New-Item -ItemType Directory -Force -Path $tmpProf | Out-Null
            $timedOut = $false; $exitCode = -1; $p = $null; $errText = ""
            try {
                $psi = New-Object System.Diagnostics.ProcessStartInfo
                $psi.FileName = $browserExe
                $psi.Arguments = "--headless=new --disable-gpu --no-first-run --disable-extensions --no-pdf-header-footer --user-data-dir=`"$tmpProf`" --print-to-pdf=`"$tmpPdf`" `"$fileUri`""
                $psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true
                $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true
                $p = [System.Diagnostics.Process]::Start($psi)
                $outT = $p.StandardOutput.ReadToEndAsync()
                $errT = $p.StandardError.ReadToEndAsync()
                if (-not $p.WaitForExit(45000)) {
                    $timedOut = $true
                    Stop-ProcessTree -Process $p
                } else {
                    $exitCode = $p.ExitCode
                    [void]$errT.Wait(1000)
                    if ($errT.IsCompleted) { $errText = $errT.Result.Trim() }
                }
                # Under --headless=new, the launcher stub can exit 0 slightly before the child renderer finishes flushing export.pdf
                if (-not $timedOut) {
                    $pollEnd = [DateTime]::UtcNow.AddSeconds(20)
                    $lastSize = -1L; $stableSince = $null
                    while ([DateTime]::UtcNow -lt $pollEnd) {
                        if (Test-Path -LiteralPath $tmpPdf -PathType Leaf) {
                            $curSize = (Get-Item -LiteralPath $tmpPdf -ErrorAction SilentlyContinue).Length
                            if ($curSize -gt 0) {
                                if ($curSize -eq $lastSize) {
                                    if ($null -eq $stableSince) { $stableSince = [DateTime]::UtcNow }
                                    elseif (([DateTime]::UtcNow - $stableSince).TotalMilliseconds -ge 350) { break }
                                } else {
                                    $lastSize = $curSize; $stableSince = $null
                                }
                            }
                        }
                        Start-Sleep -Milliseconds 150
                    }
                }
                if ((-not $timedOut) -and (Test-Path -LiteralPath $tmpPdf -PathType Leaf) -and ((Get-Item -LiteralPath $tmpPdf).Length -gt 0)) {
                    Move-Item -LiteralPath $tmpPdf -Destination $pdfP -Force
                }
            } finally {
                if ($p) { try { $p.Dispose() } catch {} }
                if (Test-Path -LiteralPath $tmpProf) { Remove-Item -LiteralPath $tmpProf -Recurse -Force -ErrorAction SilentlyContinue }
            }
            if ($timedOut) { return @{ ok = $false; output = "PDF export timed out after 45s." } }
            if ((Test-Path -LiteralPath $pdfP -PathType Leaf) -and ((Get-Item -LiteralPath $pdfP).Length -gt 0)) {
                $kb = [Math]::Round((Get-Item -LiteralPath $pdfP).Length / 1024, 1)
                Write-AgentAuditLog -State $State -RemoteIp $RemoteIp -Action $action -Target "$pdfP ($kb KB)" -Ok $true
                return @{ ok = $true; output = "PDF exported: $pdfP ($kb KB)." }
            }
            $errHint = if ($errText) { " Detail: $($errText.Substring(0, [Math]::Min(240, $errText.Length)))" } else { "" }
            Write-AgentAuditLog -State $State -RemoteIp $RemoteIp -Action $action -Target "$pdfP (FAILED EC=$exitCode)" -Ok $false
            return @{ ok = $false; output = "PDF export failed (ExitCode: $exitCode).$errHint" }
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
            if ([string]::IsNullOrWhiteSpace($p) -or -not (Test-Path -LiteralPath $p)) { return @{ ok = $false; output = "Path not found: $p" } }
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
    if ([string]::IsNullOrWhiteSpace($ThinkText) -or $ThinkText.Length -lt 320) { return $false }
    $tail = if ($ThinkText.Length -gt 1800) { $ThinkText.Substring($ThinkText.Length - 1800) } else { $ThinkText }
    # Catch degenerate character-spam runs (e.g. "!!!!!!!!!!!!!!!!!!" or "..................")
    if ($tail -match '(.)\1{20,}') { return $true }
    $lines = @($tail -split "(?:\r?\n|[.;!?]+\s+)" | ForEach-Object {
        ($_ -replace '^\s*(?:\d+[.)]|[-*•])\s+', '' -replace '\s+', ' ').Trim().ToLowerInvariant()
    } | Where-Object { $_.Length -ge 32 })
    if ($lines.Count -lt 4) { return $false }
    # Use up to 200 chars so lines sharing a long Windows path prefix never falsely collide!
    $counts = @{}
    $prevK = ""; $consec = 0
    foreach ($l in $lines) {
        $k = if ($l.Length -gt 200) { $l.Substring(0, 200) } else { $l }
        if ($k -eq $prevK) { $consec++ } else { $prevK = $k; $consec = 1 }
        if ($consec -ge 3) { return $true }
        if ($counts.ContainsKey($k)) { $counts[$k]++ } else { $counts[$k] = 1 }
        if ($counts[$k] -ge 4) { return $true }
    }
    return $false
}

function global:Repair-ConversationToolSequence {
    param([array]$Messages)
    # Remove orphan role='tool' messages and close dangling assistant.tool_calls preserving tool_call_id/tool_name
    $list = @($Messages)
    if ($list.Count -eq 0) { return @() }
    $out = New-Object System.Collections.ArrayList
    $pendingMeta = New-Object System.Collections.ArrayList
    for ($i = 0; $i -lt $list.Count; $i++) {
        $m = $list[$i]
        if ($null -eq $m) { continue }
        $role = [string]$m.role
        $tcs = if ($m.tool_calls) { @($m.tool_calls) } else { @() }

        if ($role -eq "tool") {
            if ($pendingMeta.Count -le 0) { continue } # drop orphan tool result
            [void]$out.Add($m)
            $pendingMeta.RemoveAt(0)
            continue
        }

        if ($pendingMeta.Count -gt 0) {
            foreach ($pm in $pendingMeta) {
                $syn = @{ role = "tool"; content = "[Tool execution was interrupted before completion.]" }
                if ($pm.id) { $syn.tool_call_id = [string]$pm.id }
                if ($pm.name) { $syn.tool_name = [string]$pm.name }
                [void]$out.Add($syn)
            }
            $pendingMeta.Clear()
        }

        # Merge consecutive non-tool assistant messages so chat templates (Qwen3/Gemma/Mistral) never drift!
        if ($role -eq "assistant" -and $tcs.Count -eq 0 -and $out.Count -gt 0 -and $out[$out.Count - 1].role -eq "assistant" -and (-not $out[$out.Count - 1].tool_calls)) {
            $prevC = ([string]$out[$out.Count - 1].content).Trim()
            $curC = ([string]$m.content).Trim()
            # Drop tiny pure stop-stub duplicates like "*(Stopped)*" when merging
            if ($curC -match '^\*\((?:Stopped|Cancelled|Parado)[^)]*\)\*$') { continue }
            if ($prevC -match '^\*\((?:Stopped|Cancelled|Parado)[^)]*\)\*$') {
                $out[$out.Count - 1] = $m
            } elseif ($curC) {
                $merged = @{ role = "assistant"; content = $(if ($prevC) { "$prevC`n`n$curC" } else { $curC }) }
                $out[$out.Count - 1] = $merged
            }
            continue
        }

        [void]$out.Add($m)
        if ($role -eq "assistant" -and $tcs.Count -gt 0) {
            foreach ($tc in $tcs) {
                $tcId = if ($tc -is [System.Collections.IDictionary] -and $tc["id"]) { [string]$tc["id"] } elseif ($tc.id) { [string]$tc.id } else { "" }
                $fnObj = if ($tc -is [System.Collections.IDictionary]) { $tc["function"] } else { $tc.function }
                $fnNm = if ($fnObj -is [System.Collections.IDictionary] -and $fnObj["name"]) { [string]$fnObj["name"] } elseif ($fnObj -and $fnObj.name) { [string]$fnObj.name } else { "" }
                [void]$pendingMeta.Add(@{ id = $tcId; name = $fnNm })
            }
        }
    }
    if ($pendingMeta.Count -gt 0) {
        foreach ($pm in $pendingMeta) {
            $syn = @{ role = "tool"; content = "[Tool execution was interrupted before completion.]" }
            if ($pm.id) { $syn.tool_call_id = [string]$pm.id }
            if ($pm.name) { $syn.tool_name = [string]$pm.name }
            [void]$out.Add($syn)
        }
    }
    return @($out.ToArray())
}

function global:Get-PromptContextBreakdown {
    param(
        [array]$Messages = @(),
        [array]$ToolSchemas = @(),
        [int]$ContextLimit = 12288,
        [int]$ToolTokensOverride = -1
    )
    $sysChars = 0
    $ragChars = 0
    $histChars = 0
    $imgTok = 0
    foreach ($m in @($Messages)) {
        if (-not $m) { continue }
        $role = if ($m -is [System.Collections.IDictionary]) { [string]$m["role"] } else { [string]$m.role }
        $content = if ($m -is [System.Collections.IDictionary]) { [string]$m["content"] } else { [string]$m.content }
        $tCalls = if ($m -is [System.Collections.IDictionary]) { $m["tool_calls"] } else { $m.tool_calls }
        $imgs = if ($m -is [System.Collections.IDictionary]) { $m["images"] } else { $m.images }
        $cLen = $content.Length
        if ($role -eq "system") {
            $sysChars += $cLen
        } else {
            if ($content -match '(?s)(\[(?:WORKSPACE SOURCES[^\r\n]*|WEB\s+[^\]]*)\].*?)(?:\r?\n\r?\n---\r?\n|$)') {
                $rLen = $Matches[1].Length
                $ragChars += $rLen
                $histChars += [Math]::Max(0, $cLen - $rLen)
            } else {
                $histChars += $cLen
            }
            if ($tCalls -and @($tCalls).Count -gt 0) {
                try { $histChars += (ConvertTo-JsonLarge -InputObject $tCalls).Length } catch { $histChars += 256 }
            }
        }
        if ($imgs -and @($imgs).Count -gt 0) { $imgTok += (@($imgs).Count * 250) }
    }
    $toolTokens = 0
    if ($ToolTokensOverride -ge 0) {
        $toolTokens = $ToolTokensOverride
    } elseif ($ToolSchemas -and @($ToolSchemas).Count -gt 0) {
        try { $toolTokens = [int][Math]::Ceiling((ConvertTo-JsonLarge -InputObject $ToolSchemas).Length / 3.4) } catch { $toolTokens = @($ToolSchemas).Count * 200 }
    }
    $sysTok = [int][Math]::Ceiling($sysChars / 3.4)
    $ragTok = [int][Math]::Ceiling($ragChars / 3.4)
    $histTok = [int][Math]::Ceiling($histChars / 3.4) + $imgTok
    $totalTok = $sysTok + $ragTok + $histTok + $toolTokens
    $lim = [Math]::Max(1, [int]$ContextLimit)
    $pct = [int][Math]::Round(($totalTok * 100.0) / $lim)
    return @{
        systemTokens  = $sysTok
        ragTokens     = $ragTok
        historyTokens = $histTok
        toolTokens    = $toolTokens
        totalTokens   = $totalTok
        contextLimit  = $lim
        pct           = $pct
    }
}

function global:Invoke-CompactMessagesForContext {
    param([array]$Messages, [int]$ContextLimit = 12288, [int]$ReserveTokens = 1600, [ref]$CompactionInfo = $null)
    $list = @($Messages)
    if ($list.Count -le 8) {
        if ($CompactionInfo) { $CompactionInfo.Value = @{ compacted = $false; droppedMessages = 0; beforeTokens = 0; afterTokens = 0 } }
        return $list
    }
    $budgetChars = [int][Math]::Max(4000, (($ContextLimit - $ReserveTokens) * 3.1))

    # Strip old image payloads beyond the last 2 turns (preserving tool_call_id!)
    $cloned = New-Object System.Collections.ArrayList
    for ($i = 0; $i -lt $list.Count; $i++) {
        $m = $list[$i]
        $item = @{ role = [string]$m.role; content = [string]$m.content }
        if ($m.tool_name) { $item.tool_name = [string]$m.tool_name }
        if ($m.tool_call_id) { $item.tool_call_id = [string]$m.tool_call_id }
        if ($m.tool_calls) { $item.tool_calls = @($m.tool_calls) }
        if ($m.images -and @($m.images).Count -gt 0 -and $i -ge ($list.Count - 2)) {
            $item.images = @($m.images)
        }
        [void]$cloned.Add($item)
    }

    function Get-TotalMsgChars($arr) {
        $sum = 0
        foreach ($x in $arr) {
            $sum += ([string]$x.content).Length
            if ($x.tool_calls -and @($x.tool_calls).Count -gt 0) {
                try { $sum += (ConvertTo-JsonLarge -InputObject $x.tool_calls).Length } catch { $sum += 256 }
            }
        }
        return $sum
    }

    $beforeChars = Get-TotalMsgChars $cloned
    if ($beforeChars -le $budgetChars) {
        if ($CompactionInfo) {
            $bt = [int][Math]::Ceiling($beforeChars / 3.4)
            $CompactionInfo.Value = @{ compacted = $false; droppedMessages = 0; beforeTokens = $bt; afterTokens = $bt }
        }
        return @($cloned.ToArray())
    }

    # Keep system messages at head + last ~6 messages aligned strictly on a non-tool boundary
    $head = New-Object System.Collections.ArrayList
    $bodyStart = 0
    while ($bodyStart -lt $cloned.Count -and $cloned[$bodyStart].role -eq "system") {
        [void]$head.Add($cloned[$bodyStart])
        $bodyStart++
    }
    $tailCount = [Math]::Min(6, $cloned.Count - $bodyStart)
    $tailStart = $cloned.Count - $tailCount
    while ($tailStart -gt $bodyStart -and $cloned[$tailStart].role -eq "tool") { $tailStart-- }
    if ($tailStart -le $bodyStart) {
        if ($CompactionInfo) {
            $bt = [int][Math]::Ceiling($beforeChars / 3.4)
            $CompactionInfo.Value = @{ compacted = $false; droppedMessages = 0; beforeTokens = $bt; afterTokens = $bt }
        }
        return @($cloned.ToArray())
    }

    # Build a compact summary note merged into index-0 system prompt (never mid-conversation role='system')
    $summaryLines = New-Object System.Collections.ArrayList
    $maxOldSummaryChars = [int][Math]::Max(1200, ($budgetChars * 0.25))
    $usedSummary = 0
    for ($i = $bodyStart; $i -lt $tailStart; $i++) {
        $om = $cloned[$i]
        $snippet = ([string]$om.content -replace '\s+', ' ').Trim()
        if ($snippet.Length -gt 240) { $snippet = $snippet.Substring(0, 240) + "..." }
        if (-not $snippet) { continue }
        $ln = "[$($om.role)] $snippet"
        if (($usedSummary + $ln.Length) -gt $maxOldSummaryChars) {
            [void]$summaryLines.Add("... (earlier turns compacted to stay within context window)")
            break
        }
        [void]$summaryLines.Add($ln)
        $usedSummary += $ln.Length
    }

    $result = New-Object System.Collections.ArrayList
    $sumText = if ($summaryLines.Count -gt 0) { "[COMPACTED EARLIER CONVERSATION]:`n" + ($summaryLines -join "`n") } else { "" }
    if ($head.Count -gt 0 -and $sumText) {
        $firstSys = @{ role = "system"; content = (([string]$head[0].content) + "`n`n" + $sumText).Trim() }
        [void]$result.Add($firstSys)
        for ($hi = 1; $hi -lt $head.Count; $hi++) { [void]$result.Add($head[$hi]) }
    } else {
        foreach ($h in $head) { [void]$result.Add($h) }
        if ($sumText) { [void]$result.Add(@{ role = "system"; content = $sumText }) }
    }
    for ($i = $tailStart; $i -lt $cloned.Count; $i++) { [void]$result.Add($cloned[$i]) }
    $finalSeq = @(Repair-ConversationToolSequence -Messages @($result.ToArray()))
    if ($CompactionInfo) {
        $afterChars = Get-TotalMsgChars $finalSeq
        $droppedCount = [Math]::Max(0, $tailStart - $bodyStart)
        $CompactionInfo.Value = @{
            compacted       = ($droppedCount -gt 0 -or $afterChars -lt $beforeChars)
            droppedMessages = $droppedCount
            beforeTokens    = [int][Math]::Ceiling($beforeChars / 3.4)
            afterTokens     = [int][Math]::Ceiling($afterChars / 3.4)
        }
    }
    return $finalSeq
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
              "Cache-Control: no-cache, no-store, no-transform`r`n" +
              "X-Accel-Buffering: no`r`n" +
              "X-Content-Type-Options: nosniff`r`n" +
              "Connection: close`r`n`r`n"
    $hb = [System.Text.Encoding]::ASCII.GetBytes($header)
    $ClientStream.Write($hb, 0, $hb.Length)
    $ClientStream.Flush()

    $sys = Get-SystemHardwareProfile -State $State
    $reqObj = ConvertFrom-JsonLarge -JsonText $RequestBodyJson
    $isAgentActive = if ($AllowAgent) { [bool]$reqObj.agentEnabled } else { $false }
    $targetModel = [string]$reqObj.model
    $requestId = if ($reqObj.requestId) { ([string]$reqObj.requestId).Trim() } else { "" }

    if ((-not $AllowUncensored) -and ($targetModel -match 'uncensored|abliterated')) {
        $dj = (@{ error = "Guest mode: uncensored models are disabled by the administrator."; done = $true } | ConvertTo-Json -Compress)
        $db = [System.Text.Encoding]::UTF8.GetBytes($dj + "`n")
        $ClientStream.Write($db, 0, $db.Length); $ClientStream.Flush()
        return
    }

    # Resolve real capabilities from Ollama /api/tags + cached /api/show
    $availAll = Get-AvailableModels -State $State -AllowUncensored $AllowUncensored
    $activeMeta = $availAll.models | Where-Object { $_.id -eq $targetModel } | Select-Object -First 1

    # Dynamic vision auto-routing: if an image is attached and current model lacks vision, route to an installed vision model
    $hasImages = $false
    foreach ($m in @($reqObj.messages)) {
        if ($m.images -and @($m.images).Count -gt 0) { $hasImages = $true; break }
    }
    $targetHasVision = if ($activeMeta) { [bool]$activeMeta.vision } else { ($targetModel -match 'vl|vision|gemma3:(4|12|27)b|gemma4|llava|minicpm-v|pixtral|qwen3\.5|moondream|llama4') }
    if ($hasImages -and (-not $targetHasVision)) {
        $visModel = $availAll.models | Where-Object { $_.vision -eq $true } | Select-Object -First 1
        if ($visModel -and $visModel.id) {
            $targetModel = [string]$visModel.id
            $activeMeta = $visModel
        }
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

    $supportsThinking = if ($activeMeta) { [bool]$activeMeta.supportsThink } else { ($targetModel -match 'qwen3|deepseek-r1|gpt-oss|gemma4|think|qwq|magistral') -and ($targetModel -notmatch 'qwen2\.5-coder|qwen25-coder|ministral') }
    $supportsNativeTools = if ($activeMeta -and $null -ne $activeMeta.supportsTools) { [bool]$activeMeta.supportsTools } else { $true }
    $isGptOss = ($targetModel -match 'gpt-oss')
    $modelCtxLimit = if ($activeMeta -and $activeMeta.ctx -gt 0) { [int]$activeMeta.ctx } else { [int]$sys.defaultCtx }
    # Allow Admin/local to tune num_ctx per model (savedCtx) or per request (options.num_ctx), clamped safely; ignore Guest overrides
    if ($AllowAgent) {
        $reqCtxVal = 0
        if ($reqObj.options -and $null -ne $reqObj.options.num_ctx) {
            try { $reqCtxVal = [int]$reqObj.options.num_ctx } catch {}
        } elseif ($activeMeta -and $activeMeta.savedCtx -and [int]$activeMeta.savedCtx -ge 2048) {
            $reqCtxVal = [int]$activeMeta.savedCtx
        } else {
            $srvCfgCtx = Get-ServerSettings -State $State
            if ($srvCfgCtx.modelContexts -and $srvCfgCtx.modelContexts.ContainsKey($targetModel)) {
                $reqCtxVal = [int]$srvCfgCtx.modelContexts[$targetModel]
            }
        }
        if ($reqCtxVal -gt 0) {
            $hardMax = if ($activeMeta -and $activeMeta.modelMaxCtx -gt 0) { [Math]::Min([int]$activeMeta.modelMaxCtx, 131072) } else { 65536 }
            $adminMaxCtx = [Math]::Max($modelCtxLimit, $hardMax)
            $modelCtxLimit = [Math]::Max(2048, [Math]::Min($adminMaxCtx, $reqCtxVal))
        }
    }

    $thinkModeStr = if ($reqObj.thinkMode) { ([string]$reqObj.thinkMode).ToLowerInvariant() }
        elseif ($null -ne $reqObj.thinkEnabled -and [bool]$reqObj.thinkEnabled) { "on" }
        else { "off" }
    $isThinkEnabled = if (-not $supportsThinking) { $false } elseif ($thinkModeStr -in @("on", "expanded", "deep")) { $true } else { $false }
    $chatThinkCap = if ($modelCtxLimit -le 8192) { 2000 } else { 4000 }
    $effectiveMaxThink = if ($isAgentActive) { [Math]::Min([Math]::Max($MaxThinkTokens, 1600), 2400) }
        elseif ($thinkModeStr -in @("on", "expanded", "deep")) { $chatThinkCap }
        else { $MaxThinkTokens }

    foreach ($m in @($reqObj.messages)) {
        if ($m.role -eq "assistant" -and $m.content) {
            $cleaned = [regex]::Replace([string]$m.content, '(?is)<think>[\s\S]*?(?:</think>|$)', '')
            $cleaned = [regex]::Replace($cleaned, '(?im)\[(?:SYSTEM OVERRIDE|Repetitive reasoning interrupted)[^\]]*\]\s*', '')
            Set-JsonProp -Obj $m -Key "content" -Value $cleaned.Trim()
        }
    }

    # Repair dangling/orphan tool call sequences before upstream inference (prevents HTTP 500s)
    $repairedSeq = @(Repair-ConversationToolSequence -Messages @($reqObj.messages))
    $activeToolsForBd = if ($isAgentActive -and $supportsNativeTools) {
        if ($global:AgentToolsSchemaV2) { $global:AgentToolsSchemaV2 } else { $global:AgentToolsSchema }
    } else { @() }
    $preBd = Get-PromptContextBreakdown -Messages $repairedSeq -ToolSchemas $activeToolsForBd -ContextLimit $modelCtxLimit
    # Compact older context above ~80% budget without modifying saved chat history — and warn visibly in chat!
    $compInfo = $null
    $compactedSeq = @(Invoke-CompactMessagesForContext -Messages $repairedSeq -ContextLimit $modelCtxLimit -ReserveTokens $(if ($isAgentActive) { 2200 } else { 1200 }) -CompactionInfo ([ref]$compInfo))
    $wasCompacted = [bool]($compInfo -and $compInfo.compacted)
    if ($wasCompacted -or $preBd.pct -ge 80) {
        try {
            $cwObj = @{
                context_warning = @{
                    severity        = if ($wasCompacted -or $preBd.pct -ge 95) { "critical" } else { "warning" }
                    compacted       = $wasCompacted
                    droppedMessages = if ($compInfo) { [int]$compInfo.droppedMessages } else { 0 }
                    estTokens       = [int]$preBd.totalTokens
                    afterTokens     = if ($compInfo -and $compInfo.afterTokens -gt 0) { [int]$compInfo.afterTokens } else { [int]$preBd.totalTokens }
                    contextLimit    = [int]$modelCtxLimit
                    pct             = [int]$preBd.pct
                    breakdown       = @{
                        system  = [int]$preBd.systemTokens
                        history = [int]$preBd.historyTokens
                        rag     = [int]$preBd.ragTokens
                        tools   = [int]$preBd.toolTokens
                    }
                }
                done = $false
            }
            $cwBytes = [System.Text.Encoding]::UTF8.GetBytes(($cwObj | ConvertTo-Json -Depth 5 -Compress) + "`n")
            $ClientStream.Write($cwBytes, 0, $cwBytes.Length); $ClientStream.Flush()
        } catch {}
    }
    Set-JsonProp -Obj $reqObj -Key "messages" -Value $compactedSeq

    if ($isAgentActive) {
        $modeStr = if ($reqObj.agentMode -in @("plan","turbo","confirm")) { [string]$reqObj.agentMode } else { "confirm" }
        $injectedPrompt = if (Get-Command Get-DynamicAgentSystemPromptV2 -ErrorAction SilentlyContinue) {
            Get-DynamicAgentSystemPromptV2 -State $State -AgentMode $modeStr -UseNativeTools $supportsNativeTools
        } else {
            Get-DynamicAgentSystemPrompt -State $State -AgentMode $modeStr -UseNativeTools $supportsNativeTools
        }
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

    function Start-UpstreamOllamaStream($BodyObj, [bool]$ThinkingActive = $false, [bool]$IncludeTools = $true, [int]$CtxOverride = 0) {
        $mName = [string]$BodyObj.model
        $mSupportsThink = if ($activeMeta -and $mName -eq $activeMeta.id) { [bool]$activeMeta.supportsThink } else { ($mName -match 'qwen3|deepseek-r1|gpt-oss|gemma4|think|qwq|magistral') -and ($mName -notmatch 'qwen2\.5-coder|qwen25-coder|ministral') }
        $mSupportsTools = if ($activeMeta -and $mName -eq $activeMeta.id -and $null -ne $activeMeta.supportsTools) { [bool]$activeMeta.supportsTools } else { $supportsNativeTools }
        $mIsGptOss = ($mName -match 'gpt-oss')
        $effCtx = if ($CtxOverride -gt 0) { [Math]::Max(2048, [Math]::Min($modelCtxLimit, $CtxOverride)) } else { $modelCtxLimit }

        $promptChars = 0
        foreach ($pm in @($BodyObj.messages)) {
            $promptChars += ([string]$pm.content).Length
            if ($pm.tool_calls) { try { $promptChars += (ConvertTo-JsonLarge -InputObject $pm.tool_calls).Length } catch { $promptChars += 256 } }
        }
        $schemaOverhead = if ($isAgentActive -and $IncludeTools -and $mSupportsTools) { 1800 } else { 350 }
        $estPromptTok = [int][math]::Ceiling($promptChars / 3.4) + $schemaOverhead
        $baseMaxPred = if ($effCtx -le 8192) { 2048 } elseif ($effCtx -le 12288) { 4096 } else { 6144 }
        $safeNumPredict = [Math]::Max(512, [Math]::Min($baseMaxPred, $effCtx - $estPromptTok - 256))

        $opts = @{ num_ctx = $effCtx; num_predict = $safeNumPredict }
        if ((-not $ThinkingActive) -and ($mName -match 'qwen3')) {
            $opts.temperature = 0.70; $opts.top_p = 0.80; $opts.top_k = 20; $opts.repeat_penalty = 1.0
        }
        $srvCfgRt = Get-ServerSettings -State $State
        $rt = if ($srvCfgRt -and $srvCfgRt.runtimeOpts) { $srvCfgRt.runtimeOpts } else { Get-DefaultRuntimeOpts }
        if ($rt.numGpu -ge 0) { $opts.num_gpu = [int]$rt.numGpu }
        if ($rt.numThread -gt 0) { $opts.num_thread = [int]$rt.numThread }
        if ($null -ne $rt.topP) { $opts.top_p = [double]$rt.topP }
        if ($null -ne $rt.topK) { $opts.top_k = [int]$rt.topK }
        if ($null -ne $rt.repeatPenalty) { $opts.repeat_penalty = [double]$rt.repeatPenalty }
        if ($null -ne $rt.minP) { $opts.min_p = [double]$rt.minP }
        if ($null -ne $rt.seed) { $opts.seed = [int]$rt.seed }
        if ($BodyObj.options -and $null -ne $BodyObj.options.temperature) { $opts.temperature = [double]$BodyObj.options.temperature }
        if ($AllowAgent -and $BodyObj.options) {
            if ($null -ne $BodyObj.options.num_gpu) { try { $ng = [int]$BodyObj.options.num_gpu; if ($ng -ge 0) { $opts.num_gpu = $ng } } catch {} }
            if ($null -ne $BodyObj.options.num_thread) { try { $nt = [int]$BodyObj.options.num_thread; if ($nt -gt 0) { $opts.num_thread = $nt } } catch {} }
            if ($null -ne $BodyObj.options.top_p) { try { $opts.top_p = [double]$BodyObj.options.top_p } catch {} }
            if ($null -ne $BodyObj.options.top_k) { try { $opts.top_k = [int]$BodyObj.options.top_k } catch {} }
            if ($null -ne $BodyObj.options.repeat_penalty) { try { $opts.repeat_penalty = [double]$BodyObj.options.repeat_penalty } catch {} }
            if ($null -ne $BodyObj.options.min_p) { try { $opts.min_p = [double]$BodyObj.options.min_p } catch {} }
            if ($null -ne $BodyObj.options.seed) { try { $opts.seed = [int]$BodyObj.options.seed } catch {} }
        }

        $ollamaPayload = @{ model = [string]$BodyObj.model; messages = @($BodyObj.messages); options = $opts; stream = $true }
        if ($rt.keepAlive -eq "-1") { $ollamaPayload.keep_alive = -1 }
        elseif ($rt.keepAlive -eq "0") { $ollamaPayload.keep_alive = 0 }
        elseif ($rt.keepAlive) { $ollamaPayload.keep_alive = [string]$rt.keepAlive }
        if ($mSupportsThink) {
            $ollamaPayload.think = if ($mIsGptOss) { if ($ThinkingActive) { $true } else { "low" } } else { $ThinkingActive }
        }
        if ($isAgentActive -and $IncludeTools -and $mSupportsTools) {
            $ollamaPayload.tools = if ($global:AgentToolsSchemaV2) { $global:AgentToolsSchemaV2 } else { $global:AgentToolsSchema }
        }

        $pb = [System.Text.Encoding]::UTF8.GetBytes((ConvertTo-JsonLarge -InputObject $ollamaPayload))
        $olBaseChat = Get-OllamaBaseUrl -State $State
        $httpReq = [System.Net.HttpWebRequest]::Create("$olBaseChat/api/chat")
        $httpReq.Method = "POST"
        $httpReq.ContentType = "application/json; charset=utf-8"
        $httpReq.Timeout = 240000
        $httpReq.ReadWriteTimeout = 180000

        if ($requestId) {
            $ownerTag = if ($AllowAgent) { "admin" } else { "guest" }
            $allowed = Register-ActiveChatStream -State $State -RequestId $requestId -HttpRequest $httpReq -OwnerScope $ownerTag
            if (-not $allowed) { throw [System.OperationCanceledException]::new("Stream cancelled before upstream start.") }
        }
        $rs = $httpReq.GetRequestStream(); $rs.Write($pb, 0, $pb.Length); $rs.Close()
        return @{ Request = $httpReq; Response = $httpReq.GetResponse() }
    }

    $thinkTokenCount = 0
    $accumulatedThink = New-Object System.Text.StringBuilder
    $inContentTagThink = $false
    $hasStartedRealContent = $false
    $loopBroken = $false
    $clientDisconnected = $false

    $primaryDone = $false
    for ($pAttempt = 1; $pAttempt -le 2 -and -not $primaryDone; $pAttempt++) {
        $upstream = $null; $reader = $null
        $streamedAnyChunk = $false
        $pCtx = if ($pAttempt -eq 1) { 0 } else { [Math]::Max(4096, [int]($modelCtxLimit * 0.72)) }
        try {
            $upstream = Start-UpstreamOllamaStream -BodyObj $reqObj -ThinkingActive $isThinkEnabled -IncludeTools $isAgentActive -CtxOverride $pCtx
            Record-ModelLoadOutcome -State $State -ModelName $targetModel -Status "loaded" -ErrorText ""
            $reader = New-Object System.IO.StreamReader($upstream.Response.GetResponseStream(), [System.Text.Encoding]::UTF8)
            while (-not $reader.EndOfStream) {
                $line = $reader.ReadLine()
                if ([string]::IsNullOrWhiteSpace($line)) { continue }
                $streamedAnyChunk = $true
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
            $primaryDone = $true
        } catch {
            $loopBroken = $false
            $isCancelled = $false
            $curEx = $_.Exception; $exDepth = 0
            while ($curEx -and $exDepth -lt 8) {
                if ($curEx -is [System.OperationCanceledException]) { $isCancelled = $true; break }
                if ($curEx -is [System.Net.WebException] -and $curEx.Status -eq [System.Net.WebExceptionStatus]::RequestCanceled) { $isCancelled = $true; break }
                $curEx = $curEx.InnerException; $exDepth++
            }
            if ($isCancelled) {
                $clientDisconnected = $true
                $primaryDone = $true
            } else {
                $errInfo = Get-WebExceptionDetails -Exception $_.Exception
                if ((-not $streamedAnyChunk) -and $pAttempt -eq 1 -and ($errInfo.StatusCode -in @(500, 502, 503) -or $errInfo.Message -match '500|503|runner|terminated|busy')) {
                    Start-Sleep -Milliseconds 1500
                    continue
                }
                $errMsg = $errInfo.Message
                Record-ModelLoadOutcome -State $State -ModelName $targetModel -Status "failed" -ErrorText $errMsg
                if ($isAgentActive -and ($errInfo.StatusCode -eq 500 -or $errMsg -match '500|parse|tool')) {
                    $detailHint = if ($errMsg -and $errMsg -notmatch '^\s*(Exception calling|The remote server returned an error|O servidor remoto)') { " [Detail: $errMsg]" } else { "" }
                    $errMsg = "Ollama tool parser returned HTTP 500 (usually a single write_file call was too large, context overflowed, or runner crashed). Try splitting into smaller files or switching models.$detailHint"
                }
                try {
                    $ej = (@{ error = "Ollama error: $errMsg"; done = $true } | ConvertTo-Json -Compress)
                    $eb = [System.Text.Encoding]::UTF8.GetBytes($ej + "`n")
                    $ClientStream.Write($eb, 0, $eb.Length); $ClientStream.Flush()
                } catch { $clientDisconnected = $true }
                $primaryDone = $true
            }
        } finally {
            if ($requestId) { Unregister-ActiveChatStream -State $State -RequestId $requestId }
            if ($upstream -and $upstream.Request) { try { $upstream.Request.Abort() } catch {} }
            if ($reader) { try { $reader.Close() } catch {} }
            if ($upstream -and $upstream.Response) { try { $upstream.Response.Close() } catch {} }
        }
    }

    if ($loopBroken -and -not $clientDisconnected) {
        $noticeText = "`n`n[Repetitive reasoning interrupted. Switching to direct response...]`n"
        try {
            $ov = (@{ message = @{ role = "assistant"; thinking = $noticeText; content = "" }; done = $false } | ConvertTo-Json -Compress)
            $nb = [System.Text.Encoding]::UTF8.GetBytes($ov + "`n")
            $ClientStream.Write($nb, 0, $nb.Length); $ClientStream.Flush()
        } catch { return }
        Start-Sleep -Milliseconds 650
        $fallbackDone = $false
        for ($attempt = 1; $attempt -le 3 -and -not $fallbackDone; $attempt++) {
            $upstream2 = $null; $reader2 = $null
            $fbCtx = if ($attempt -eq 1) { 0 } elseif ($attempt -eq 2) { [Math]::Max(4096, [int]($modelCtxLimit * 0.70)) } else { [Math]::Max(4096, [int]($modelCtxLimit * 0.50)) }
            $fbTools = if ($attempt -lt 3) { $isAgentActive } else { $false }
            try {
                $upstream2 = Start-UpstreamOllamaStream -BodyObj $reqObj -ThinkingActive $false -IncludeTools $fbTools -CtxOverride $fbCtx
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
                $isCancel2 = $false
                $curEx2 = $_.Exception; $exDepth2 = 0
                while ($curEx2 -and $exDepth2 -lt 8) {
                    if ($curEx2 -is [System.OperationCanceledException]) { $isCancel2 = $true; break }
                    if ($curEx2 -is [System.Net.WebException] -and $curEx2.Status -eq [System.Net.WebExceptionStatus]::RequestCanceled) { $isCancel2 = $true; break }
                    $curEx2 = $curEx2.InnerException; $exDepth2++
                }
                if ($isCancel2) { $fallbackDone = $true; break }
                $ei2 = Get-WebExceptionDetails -Exception $_.Exception
                if ($attempt -lt 3 -and ($ei2.StatusCode -in @(500, 502, 503) -or $ei2.Message -match '500|503|runner|terminated|busy')) {
                    Start-Sleep -Milliseconds $(if ($attempt -eq 1) { 1500 } else { 2500 }); continue
                }
                $errMsg2 = $ei2.Message
                if ($isAgentActive -and ($ei2.StatusCode -eq 500 -or $errMsg2 -match '500|parse|tool')) {
                    $detailHint2 = if ($errMsg2 -and $errMsg2 -notmatch '^\s*(Exception calling|The remote server returned an error|O servidor remoto)') { " [Detail: $errMsg2]" } else { "" }
                    $errMsg2 = "Ollama tool parser returned HTTP 500 (usually a single write_file call was too large, context overflowed, or runner crashed). Try splitting into smaller files or switching models.$detailHint2"
                }
                try {
                    $ej2 = (@{ error = "Ollama error (fallback): $errMsg2"; done = $true } | ConvertTo-Json -Compress)
                    $eb2 = [System.Text.Encoding]::UTF8.GetBytes($ej2 + "`n")
                    $ClientStream.Write($eb2, 0, $eb2.Length); $ClientStream.Flush()
                } catch {}
                $fallbackDone = $true
            } finally {
                if ($requestId) { Unregister-ActiveChatStream -State $State -RequestId $requestId }
                if ($upstream2 -and $upstream2.Request) { try { $upstream2.Request.Abort() } catch {} }
                if ($reader2) { try { $reader2.Close() } catch {} }
                if ($upstream2 -and $upstream2.Response) { try { $upstream2.Response.Close() } catch {} }
            }
        }
    }
}

# ==============================================================================
# IN-APP GITHUB RELEASE UPDATER (STRICT ALLOWLIST + SHA-256 + DETACHED HELPER)
# ==============================================================================
function global:ConvertTo-OnyxSemVer {
    param([string]$TagOrVer)
    if ([string]::IsNullOrWhiteSpace($TagOrVer)) { return $null }
    $clean = $TagOrVer.Trim()
    $clean = $clean -replace '^[vV]', ''
    $clean = ($clean -split '[-+]')[0].Trim()
    if ($clean -match '^\d+\.\d+$') { $clean = "$clean.0" }
    if ($clean -notmatch '^\d+\.\d+\.\d+(?:\.\d+)?$') { return $null }
    try { return [version]$clean } catch { return $null }
}

function global:Test-IsNewerOnyxVersion {
    param([string]$Current, [string]$Candidate)
    $cv = ConvertTo-OnyxSemVer $Current
    $nv = ConvertTo-OnyxSemVer $Candidate
    if ($null -eq $cv -or $null -eq $nv) { return $false }
    return ($nv -gt $cv)
}

function global:Test-AllowedUpdateUrl {
    param([string]$Url, [string]$RepoSlug = "DaniSaFernandes/onyx")
    if ([string]::IsNullOrWhiteSpace($Url)) { return $false }
    $uri = $null
    try { $uri = [uri]$Url } catch { return $false }
    if ($uri.Scheme -ne "https") { return $false }
    if (-not [string]::IsNullOrEmpty($uri.UserInfo)) { return $false }
    $h = $uri.DnsSafeHost.TrimEnd('.').ToLowerInvariant()
    if ($h -eq "github.com") {
        $expectedPrefix = "/" + $RepoSlug.Trim('/').ToLowerInvariant() + "/releases/"
        return $uri.AbsolutePath.ToLowerInvariant().StartsWith($expectedPrefix)
    }
    if ($h -eq "objects.githubusercontent.com" -or $h -eq "release-assets.githubusercontent.com") {
        return $true
    }
    return $false
}

function global:Get-QueryParamValue {
    param([string]$QueryString, [string]$Key)
    if ([string]::IsNullOrWhiteSpace($QueryString) -or [string]::IsNullOrWhiteSpace($Key)) { return "" }
    foreach ($part in ($QueryString -split '&')) {
        if (-not $part) { continue }
        $kv = $part -split '=', 2
        $k = [System.Uri]::UnescapeDataString(($kv[0] -replace '\+', ' '))
        if ($k -ceq $Key) {
            if ($kv.Length -lt 2) { return "" }
            return [System.Uri]::UnescapeDataString(($kv[1] -replace '\+', ' '))
        }
    }
    return ""
}

function global:ConvertTo-CompactDownloads {
    param([int64]$Count)
    $inv = [System.Globalization.CultureInfo]::InvariantCulture
    if ($Count -ge 1000000) { return [string]::Format($inv, "{0:0.#}M", ($Count / 1000000.0)) }
    if ($Count -ge 1000) { return [string]::Format($inv, "{0:0.#}K", ($Count / 1000.0)) }
    return "$Count"
}

function global:ConvertFrom-CompactDownloads {
    param([string]$Text)
    if ([string]::IsNullOrWhiteSpace($Text)) { return [int64]0 }
    $clean = ($Text -replace ',', '' -replace '\s+', '').Trim().ToUpperInvariant()
    if ($clean -match '^([\d.]+)([KMB])?$') {
        $n = 0.0
        if ([double]::TryParse($Matches[1], [System.Globalization.NumberStyles]::Any, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$n)) {
            $mult = switch ($Matches[2]) { "B" { 1000000000.0 } "M" { 1000000.0 } "K" { 1000.0 } default { 1.0 } }
            return [int64][Math]::Round($n * $mult)
        }
    }
    return [int64]0
}

function global:Get-EstimatedModelSizeRange {
    param([string]$Id, [string[]]$Sizes = @())
    $inv = [System.Globalization.CultureInfo]::InvariantCulture
    $gbList = New-Object System.Collections.Generic.List[double]
    $labelPairs = New-Object System.Collections.Generic.List[object]

    $tokens = if ($Sizes -and $Sizes.Count -gt 0) { $Sizes } else { @($Id) }
    foreach ($tk in $tokens) {
        $probe = ([string]$tk).ToLowerInvariant()
        foreach ($m in [regex]::Matches($probe, '(?<!\d)(\d+(?:\.\d+)?)\s*b(?![a-z0-9])')) {
            $b = 0.0
            if ([double]::TryParse($m.Groups[1].Value, [System.Globalization.NumberStyles]::Any, $inv, [ref]$b) -and $b -gt 0 -and $b -le 1000) {
                $gb = [Math]::Round(($b * 0.62 + 0.5), 1)
                $gbList.Add($gb)
                $labelPairs.Add(@{ val = $b; label = "$($m.Groups[1].Value)b"; gb = $gb })
            }
        }
        if ($gbList.Count -eq 0) {
            foreach ($m in [regex]::Matches($probe, '(?<!\d)(\d+(?:\.\d+)?)\s*m(?![a-z0-9])')) {
                $mb = 0.0
                if ([double]::TryParse($m.Groups[1].Value, [System.Globalization.NumberStyles]::Any, $inv, [ref]$mb) -and $mb -gt 0 -and $mb -lt 2000) {
                    $gb = [Math]::Max(0.2, [Math]::Round(($mb * 0.0012), 1))
                    $gbList.Add($gb)
                    $labelPairs.Add(@{ val = ($mb / 1000.0); label = "$($m.Groups[1].Value)m"; gb = $gb })
                }
            }
        }
    }

    if ($gbList.Count -eq 0) {
        return @{ minGb = 0.0; maxGb = 0.0; label = "" }
    }
    $sortedPairs = @($labelPairs | Sort-Object { $_.val })
    $minP = $sortedPairs[0]
    $maxP = $sortedPairs[$sortedPairs.Count - 1]
    $lbl = if ($minP.gb -ne $maxP.gb -and $Sizes -and $Sizes.Count -gt 1) {
        "$($minP.label)–$($maxP.label) · ~$([string]::Format($inv, '{0:0.#}', $minP.gb))–$([string]::Format($inv, '{0:0.#}', $maxP.gb)) GB"
    } else {
        "~$([string]::Format($inv, '{0:0.#}', $minP.gb)) GB"
    }
    return @{ minGb = [double]$minP.gb; maxGb = [double]$maxP.gb; label = $lbl }
}

function global:Get-ModelFitEstimate {
    param(
        [double]$WeightGb,
        [double]$ParamBillions = 0,
        [int]$CtxTokens = 8192,
        [string]$KvType = "q8_0",
        $SysProfile,
        [double]$LiveUsableVramGb,
        [int]$BlockCount = 0,
        [int]$KvHeadCount = 0,
        [int]$EmbLen = 0,
        [int]$KvValuesPerToken = 0
    )
    if ($WeightGb -le 0) {
        return @{ status = "unknown"; weightGb = 0; kvGb = 0; totalGb = 0; gpuPct = 0; ctxUsed = $CtxTokens; kvType = $KvType; label = "Unknown"; exactKv = $false }
    }
    $effCtx = [Math]::Max(2048, [Math]::Min(131072, $CtxTokens))
    $bytesPerElem = if (Get-Command Get-GgufKvTypeWidth -ErrorAction SilentlyContinue) {
        Get-GgufKvTypeWidth -CacheType $KvType
    } else {
        switch ($KvType) { "f32" { 4.0 } "f16" { 2.0 } "bf16" { 2.0 } "fp8" { 1.0 } "q4_0" { 0.5625 } "iq4_nl" { 0.5625 } default { 1.0625 } }
    }
    $exactKv = $false
    if ($KvValuesPerToken -gt 0) {
        # Exact GGUF header formula (supports GQA, MHA, and DeepSeek MLA!)
        $kvBytes = [double]$KvValuesPerToken * $bytesPerElem * $effCtx
        $kvGb = [Math]::Round([Math]::Max(0.05, [Math]::Min(32.0, $kvBytes / 1GB)), 2)
        $exactKv = $true
    } elseif ($BlockCount -gt 0 -and $KvHeadCount -gt 0 -and $EmbLen -gt 0) {
        # Exact GQA KV formula fallback when Ollama /api/show lacks head_dim
        $headDim = [Math]::Max(32, [Math]::Min(256, [int]($EmbLen / [Math]::Max(1, $KvHeadCount * 4))))
        $kvBytes = 2.0 * $BlockCount * $KvHeadCount * $headDim * $bytesPerElem * $effCtx
        $kvGb = [Math]::Round([Math]::Max(0.10, [Math]::Min(16.0, $kvBytes / 1GB)), 2)
        $exactKv = $true
    } else {
        $bEst = if ($ParamBillions -gt 0) { $ParamBillions } else { [Math]::Max(1.0, ($WeightGb - 0.5) / 0.62) }
        $kvBytes = $bEst * 16384.0 * ($bytesPerElem / 2.0) * $effCtx
        $kvGb = [Math]::Round([Math]::Max(0.10, [Math]::Min(16.0, $kvBytes / 1GB)), 2)
    }
    $computeOverheadGb = 0.45
    $totalGb = [Math]::Round($WeightGb + $kvGb + $computeOverheadGb, 1)

    $diskOk = ($SysProfile.freeDiskGb -lt 0) -or ($SysProfile.freeDiskGb -ge ($WeightGb + 1.5))
    $status = "unknown"; $gpuPct = 0; $label = ""
    if (-not $diskOk) {
        $status = "disk_low"; $gpuPct = 0; $label = "Low disk (${totalGb}G est)"
    } elseif ($SysProfile.hasDedicatedGpu) {
        $availVram = [double]$LiveUsableVramGb
        if ($totalGb -le $availVram) {
            $status = "fits"; $gpuPct = 100
            $label = "100% GPU · ${WeightGb}G + ${kvGb}G KV"
        } elseif ($availVram -ge 2.0 -and $totalGb -le ($availVram + ($SysProfile.ramGb * 0.65))) {
            $rawPct = [Math]::Round((($availVram - $kvGb - $computeOverheadGb) / [Math]::Max(0.5, $WeightGb)) * 100.0)
            $gpuPct = [Math]::Max(10, [Math]::Min(95, [int]$rawPct))
            $status = "partial"
            $label = "~${gpuPct}% GPU offload · ${totalGb}G est"
        } elseif ($totalGb -le ($SysProfile.ramGb * 0.80)) {
            $status = "slow"; $gpuPct = 0
            $label = "CPU/RAM only · ${totalGb}G est"
        } else {
            $status = "too_large"; $gpuPct = 0
            $label = "Too large · ${totalGb}G est"
        }
    } else {
        if ($totalGb -le ($SysProfile.ramGb * 0.60)) {
            $status = "fits"; $gpuPct = 0; $label = "Fits RAM · ${totalGb}G est"
        } elseif ($totalGb -le ($SysProfile.ramGb * 0.80)) {
            $status = "partial"; $gpuPct = 0; $label = "Tight RAM · ${totalGb}G est"
        } else {
            $status = "too_large"; $gpuPct = 0; $label = "Too large · ${totalGb}G est"
        }
    }
    return @{
        status = $status
        weightGb = [Math]::Round($WeightGb, 2)
        kvGb = $kvGb
        totalGb = $totalGb
        gpuPct = $gpuPct
        ctxUsed = $effCtx
        kvType = $KvType
        exactKv = $exactKv
        label = $label
    }
}

function global:Get-CatalogFitStatus {
    param([double]$EstGb, $SysProfile, [double]$LiveUsableVramGb)
    if ($EstGb -le 0) { return "unknown" }
    $fd = Get-ModelFitEstimate -WeightGb $EstGb -CtxTokens ([int]$SysProfile.defaultCtx) -KvType "q8_0" -SysProfile $SysProfile -LiveUsableVramGb $LiveUsableVramGb
    if ($fd.status -eq "partial") { return "tight" }
    if ($fd.status -eq "too_large") { return "slow" }
    return [string]$fd.status
}

function global:Get-CatalogClassification {
    param([string]$Id, [string]$Description, [string[]]$ExtraTags = @())
    $idTagsBlob = ("$Id " + ($ExtraTags -join " ")).ToLowerInvariant()
    $fullBlob = ("$Id $Description " + ($ExtraTags -join " ")).ToLowerInvariant()
    $isAbliterated = ($fullBlob -match 'abliterat|lorablat|heretic')
    $isUncensored = $isAbliterated -or ($fullBlob -match 'uncensor|unfilter|dolphin|wizard-vicuna|josiefied|no-refusal|refusal-free|\bevil\b|unleashed|redteam')
    $isCoding = ($idTagsBlob -match 'coder|coding|\bcode\b|starcoder|devstral|codellama|sqlcoder|opencoder|deepcoder|magicoder|composer|swe-|programming') -or ($fullBlob -match '\b(code generation|code completion|coding tasks|coding model|agentic and coding)\b')
    # Check Vision & Reasoning strictly against model ID + official tags/capabilities (avoids false hits on prose like "code reasoning" or "mathematical reasoning"!)
    $isVision = ($idTagsBlob -match 'vision|\bvl\b|llava|pixtral|moondream|gemma-?3|gemma-?4|qwen3\.5|qwen2\.5-vl|minicpm-v|image-text')
    $isReasoning = ($idTagsBlob -match 'thinking|reasoner|reasoning|\br1\b|\bqwq\b|magistral|distill')
    $isEmbedding = ($idTagsBlob -match 'embed|bge-|nomic-embed|rerank|whisper|\btts\b|flux|sdxl')
    return @{
        isAbliterated = [bool]$isAbliterated
        isUncensored  = [bool]$isUncensored
        isCoding      = [bool]$isCoding
        isVision      = [bool]$isVision
        isReasoning   = [bool]$isReasoning
        isEmbedding   = [bool]$isEmbedding
        isText        = (-not $isEmbedding)
    }
}

function global:Search-OllamaRegistry {
    param([string]$Query, [string]$Sort = "popular")
    $out = New-Object System.Collections.ArrayList
    $qEnc = [System.Uri]::EscapeDataString($Query)
    $sortParam = if ($Sort -eq "newest") { "&o=newest" } else { "" }
    $url = "https://ollama.com/search?q=$qEnc$sortParam"
    $req = [System.Net.HttpWebRequest]::Create($url)
    $req.Method = "GET"; $req.Timeout = 10000; $req.ReadWriteTimeout = 10000
    $req.UserAgent = "Onyx-Local-AI-Studio/1.8.1"
    $resp = $null; $sr = $null
    try {
        $resp = $req.GetResponse()
        $sr = New-Object System.IO.StreamReader($resp.GetResponseStream(), [System.Text.Encoding]::UTF8)
        $html = $sr.ReadToEnd()
        foreach ($li in [regex]::Matches($html, '(?is)<li\b[^>]*>\s*<a\s+href="/(library/[^"?#]+|[a-zA-Z0-9._-]+/[a-zA-Z0-9._-]+)"[^>]*>(.*?)</a>\s*</li>')) {
            $href = $li.Groups[1].Value.Trim()
            if ($href -match '^(public|use-cases|blog|docs|download|pricing|signin|signup|cloud|terms|privacy)/') { continue }
            $id = if ($href.StartsWith("library/")) { $href.Substring(8) } else { $href }
            $body = $li.Groups[2].Value
            $desc = ""
            if ($body -match '(?is)<p[^>]*>(.*?)</p>') {
                $desc = [System.Net.WebUtility]::HtmlDecode(([regex]::Replace($Matches[1], '<[^>]+>', ' ') -replace '\s+', ' ')).Trim()
            }
            $dlNum = [int64]0; $dlText = ""
            if ($body -match 'title="([\d,]+)\s+downloads"') {
                $dlNum = ConvertFrom-CompactDownloads -Text $Matches[1]
                $dlText = ConvertTo-CompactDownloads -Count $dlNum
            }
            $updated = ""
            if ($body -match 'title="Updated[^"]*"[^>]*>\s*([^<]+?)\s*<') {
                $updated = $Matches[1].Trim()
            }
            $tagCount = ""
            if ($body -match '(\d+)\s+tags') { $tagCount = "$($Matches[1]) tags" }
            $caps = New-Object System.Collections.Generic.List[string]
            $sizes = New-Object System.Collections.Generic.List[string]
            foreach ($sp in [regex]::Matches($body, '(?is)<span[^>]*class="[^"]*rounded-md[^"]*"[^>]*>\s*([^<]+?)\s*</span>')) {
                $val = [System.Net.WebUtility]::HtmlDecode($sp.Groups[1].Value).Trim().ToLowerInvariant()
                if ($val -in @("tools","vision","thinking","embedding","cloud")) { if (-not $caps.Contains($val)) { $caps.Add($val) } }
                elseif ($val -match '^\d+(?:\.\d+)?[bm]$') { if (-not $sizes.Contains($val)) { $sizes.Add($val) } }
            }
            $cls = Get-CatalogClassification -Id $id -Description $desc -ExtraTags $caps.ToArray()
            $szInfo = Get-EstimatedModelSizeRange -Id $id -Sizes $sizes.ToArray()
            [void]$out.Add(@{
                source = "ollama"
                id = $id
                pullTag = $id
                name = $id
                description = $desc
                downloads = $dlNum
                downloadsLabel = $dlText
                updated = $updated
                tagCount = $tagCount
                sizes = @($sizes.ToArray())
                capabilities = @($caps.ToArray())
                estGb = $szInfo.minGb
                estGbMax = $szInfo.maxGb
                sizeRangeLabel = $szInfo.label
                url = "https://ollama.com/$href"
                isCoding = ($cls.isCoding)
                isVision = ($cls.isVision -or $caps.Contains("vision"))
                isReasoning = ($cls.isReasoning -or $caps.Contains("thinking"))
                isUncensored = $cls.isUncensored
                isAbliterated = $cls.isAbliterated
                isEmbedding = ($cls.isEmbedding -or $caps.Contains("embedding"))
                isText = ($cls.isText -and (-not $caps.Contains("embedding")))
            })
        }
    } finally {
        if ($sr) { try { $sr.Close() } catch {} }
        if ($resp) { try { $resp.Close() } catch {} }
    }
    return $out.ToArray()
}

function global:Search-HuggingFaceGguf {
    param([string]$Query, [string]$Sort = "popular", [int]$Limit = 24)
    $out = New-Object System.Collections.ArrayList
    $qEnc = [System.Uri]::EscapeDataString($Query)
    $sortParam = if ($Sort -eq "newest") { "lastModified" } else { "downloads" }
    $url = "https://huggingface.co/api/models?filter=gguf&search=$qEnc&sort=$sortParam&direction=-1&limit=$Limit"
    $req = [System.Net.HttpWebRequest]::Create($url)
    $req.Method = "GET"; $req.Timeout = 10000; $req.ReadWriteTimeout = 10000
    $req.UserAgent = "Onyx-Local-AI-Studio/1.8.1"
    $resp = $null; $sr = $null
    try {
        $resp = $req.GetResponse()
        $sr = New-Object System.IO.StreamReader($resp.GetResponseStream(), [System.Text.Encoding]::UTF8)
        $json = $sr.ReadToEnd()
        $arr = ConvertFrom-JsonLarge -JsonText $json
        foreach ($item in @($arr)) {
            if (-not ($item -is [System.Collections.IDictionary])) { continue }
            $id = [string]$item["id"]
            if (-not $id -or $id -notmatch '^[a-zA-Z0-9._-]+/[a-zA-Z0-9._-]+$') { continue }
            $tags = @()
            if ($item["tags"]) { $tags = @($item["tags"] | ForEach-Object { [string]$_ }) }
            $dlNum = if ($null -ne $item["downloads"]) { [int64]$item["downloads"] } else { [int64]0 }
            $likes = if ($null -ne $item["likes"]) { [int]$item["likes"] } else { 0 }
            $cls = Get-CatalogClassification -Id $id -Description "" -ExtraTags $tags
            $szInfo = Get-EstimatedModelSizeRange -Id $id -Sizes @()
            $prettyName = ($id -split '/', 2)[1]
            $desc = "Hugging Face GGUF · $(($id -split '/', 2)[0])"
            [void]$out.Add(@{
                source = "hf"
                id = $id
                pullTag = "hf.co/$id"
                name = $prettyName
                description = $desc
                downloads = $dlNum
                downloadsLabel = (ConvertTo-CompactDownloads -Count $dlNum)
                likes = $likes
                updated = ""
                tagCount = "GGUF"
                sizes = @()
                capabilities = @($tags | Where-Object { $_ -in @("tools","vision","thinking","code","coder") } | Select-Object -Unique)
                estGb = $szInfo.minGb
                estGbMax = $szInfo.maxGb
                sizeRangeLabel = $szInfo.label
                url = "https://huggingface.co/$id"
                isCoding = $cls.isCoding
                isVision = $cls.isVision
                isReasoning = $cls.isReasoning
                isUncensored = $cls.isUncensored
                isAbliterated = $cls.isAbliterated
                isEmbedding = $cls.isEmbedding
                isText = $cls.isText
            })
        }
    } finally {
        if ($sr) { try { $sr.Close() } catch {} }
        if ($resp) { try { $resp.Close() } catch {} }
    }
    return $out.ToArray()
}

function global:Get-StarterPrompts {
    return @(
        @{ id = "sys_summarize"; slash = "/summarize"; title = "Summarize"; content = "Summarize the following text into clear bullet points highlighting the key takeaways and action items:`n`n" },
        @{ id = "sys_explain"; slash = "/explain"; title = "Explain simply"; content = "Explain the following in plain, non-technical language with a quick real-world example:`n`n" },
        @{ id = "sys_review"; slash = "/review"; title = "Review code"; content = "Review this code for bugs, edge cases, security issues, and maintainability improvements. Be concise and specific:`n`n" },
        @{ id = "sys_fix"; slash = "/fix"; title = "Fix error"; content = "Diagnose the root cause of this error and give me the exact minimal fix:`n`n" },
        @{ id = "sys_email"; slash = "/email"; title = "Draft email"; content = "Write a clear, natural, polite email about:`n`n" },
        @{ id = "sys_translate"; slash = "/translate"; title = "Translate"; content = "Translate the following naturally while keeping tone and formatting intact. Target language: English.`n`n" }
    )
}

function global:Get-PromptLibrary {
    param($State)
    $starters = @(Get-StarterPrompts)
    if (-not $State -or -not $State.PromptsFile) { return $starters }
    $lk = if ($State.PromptsLock) { $State.PromptsLock } else { $State.SettingsLock }
    [System.Threading.Monitor]::Enter($lk)
    try {
        if (-not (Test-Path -LiteralPath $State.PromptsFile)) {
            [System.IO.File]::WriteAllText($State.PromptsFile, (ConvertTo-JsonLarge -InputObject $starters), (New-Object System.Text.UTF8Encoding($false)))
            return $starters
        }
        $raw = ([System.IO.File]::ReadAllText($State.PromptsFile, [System.Text.Encoding]::UTF8) -replace "^\uFEFF", "").Trim()
        if (-not $raw -or $raw -eq "[]") {
            [System.IO.File]::WriteAllText($State.PromptsFile, (ConvertTo-JsonLarge -InputObject $starters), (New-Object System.Text.UTF8Encoding($false)))
            return $starters
        }
        $parsed = ConvertFrom-JsonLarge -JsonText $raw
        return @($parsed | Where-Object { $_ -is [System.Collections.IDictionary] -and $_["slash"] })
    } catch {
        return $starters
    } finally {
        [System.Threading.Monitor]::Exit($lk)
    }
}

function global:Save-PromptLibrary {
    param($State, [array]$Prompts)
    if (-not $State -or -not $State.PromptsFile) { return @{ ok = $false; error = "Prompts storage unavailable." } }
    $clean = New-Object System.Collections.ArrayList
    $seen = New-Object System.Collections.Generic.HashSet[string]([StringComparer]::OrdinalIgnoreCase)
    foreach ($p in @($Prompts)) {
        if (-not ($p -is [System.Collections.IDictionary])) { continue }
        $sl = ([string]$p["slash"]).Trim().ToLowerInvariant()
        if (-not $sl) { continue }
        if (-not $sl.StartsWith("/")) { $sl = "/$sl" }
        $sl = ($sl -replace '[^a-z0-9/_-]', '')
        if ($sl.Length -lt 2 -or -not $seen.Add($sl)) { continue }
        $title = if ($p["title"]) { ([string]$p["title"]).Trim() } else { $sl.TrimStart('/') }
        $content = [string]$p["content"]
        if (-not $content.Trim()) { continue }
        $id = if ($p["id"]) { ([string]$p["id"]).Trim() } else { "pr_" + [guid]::NewGuid().ToString("N").Substring(0, 8) }
        [void]$clean.Add(@{ id = $id; slash = $sl; title = $title; content = $content })
        if ($clean.Count -ge 100) { break }
    }
    $lk = if ($State.PromptsLock) { $State.PromptsLock } else { $State.SettingsLock }
    [System.Threading.Monitor]::Enter($lk)
    try {
        $json = if ($clean.Count -eq 0) { "[]" } else { ConvertTo-JsonLarge -InputObject @($clean.ToArray()) }
        $tmp = "$($State.PromptsFile).tmp.$([System.Threading.Thread]::CurrentThread.ManagedThreadId)"
        [System.IO.File]::WriteAllText($tmp, $json, (New-Object System.Text.UTF8Encoding($false)))
        Move-Item -Path $tmp -Destination $State.PromptsFile -Force
        return @{ ok = $true; prompts = [object[]]@($clean.ToArray()) }
    } finally {
        [System.Threading.Monitor]::Exit($lk)
    }
}

function global:Search-AllModels {
    param(
        $State,
        [string]$Query = "",
        [string]$Category = "all",
        [string]$Uncensored = "all",
        [string]$Source = "all",
        [string]$Sort = "popular",
        [int]$Limit = 40,
        [int]$CtxTokens = 0
    )
    $qTrim = $Query.Trim()
    if ($Category -notin @("all","coding","text","vision")) { $Category = "all" }
    if ($Uncensored -notin @("all","only","exclude")) { $Uncensored = "all" }
    if ($Source -notin @("all","ollama","hf")) { $Source = "all" }
    if ($Sort -notin @("popular","newest")) { $Sort = "popular" }
    $Limit = [Math]::Max(10, [Math]::Min(60, $Limit))

    $cacheKey = "$qTrim|$Category|$Uncensored|$Source|$Sort|$Limit".ToLowerInvariant()
    $cachedItems = $null
    $warnings = New-Object System.Collections.Generic.List[string]
    if ($State.SearchCacheLock) {
        [System.Threading.Monitor]::Enter($State.SearchCacheLock)
        try {
            if ($State.ModelSearchCache.ContainsKey($cacheKey)) {
                $ce = $State.ModelSearchCache[$cacheKey]
                if (([DateTime]::UtcNow - $ce.Ts).TotalSeconds -lt 120) {
                    $cachedItems = $ce.Items
                    if ($ce.Warnings) { foreach ($w in $ce.Warnings) { $warnings.Add([string]$w) } }
                }
            }
        } finally { [System.Threading.Monitor]::Exit($State.SearchCacheLock) }
    }

    if ($null -eq $cachedItems) {
        # Build focused upstream queries so empty search + category/subfilter always yields rich results
        $queries = New-Object System.Collections.Generic.List[string]
        if (-not $qTrim) {
            if ($Category -eq "coding" -and $Uncensored -eq "only") { $queries.Add("coder abliterated"); $queries.Add("coder uncensored") }
            elseif ($Category -eq "coding") { $queries.Add("coder") }
            elseif ($Category -eq "vision" -and $Uncensored -eq "only") { $queries.Add("vision abliterated"); $queries.Add("gemma abliterated") }
            elseif ($Category -eq "vision") { $queries.Add("vision") }
            elseif ($Uncensored -eq "only") { $queries.Add("abliterated"); $queries.Add("uncensored") }
            elseif ($Category -eq "text") { $queries.Add("qwen3"); $queries.Add("gemma") }
            else { $queries.Add("qwen3"); $queries.Add("coder") }
        } else {
            if ($Uncensored -eq "only" -and $qTrim -notmatch '(?i)abliterat|uncensor|unfilter|heretic|dolphin') {
                $queries.Add("$qTrim abliterated")
                $queries.Add("$qTrim uncensored")
            } elseif ($Category -eq "coding" -and $qTrim -notmatch '(?i)code|coder') {
                $queries.Add("$qTrim coder")
                $queries.Add($qTrim)
            } else {
                $queries.Add($qTrim)
            }
        }

        $seen = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
        $merged = New-Object System.Collections.ArrayList

        foreach ($upQ in $queries) {
            if ($Source -in @("all","ollama")) {
                try {
                    foreach ($it in (Search-OllamaRegistry -Query $upQ -Sort $Sort)) {
                        $k = "ollama:$($it.id)"
                        if ($seen.Add($k)) { [void]$merged.Add($it) }
                    }
                } catch {
                    $msg = "Ollama search unavailable: $($_.Exception.Message)"
                    if (-not $warnings.Contains($msg)) { $warnings.Add($msg) }
                }
            }
            if ($Source -in @("all","hf")) {
                try {
                    foreach ($it in (Search-HuggingFaceGguf -Query $upQ -Sort $Sort -Limit 24)) {
                        $k = "hf:$($it.id)"
                        if ($seen.Add($k)) { [void]$merged.Add($it) }
                    }
                } catch {
                    $msg = "Hugging Face search unavailable: $($_.Exception.Message)"
                    if (-not $warnings.Contains($msg)) { $warnings.Add($msg) }
                }
            }
        }

        $cachedItems = $merged.ToArray()
        if ($State.SearchCacheLock) {
            [System.Threading.Monitor]::Enter($State.SearchCacheLock)
            try {
                if ($State.ModelSearchCache.Count -gt 48) { $State.ModelSearchCache.Clear() }
                $State.ModelSearchCache[$cacheKey] = @{ Ts = [DateTime]::UtcNow; Items = $cachedItems; Warnings = $warnings.ToArray() }
            } finally { [System.Threading.Monitor]::Exit($State.SearchCacheLock) }
        }
    }

    # Filter strictly by category & uncensored subfilter, then enrich with live installed status & VRAM fit!
    $sys = Get-SystemHardwareProfile -State $State
    $avail = Get-AvailableModels -State $State -AllowUncensored $true
    $installedIds = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
    foreach ($im in @($avail.models)) {
        [void]$installedIds.Add([string]$im.id)
        [void]$installedIds.Add(([string]$im.id -replace ':latest$', ''))
    }
    $explicitEmbed = ($qTrim -match '(?i)embed|rerank|bge|whisper|tts|flux|sdxl')
    $finalList = New-Object System.Collections.ArrayList

    $srvCfgFit = Get-ServerSettings -State $State
    $fitKvType = if ($srvCfgFit.runtimeOpts -and $srvCfgFit.runtimeOpts.ollamaKvCacheType) { [string]$srvCfgFit.runtimeOpts.ollamaKvCacheType } else { "q8_0" }
    $fitCtxUse = if ($CtxTokens -ge 2048) { $CtxTokens } else { [int]$sys.defaultCtx }
    foreach ($raw in @($cachedItems)) {
        $item = $raw.Clone()
        if ($item.isEmbedding -and (-not $explicitEmbed)) { continue }
        if ($Category -eq "coding" -and (-not $item.isCoding)) { continue }
        if ($Category -eq "vision" -and (-not $item.isVision)) { continue }
        if ($Category -eq "text" -and (-not $item.isText)) { continue }
        if ($Uncensored -eq "only" -and (-not $item.isUncensored)) { continue }
        if ($Uncensored -eq "exclude" -and $item.isUncensored) { continue }

        $pt = [string]$item.pullTag
        $item.installed = ($installedIds.Contains($pt) -or $installedIds.Contains(($pt -replace ':latest$', '')))
        $fdItem = Get-ModelFitEstimate -WeightGb ([double]$item.estGb) -CtxTokens $fitCtxUse -KvType $fitKvType -SysProfile $sys -LiveUsableVramGb ([double]$sys.usableVramGb)
        $item.fitDetail = $fdItem
        $item.fitStatus = if ($fdItem.status -eq "partial") { "tight" } elseif ($fdItem.status -eq "too_large") { "slow" } else { [string]$fdItem.status }
        [void]$finalList.Add($item)
    }

    $sorted = if ($Sort -eq "newest") {
        @($finalList.ToArray())
    } else {
        @($finalList.ToArray() | Sort-Object -Property @{Expression={ if ($_.installed) { 0 } else { 1 } }; Ascending=$true}, @{Expression={[int64]$_.downloads}; Descending=$true})
    }
    if ($sorted.Count -gt $Limit) { $sorted = @($sorted | Select-Object -First $Limit) }

    return @{
        ok = $true
        query = $qTrim
        category = $Category
        uncensored = $Uncensored
        source = $Source
        vramMode = $sys.vramMode
        usableVramGb = $sys.usableVramGb
        shortLabel = $sys.shortLabel
        warnings = @($warnings.ToArray())
        models = $sorted
    }
}

function global:Get-RemoteModelTags {
    param($State, [string]$Source, [string]$ModelId, [int]$CtxTokens = 0)
    $src = $Source.Trim().ToLowerInvariant()
    $id = $ModelId.Trim()
    if ($src -notin @("ollama","hf")) { return @{ ok = $false; error = "Invalid source." } }
    if (-not $id -or $id -notmatch '^[a-zA-Z0-9._-]+(?:/[a-zA-Z0-9._-]+)?$') { return @{ ok = $false; error = "Invalid model id." } }

    $sys = Get-SystemHardwareProfile -State $State
    $srvCfgT = Get-ServerSettings -State $State
    $kvTypeT = if ($srvCfgT.runtimeOpts -and $srvCfgT.runtimeOpts.ollamaKvCacheType) { [string]$srvCfgT.runtimeOpts.ollamaKvCacheType } else { "q8_0" }
    $ctxUseT = if ($CtxTokens -ge 2048) { $CtxTokens } else { [int]$sys.defaultCtx }
    $tagsOut = New-Object System.Collections.ArrayList
    $seen = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)

    $mmprojFile = ""
    $mmprojSizeGb = 0
    $hfLayout = @{}
    if ($src -eq "ollama") {
        $url = if ($id.Contains("/")) { "https://ollama.com/$id/tags" } else { "https://ollama.com/library/$id/tags" }
        $escId = [regex]::Escape($id)
        $req = [System.Net.HttpWebRequest]::Create($url)
        $req.Method = "GET"; $req.Timeout = 10000; $req.ReadWriteTimeout = 10000
        $req.UserAgent = "Onyx-Local-AI-Studio/1.8.1"
        $resp = $null; $sr = $null
        try {
            $resp = $req.GetResponse()
            $sr = New-Object System.IO.StreamReader($resp.GetResponseStream(), [System.Text.Encoding]::UTF8)
            $html = $sr.ReadToEnd()
            $pat = "(?is)href=`"/(?:library/)?${escId}:([a-zA-Z0-9._-]+)`"[^>]*>.*?(\d+(?:\.\d+)?)\s*(GB|MB)"
            foreach ($m in [regex]::Matches($html, $pat)) {
                $tName = $m.Groups[1].Value.Trim()
                if (-not $seen.Add($tName)) { continue }
                $szVal = 0.0
                [void][double]::TryParse($m.Groups[2].Value, [System.Globalization.NumberStyles]::Any, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$szVal)
                $unit = $m.Groups[3].Value.ToUpperInvariant()
                $sizeGb = if ($unit -eq "MB") { [Math]::Round($szVal / 1024.0, 2) } else { [Math]::Round($szVal, 2) }
                $pullTag = "${id}:${tName}"
                $fitD = Get-ModelFitEstimate -WeightGb $sizeGb -CtxTokens $ctxUseT -KvType $kvTypeT -SysProfile $sys -LiveUsableVramGb ([double]$sys.usableVramGb)
                $fit = if ($fitD.status -eq "partial") { "tight" } elseif ($fitD.status -eq "too_large") { "slow" } else { [string]$fitD.status }
                $hKey = if ($tName -match '(?i)q8|bf16|fp16|f16') { "qMax" }
                        elseif ($tName -match '(?i)q6|q5') { "qQuality" }
                        elseif ($tName -match '(?i)q4') { "qBalanced" }
                        elseif ($tName -match '(?i)q2|q3|iq2|iq3') { "qCompact" }
                        elseif ($sizeGb -gt 0 -and $sizeGb -le 3.5) { "qFast" }
                        elseif ($sizeGb -gt 24) { "qHuge" }
                        elseif ($tName -eq "latest") { "qDefault" }
                        else { "qBalanced" }
                [void]$tagsOut.Add(@{
                    tag = $tName
                    pullTag = $pullTag
                    sizeGb = $sizeGb
                    sizeLabel = "$($m.Groups[2].Value) $unit"
                    fitStatus = $fit
                    fitDetail = $fitD
                    hintKey = $hKey
                    recommended = $false
                })
                if ($tagsOut.Count -ge 30) { break }
            }
        } finally {
            if ($sr) { try { $sr.Close() } catch {} }
            if ($resp) { try { $resp.Close() } catch {} }
        }
        if ($tagsOut.Count -eq 0) {
            [void]$tagsOut.Add(@{ tag = "latest"; pullTag = $id; sizeGb = 0; sizeLabel = "default"; fitStatus = "unknown"; hintKey = "qDefault"; recommended = $true })
        }
    } else {
        $url = "https://huggingface.co/api/models/$id`?blobs=true"
        $req = [System.Net.HttpWebRequest]::Create($url)
        $req.Method = "GET"; $req.Timeout = 10000; $req.ReadWriteTimeout = 10000
        $req.UserAgent = "Onyx-Local-AI-Studio/1.8.1"
        $resp = $null; $sr = $null
        try {
            $resp = $req.GetResponse()
            $sr = New-Object System.IO.StreamReader($resp.GetResponseStream(), [System.Text.Encoding]::UTF8)
            $data = ConvertFrom-JsonLarge -JsonText ($sr.ReadToEnd())
            $allSiblings = @($data["siblings"])
            if (Get-Command Select-BestMmprojFile -ErrorAction SilentlyContinue) {
                $mmHit = Select-BestMmprojFile -Files $allSiblings
                if ($mmHit) {
                    $mmprojFile = [string]$mmHit["rfilename"]
                    $mmSz = if ($null -ne $mmHit["size"]) { [int64]$mmHit["size"] } else { [int64]0 }
                    if ($mmSz -gt 0) { $mmprojSizeGb = [Math]::Round($mmSz / 1GB, 2) }
                }
            }
            $shardMap = @{}
            $quantByBase = @{}
            $repFileByQuant = @{}
            foreach ($sib in $allSiblings) {
                if (-not ($sib -is [System.Collections.IDictionary])) { continue }
                $fn = [string]$sib["rfilename"]
                if ($fn -notmatch '\.gguf$') { continue }
                if (Get-Command Test-GgufHelperFile -ErrorAction SilentlyContinue) {
                    if (Test-GgufHelperFile -RelPath $fn) { continue }
                } else {
                    if ($fn -match '(?i)(?:^|/)mmproj|lora|dflash|(?:^|/)mtp[-_/]|(?:^|/)draft[-_/]|imatrix') { continue }
                }
                $sz = if ($null -ne $sib["size"]) { [int64]$sib["size"] } else { [int64]0 }
                $quant = if (Get-Command Get-GgufQuantFromName -ErrorAction SilentlyContinue) { Get-GgufQuantFromName -RelPath $fn } else { "" }
                if (-not $quant) {
                    if ($fn -match '(?i)(UD-(?:IQ\d_[A-Z]+|Q\d_K(?:_[A-Z]+)?)|IQ\d_[A-Z]+|Q\d_K(?:_[A-Z]+)?|Q\d_0|Q\d_1|Q8_0|BF16|F16)') {
                        $quant = $Matches[1].ToUpperInvariant()
                    } else {
                        $quant = ([System.IO.Path]::GetFileNameWithoutExtension($fn))
                    }
                }
                if (-not $repFileByQuant.ContainsKey($quant) -or $fn -match '-00001-of-') { $repFileByQuant[$quant] = $fn }
                # Sum only true multi-part shards (-00001-of-00002.gguf); keep separate variants independent so sizes never double!
                $baseKey = ($fn -replace '-\d+-of-\d+\.gguf$', '.gguf').ToLowerInvariant()
                if ($shardMap.ContainsKey($baseKey)) { $shardMap[$baseKey] += $sz } else { $shardMap[$baseKey] = $sz; $quantByBase[$baseKey] = $quant }
            }
            $quantMap = @{}
            foreach ($bk in $shardMap.Keys) {
                $q = $quantByBase[$bk]
                $bSz = [int64]$shardMap[$bk]
                if ($bSz -le 0) { continue }
                if ((-not $quantMap.ContainsKey($q)) -or $bSz -lt $quantMap[$q]) {
                    $quantMap[$q] = $bSz
                }
            }
            $prefOrder = @("Q4_K_M","Q4_K_S","IQ4_XS","UD-Q4_K_XL","Q5_K_M","Q6_K","Q8_0","Q3_K_M","UD-IQ3_S","UD-IQ2_XS","Q2_K")
            $keys = @($quantMap.Keys | Sort-Object -Property @{Expression={
                $idx = [Array]::IndexOf($prefOrder, $_)
                if ($idx -ge 0) { $idx } else { 99 }
            }}, @{Expression={ $_ }})
            if ($keys.Count -gt 0 -and (Get-Command Get-GgufKvLayoutFromRemoteUrl -ErrorAction SilentlyContinue)) {
                $probeQ = $keys[0]
                if ($repFileByQuant.ContainsKey($probeQ)) {
                    $probeUrl = "https://huggingface.co/$id/resolve/main/$($repFileByQuant[$probeQ])"
                    $hfLayout = Get-GgufKvLayoutFromRemoteUrl -Url $probeUrl -State $State -TimeoutMs 2500
                }
            }
            $hfKvVpt = if ($hfLayout -and $hfLayout.ContainsKey("kvValuesPerToken")) { [int]$hfLayout.kvValuesPerToken } else { 0 }
            foreach ($q in $keys) {
                $sizeGb = [Math]::Round(($quantMap[$q] / 1GB), 2)
                if ($sizeGb -le 0.05) { continue }
                $pullTag = "hf.co/${id}:${q}"
                $fitD = Get-ModelFitEstimate -WeightGb ($sizeGb + $mmprojSizeGb) -CtxTokens $ctxUseT -KvType $kvTypeT -SysProfile $sys -LiveUsableVramGb ([double]$sys.usableVramGb) -KvValuesPerToken $hfKvVpt
                $fit = if ($fitD.status -eq "partial") { "tight" } elseif ($fitD.status -eq "too_large") { "slow" } else { [string]$fitD.status }
                $hKey = if ($q -match 'Q8|BF16|F16') { "qMax" }
                        elseif ($q -match 'Q6|Q5') { "qQuality" }
                        elseif ($q -match 'Q4|IQ4') { "qBalanced" }
                        else { "qCompact" }
                [void]$tagsOut.Add(@{
                    tag = $q
                    pullTag = $pullTag
                    sizeGb = $sizeGb
                    sizeLabel = "$sizeGb GB"
                    fitStatus = $fit
                    fitDetail = $fitD
                    hintKey = $hKey
                    mmprojFile = $mmprojFile
                    mmprojSizeGb = $mmprojSizeGb
                    recommended = $false
                })
                if ($tagsOut.Count -ge 24) { break }
            }
        } finally {
            if ($sr) { try { $sr.Close() } catch {} }
            if ($resp) { try { $resp.Close() } catch {} }
        }
    }

    # Highlight the single best fitting option for this PC (preferring Q4_K_M / balanced / latest that fits 100% GPU)
    $bestIdx = -1; $bestScore = -999
    for ($ti = 0; $ti -lt $tagsOut.Count; $ti++) {
        $tg = $tagsOut[$ti]
        $sc = 0
        if ($tg.fitStatus -eq "fits") { $sc += 100 }
        elseif ($tg.fitStatus -eq "tight") { $sc += 40 }
        elseif ($tg.fitStatus -eq "unknown") { $sc += 10 }
        if ($tg.hintKey -eq "qBalanced") { $sc += 25 }
        elseif ($tg.hintKey -eq "qQuality") { $sc += 20 }
        elseif ($tg.hintKey -eq "qDefault") { $sc += 15 }
        if ($tg.tag -match '(?i)^q4_k_m$|^ud-q4_k_xl$') { $sc += 12 }
        if ($tg.sizeGb -gt 0 -and $tg.fitStatus -eq "fits") { $sc += [Math]::Min(10, $tg.sizeGb * 0.5) }
        if ($sc -gt $bestScore) { $bestScore = $sc; $bestIdx = $ti }
    }
    if ($bestIdx -ge 0 -and $tagsOut[$bestIdx].fitStatus -in @("fits","tight","unknown")) { $tagsOut[$bestIdx].recommended = $true }

    return @{ ok = $true; source = $src; id = $id; ctxTokens = $ctxUseT; mmprojFile = $mmprojFile; mmprojSizeGb = $mmprojSizeGb; ggufLayout = $hfLayout; tags = [object[]]@($tagsOut.ToArray()) }
}

function global:Get-UpdateConfig {
    param($State)
    $def = @{
        autoUpdate = $false
        checkOnStartup = $true
        lastCheckedUtc = ""
        skippedVersion = ""
        lastResult = ""
        lastUpdatedFrom = ""
        lastUpdatedUtc = ""
    }
    if (-not $State -or -not $State.UpdateConfigFile -or -not (Test-Path $State.UpdateConfigFile)) { return $def }
    [System.Threading.Monitor]::Enter($State.UpdateLock)
    try {
        $raw = ([System.IO.File]::ReadAllText($State.UpdateConfigFile, [System.Text.Encoding]::UTF8) -replace "^\uFEFF", "").Trim()
        if (-not $raw) { return $def }
        $p = $raw | ConvertFrom-Json
        if ($null -ne $p.autoUpdate) { $def.autoUpdate = [bool]$p.autoUpdate }
        if ($null -ne $p.checkOnStartup) { $def.checkOnStartup = [bool]$p.checkOnStartup }
        if ($p.lastCheckedUtc) { $def.lastCheckedUtc = [string]$p.lastCheckedUtc }
        if ($p.skippedVersion) { $def.skippedVersion = [string]$p.skippedVersion }
        if ($p.lastResult) { $def.lastResult = [string]$p.lastResult }
        if ($p.lastUpdatedFrom) { $def.lastUpdatedFrom = [string]$p.lastUpdatedFrom }
        if ($p.lastUpdatedUtc) { $def.lastUpdatedUtc = [string]$p.lastUpdatedUtc }
        return $def
    } catch {
        return $def
    } finally {
        [System.Threading.Monitor]::Exit($State.UpdateLock)
    }
}

function global:Save-UpdateConfig {
    param($State, $Cfg)
    if (-not $State -or -not $State.UpdateConfigFile) { return $Cfg }
    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    [System.Threading.Monitor]::Enter($State.UpdateLock)
    try {
        $tmp = "$($State.UpdateConfigFile).tmp.$([System.Threading.Thread]::CurrentThread.ManagedThreadId)"
        [System.IO.File]::WriteAllText($tmp, (ConvertTo-JsonLarge -InputObject $Cfg), $utf8NoBom)
        Move-Item -Path $tmp -Destination $State.UpdateConfigFile -Force
    } finally {
        [System.Threading.Monitor]::Exit($State.UpdateLock)
    }
    return $Cfg
}

function global:Get-OnyxUpdateStatus {
    param($State, [bool]$ForceCheck = $false, [bool]$AllowNetwork = $true)
    $curVer = if ($State.AppVersion) { [string]$State.AppVersion } else { "1.8.1" }
    $repo = if ($State.UpdateRepo) { [string]$State.UpdateRepo } else { "DaniSaFernandes/onyx" }
    $cfg = Get-UpdateConfig -State $State

    $cached = $null
    $shouldFetch = $false
    [System.Threading.Monitor]::Enter($State.UpdateLock)
    try {
        $cached = $State.UpdateCache
        $ageMin = if ($State.LastUpdateCheck -gt [DateTime]::MinValue) { ([DateTime]::UtcNow - $State.LastUpdateCheck).TotalMinutes } else { 9999 }
        if ($AllowNetwork -and ($ForceCheck -or (-not $cached) -or $ageMin -ge 15)) {
            $shouldFetch = $true
        }
    } finally {
        [System.Threading.Monitor]::Exit($State.UpdateLock)
    }

    $fetchErr = ""
    if ($shouldFetch) {
        try {
            $apiUrl = "https://api.github.com/repos/$repo/releases/latest"
            $req = [System.Net.HttpWebRequest]::Create($apiUrl)
            $req.Method = "GET"
            $req.UserAgent = "Onyx-Updater/$curVer"
            $req.Accept = "application/vnd.github+json"
            $req.Timeout = 8000
            $req.ReadWriteTimeout = 8000
            $resp = $req.GetResponse()
            try {
                $sr = New-Object System.IO.StreamReader($resp.GetResponseStream(), [System.Text.Encoding]::UTF8)
                $rawJson = $sr.ReadToEnd()
                $sr.Close()
            } finally {
                $resp.Close()
            }
            $rel = $rawJson | ConvertFrom-Json
            $tag = ([string]$rel.tag_name).Trim()
            $cleanLatest = ($tag -replace '^[vV]', '').Trim()
            $asset = $null
            if ($rel.assets) {
                $asset = @($rel.assets) | Where-Object { [string]$_.name -match '(?i)windows.*\.zip$' } | Select-Object -First 1
                if (-not $asset) {
                    $asset = @($rel.assets) | Where-Object { [string]$_.name -match '(?i)\.zip$' } | Select-Object -First 1
                }
            }
            $assetUrl = if ($asset -and $asset.browser_download_url) { [string]$asset.browser_download_url } else { "" }
            if ($assetUrl -and (-not (Test-AllowedUpdateUrl -Url $assetUrl -RepoSlug $repo))) { $assetUrl = "" }
            $assetSha = if ($asset -and $asset.digest) { ([string]$asset.digest).Trim() } else { "" }
            $notes = if ($rel.body) { [string]$rel.body } else { "" }
            if ($notes.Length -gt 2200) { $notes = $notes.Substring(0, 2200) + "`n..." }

            $fresh = @{
                latestVersion = $cleanLatest
                releaseTag = $tag
                releaseName = if ($rel.name) { [string]$rel.name } else { "Onyx $tag" }
                releaseUrl = if ($rel.html_url) { [string]$rel.html_url } else { "https://github.com/$repo/releases" }
                publishedAt = if ($rel.published_at) { [string]$rel.published_at } else { "" }
                releaseNotes = $notes
                assetName = if ($asset -and $asset.name) { [string]$asset.name } else { "" }
                assetSize = if ($asset -and $asset.size) { [int64]$asset.size } else { 0 }
                assetUrl = $assetUrl
                assetSha256 = $assetSha
            }
            $cfg.lastCheckedUtc = [DateTime]::UtcNow.ToString("o")
            [void](Save-UpdateConfig -State $State -Cfg $cfg)

            [System.Threading.Monitor]::Enter($State.UpdateLock)
            try {
                $State.UpdateCache = $fresh
                $State.LastUpdateCheck = [DateTime]::UtcNow
                if ($State.UpdateState -eq "error") { $State.UpdateState = "idle"; $State.UpdateError = "" }
                $cached = $fresh
            } finally {
                [System.Threading.Monitor]::Exit($State.UpdateLock)
            }
        } catch {
            $ei = Get-WebExceptionDetails -Exception $_.Exception
            $fetchErr = $ei.Message
            if ($ei.StatusCode -eq 403 -and $fetchErr -match 'rate limit') {
                $fetchErr = "GitHub API rate limit reached. Try again later."
            }
        }
    }

    $latestVer = if ($cached -and $cached.latestVersion) { [string]$cached.latestVersion } else { "" }
    $updateAvailable = if ($latestVer) { Test-IsNewerOnyxVersion -Current $curVer -Candidate $latestVer } else { $false }
    $canApply = ($updateAvailable -and $cached -and [bool]$cached.assetUrl -and (Test-Path $State.UpdaterScriptPath))
    $liveState = ""; $livePct = 0; $liveErr = ""
    [System.Threading.Monitor]::Enter($State.UpdateLock)
    try {
        $liveState = [string]$State.UpdateState
        $livePct = [int]$State.UpdateProgressPct
        $liveErr = [string]$State.UpdateError
    } finally {
        [System.Threading.Monitor]::Exit($State.UpdateLock)
    }

    return @{
        ok = $true
        currentVersion = $curVer
        latestVersion = $latestVer
        updateAvailable = [bool]$updateAvailable
        canApply = [bool]$canApply
        releaseTag = if ($cached) { [string]$cached.releaseTag } else { "" }
        releaseName = if ($cached) { [string]$cached.releaseName } else { "" }
        releaseUrl = if ($cached) { [string]$cached.releaseUrl } else { "https://github.com/$repo/releases" }
        publishedAt = if ($cached) { [string]$cached.publishedAt } else { "" }
        releaseNotes = if ($cached) { [string]$cached.releaseNotes } else { "" }
        assetName = if ($cached) { [string]$cached.assetName } else { "" }
        assetSize = if ($cached) { [int64]$cached.assetSize } else { 0 }
        assetSha256 = if ($cached) { [string]$cached.assetSha256 } else { "" }
        autoUpdate = [bool]$cfg.autoUpdate
        checkOnStartup = [bool]$cfg.checkOnStartup
        lastCheckedUtc = [string]$cfg.lastCheckedUtc
        skippedVersion = [string]$cfg.skippedVersion
        lastResult = [string]$cfg.lastResult
        lastUpdatedFrom = [string]$cfg.lastUpdatedFrom
        lastUpdatedUtc = [string]$cfg.lastUpdatedUtc
        state = $liveState
        progressPct = $livePct
        error = if ($fetchErr) { $fetchErr } else { $liveErr }
        checkError = $fetchErr
    }
}

function global:Invoke-StartOnyxUpdate {
    param($State, [string]$RemoteIp = "local")
    $repo = if ($State.UpdateRepo) { [string]$State.UpdateRepo } else { "DaniSaFernandes/onyx" }
    $curVer = if ($State.AppVersion) { [string]$State.AppVersion } else { "1.8.1" }

    # Ensure fresh release metadata
    $status = Get-OnyxUpdateStatus -State $State -ForceCheck $true -AllowNetwork $true
    if (-not $status.updateAvailable) {
        return @{ ok = $false; statusCode = 409; error = "Onyx is already up to date (v$curVer)." }
    }
    if (-not $status.canApply) {
        return @{ ok = $false; statusCode = 400; error = "Release package is not available for automatic install." }
    }

    [System.Threading.Monitor]::Enter($State.UpdateLock)
    try {
        if ($State.UpdateInProgress) {
            return @{ ok = $false; statusCode = 409; error = "An update is already in progress." }
        }
        $State.UpdateInProgress = $true
        $State.UpdateState = "downloading"
        $State.UpdateProgressPct = 5
        $State.UpdateError = ""
        $assetUrl = [string]$State.UpdateCache.assetUrl
        $assetSha = [string]$State.UpdateCache.assetSha256
        $targetVer = [string]$State.UpdateCache.latestVersion
    } finally {
        [System.Threading.Monitor]::Exit($State.UpdateLock)
    }

    $zipPath = ""
    $tempUpdater = ""
    try {
        if (-not (Test-AllowedUpdateUrl -Url $assetUrl -RepoSlug $repo)) {
            throw "Blocked non-allowlisted update URL."
        }
        if (-not (Test-Path $State.UpdatesDir)) {
            New-Item -ItemType Directory -Path $State.UpdatesDir -Force | Out-Null
        }
        $freeGb = Get-FreeDiskGbForPath -TargetPath $State.UpdatesDir
        if ($freeGb -ge 0 -and $freeGb -lt 0.25) {
            throw "Not enough free disk space to download update ($freeGb GB available)."
        }

        $safeTag = ($targetVer -replace '[^a-zA-Z0-9._-]', '_')
        $zipPath = Join-Path $State.UpdatesDir "Onyx-v$safeTag.zip"

        # Download with manual redirect validation (every hop must stay on GitHub HTTPS domains)
        $currentUrl = $assetUrl
        $resp = $null
        for ($hop = 0; $hop -le 6; $hop++) {
            if (-not (Test-AllowedUpdateUrl -Url $currentUrl -RepoSlug $repo)) {
                throw "Redirect to non-allowlisted host blocked."
            }
            $req = [System.Net.HttpWebRequest]::Create($currentUrl)
            $req.Method = "GET"
            $req.UserAgent = "Onyx-Updater/$curVer"
            $req.AllowAutoRedirect = $false
            $req.Timeout = 60000
            $req.ReadWriteTimeout = 60000
            try {
                $rTmp = $req.GetResponse()
                $code = [int]$rTmp.StatusCode
                if ($code -in @(301, 302, 303, 307, 308)) {
                    $loc = [string]$rTmp.Headers["Location"]
                    $rTmp.Close()
                    if (-not $loc) { throw "Redirect missing Location header." }
                    $currentUrl = (New-Object System.Uri([uri]$currentUrl, $loc)).AbsoluteUri
                    continue
                }
                $resp = $rTmp
                break
            } catch [System.Net.WebException] {
                if ($_.Exception.Response) {
                    $re = [System.Net.HttpWebResponse]$_.Exception.Response
                    $ce = [int]$re.StatusCode
                    if ($ce -in @(301, 302, 303, 307, 308)) {
                        $loc = [string]$re.Headers["Location"]
                        $re.Close()
                        if (-not $loc) { throw "Redirect missing Location header." }
                        $currentUrl = (New-Object System.Uri([uri]$currentUrl, $loc)).AbsoluteUri
                        continue
                    }
                    $re.Close()
                }
                throw
            }
        }
        if (-not $resp) { throw "Too many redirects while downloading update." }

        $maxBytes = 262144000 # 250 MB safety cap
        $totalLen = $resp.ContentLength
        $inStream = $resp.GetResponseStream()
        $outStream = [System.IO.File]::Create($zipPath)
        try {
            $buf = New-Object byte[] 32768
            [int64]$received = 0
            while ($true) {
                $n = $inStream.Read($buf, 0, $buf.Length)
                if ($n -le 0) { break }
                $received += $n
                if ($received -gt $maxBytes) { throw "Update package exceeds safety size limit." }
                $outStream.Write($buf, 0, $n)
                if ($totalLen -gt 0) {
                    $pct = [int][Math]::Min(92, [Math]::Max(5, [Math]::Floor(($received * 92.0) / $totalLen)))
                    [System.Threading.Monitor]::Enter($State.UpdateLock)
                    try { $State.UpdateProgressPct = $pct } finally { [System.Threading.Monitor]::Exit($State.UpdateLock) }
                }
            }
        } finally {
            $outStream.Close(); $outStream.Dispose()
            $inStream.Close(); $resp.Close()
        }

        [System.Threading.Monitor]::Enter($State.UpdateLock)
        try { $State.UpdateState = "verifying"; $State.UpdateProgressPct = 95 } finally { [System.Threading.Monitor]::Exit($State.UpdateLock) }

        # Verify SHA-256 digest from GitHub release metadata when present
        if ($assetSha) {
            $expHex = ($assetSha -replace '^sha256:', '').Trim().ToLowerInvariant()
            $actualHex = (Get-FileHash -Path $zipPath -Algorithm SHA256).Hash.ToLowerInvariant()
            if ($expHex -and $actualHex -ne $expHex) {
                throw "SHA-256 verification failed for downloaded update."
            }
        }

        # Validate TargetVersion & SHA-256 strictly before passing on command line (prevents argv injection)
        if ($targetVer -notmatch '^\d+\.\d+\.\d+(?:\.\d+)?(?:-[a-zA-Z0-9._-]+)?$') {
            throw "Invalid target version format."
        }
        if ($assetSha -and ($assetSha -notmatch '^(?:sha256:)?[a-fA-F0-9]{64}$')) {
            throw "Invalid SHA-256 digest format in release metadata."
        }

        # Copy updater.ps1 to %TEMP% so the live updater.ps1 inside RootDir can also be replaced safely
        $tempUpdater = Join-Path $env:TEMP ("onyx_apply_update_" + [guid]::NewGuid().ToString("N").Substring(0, 8) + ".ps1")
        Copy-Item -Path $State.UpdaterScriptPath -Destination $tempUpdater -Force

        # Spawn detached updater helper
        $argsList = @(
            "-NoProfile", "-ExecutionPolicy", "Bypass", "-WindowStyle", "Hidden",
            "-File", "`"$tempUpdater`"",
            "-OldPid", "$($State.ServerPid)",
            "-RootDir", "`"$($State.RootDir)`"",
            "-ZipPath", "`"$zipPath`"",
            "-TargetVersion", "`"$targetVer`"",
            "-OldVersion", "`"$curVer`"",
            "-HttpPort", "$($State.HttpPort)",
            "-HttpsPort", "$($State.HttpsPort)"
        )
        if ($assetSha) { $argsList += @("-ExpectedSha256", "`"$assetSha`"") }
        Start-Process -FilePath "powershell.exe" -ArgumentList $argsList -WindowStyle Hidden | Out-Null

        [System.Threading.Monitor]::Enter($State.UpdateLock)
        try {
            $State.UpdateState = "restarting"
            $State.UpdateProgressPct = 100
        } finally {
            [System.Threading.Monitor]::Exit($State.UpdateLock)
        }
        Write-AgentAuditLog -State $State -RemoteIp $RemoteIp -Action "UPDATE_START" -Target "$curVer -> $targetVer" -Ok $true
        return @{ ok = $true; statusCode = 200; state = "restarting"; targetVersion = $targetVer; currentVersion = $curVer }
    } catch {
        $ei = Get-WebExceptionDetails -Exception $_.Exception
        if ($zipPath -and (Test-Path $zipPath)) { Remove-Item -Path $zipPath -Force -ErrorAction SilentlyContinue }
        if ($tempUpdater -and (Test-Path $tempUpdater)) { Remove-Item -Path $tempUpdater -Force -ErrorAction SilentlyContinue }
        [System.Threading.Monitor]::Enter($State.UpdateLock)
        try {
            $State.UpdateInProgress = $false
            $State.UpdateState = "error"
            $State.UpdateProgressPct = 0
            $State.UpdateError = $ei.Message
        } finally {
            [System.Threading.Monitor]::Exit($State.UpdateLock)
        }
        Write-AgentAuditLog -State $State -RemoteIp $RemoteIp -Action "UPDATE_FAILED" -Target $ei.Message -Ok $false
        return @{ ok = $false; statusCode = 500; error = $ei.Message }
    }
}

# ==============================================================================
# HTTP RESPONSE & CLIENT REQUEST ROUTER
# ==============================================================================
function global:Get-CachedAssetBytes {
    param($State, [string]$FilePath)
    if (-not $FilePath -or -not (Test-Path -LiteralPath $FilePath -PathType Leaf)) { return $null }
    try {
        $fi = Get-Item -LiteralPath $FilePath
        $verKey = "$($fi.LastWriteTimeUtc.Ticks)|$($fi.Length)"
        if ($State -and $State.AssetCacheLock -and $State.AssetCache) {
            [System.Threading.Monitor]::Enter($State.AssetCacheLock)
            try {
                if ($State.AssetCache.ContainsKey($FilePath)) {
                    $ent = $State.AssetCache[$FilePath]
                    if ($ent.Key -eq $verKey) { return $ent.Bytes }
                }
            } finally { [System.Threading.Monitor]::Exit($State.AssetCacheLock) }
            $bytes = [System.IO.File]::ReadAllBytes($FilePath)
            [System.Threading.Monitor]::Enter($State.AssetCacheLock)
            try {
                if ($State.AssetCache.Count -gt 48) { $State.AssetCache.Clear() }
                $State.AssetCache[$FilePath] = @{ Key = $verKey; Bytes = $bytes }
            } finally { [System.Threading.Monitor]::Exit($State.AssetCacheLock) }
            return $bytes
        }
        return [System.IO.File]::ReadAllBytes($FilePath)
    } catch { return $null }
}

function global:Send-HttpResponse {
    param(
        $Stream,
        [int]$StatusCode = 200,
        [string]$ContentType = "text/plain; charset=utf-8",
        [byte[]]$BodyBytes = @(),
        [string]$ExtraHeaders = "",
        [string]$CacheControl = "no-cache, no-store, must-revalidate",
        [bool]$AcceptGzip = $false,
        [string]$IfNoneMatch = "",
        [bool]$IsHttps = $false
    )
    $statusText = switch ($StatusCode) {
        200 { "OK" }
        204 { "No Content" }
        304 { "Not Modified" }
        400 { "Bad Request" }
        401 { "Unauthorized" }
        403 { "Forbidden" }
        404 { "Not Found" }
        405 { "Method Not Allowed" }
        409 { "Conflict" }
        429 { "Too Many Requests" }
        502 { "Bad Gateway" }
        503 { "Service Unavailable" }
        default { "Internal Server Error" }
    }

    $useKeepAlive = [bool]$global:_connKeepAlive -and ($StatusCode -lt 400)
    if (-not $useKeepAlive) { $global:_connKeepAlive = $false }
    $headOnly = [bool]$global:_connHeadOnly
    $connHdr = if ($useKeepAlive) { "Connection: keep-alive`r`nKeep-Alive: timeout=8, max=32`r`n" } else { "Connection: close`r`n" }
    $hstsHdr = if ($IsHttps) { "Strict-Transport-Security: max-age=31536000`r`n" } else { "" }
    $cspHdr = if ($ContentType -like "text/html*") {
        "Content-Security-Policy: default-src 'self'; script-src 'self' 'unsafe-inline'; style-src 'self' 'unsafe-inline'; img-src 'self' data: blob:; connect-src 'self'; font-src 'self' data:; object-src 'none'; frame-ancestors 'self'; base-uri 'self'`r`n"
    } else { "" }

    $etagHdr = ""
    if ($StatusCode -eq 200 -and $CacheControl -like "public*" -and $BodyBytes.Length -gt 0) {
        $sha1 = [System.Security.Cryptography.SHA1]::Create()
        try {
            $tag = ([System.BitConverter]::ToString($sha1.ComputeHash($BodyBytes))).Replace("-", "").Substring(0, 16).ToLowerInvariant()
        } finally { $sha1.Dispose() }
        # Weak ETag is RFC 9110 compliant with Content-Encoding: gzip!
        $etagVal = "W/`"$tag`""
        $etagHdr = "ETag: $etagVal`r`n"
        if ($IfNoneMatch -and ($IfNoneMatch -eq "*" -or $IfNoneMatch.Contains("`"$tag`""))) {
            $hdr304 = "HTTP/1.1 304 Not Modified`r`n" +
                      "Cache-Control: $CacheControl`r`n" +
                      $etagHdr +
                      "Vary: Accept-Encoding`r`n" +
                      "X-Content-Type-Options: nosniff`r`n" +
                      "X-Frame-Options: SAMEORIGIN`r`n" +
                      "Referrer-Policy: no-referrer`r`n" +
                      $hstsHdr +
                      $connHdr + "`r`n"
            $hb304 = [System.Text.Encoding]::ASCII.GetBytes($hdr304)
            $Stream.Write($hb304, 0, $hb304.Length)
            $Stream.Flush()
            return
        }
    }

    $encHdr = ""
    $sendBytes = $BodyBytes
    $isCompressible = ($ContentType -match '^(?:text/|application/(?:json|javascript|manifest\+json)|image/svg\+xml)')
    if ($AcceptGzip -and $isCompressible -and $BodyBytes.Length -ge 1024 -and $StatusCode -eq 200) {
        try {
            $msG = New-Object System.IO.MemoryStream
            $gz = New-Object System.IO.Compression.GZipStream($msG, [System.IO.Compression.CompressionLevel]::Fastest, $true)
            $gz.Write($BodyBytes, 0, $BodyBytes.Length)
            $gz.Close()
            $gz.Dispose()
            $compressed = $msG.ToArray()
            $msG.Dispose()
            if ($compressed.Length -lt $BodyBytes.Length) {
                $sendBytes = $compressed
                $encHdr = "Content-Encoding: gzip`r`nVary: Accept-Encoding`r`n"
            }
        } catch {}
    }

    $header = "HTTP/1.1 $StatusCode $statusText`r`n" +
              "Content-Type: $ContentType`r`n" +
              "Content-Length: $($sendBytes.Length)`r`n" +
              "Cache-Control: $CacheControl`r`n" +
              $etagHdr +
              $encHdr +
              $cspHdr +
              "X-Content-Type-Options: nosniff`r`n" +
              "X-Frame-Options: SAMEORIGIN`r`n" +
              "Referrer-Policy: no-referrer`r`n" +
              "Permissions-Policy: camera=(), microphone=(self), geolocation=()`r`n" +
              $hstsHdr +
              $ExtraHeaders +
              $connHdr + "`r`n"
    $hb = [System.Text.Encoding]::ASCII.GetBytes($header)
    $Stream.Write($hb, 0, $hb.Length)
    if ((-not $headOnly) -and $sendBytes.Length -gt 0) { $Stream.Write($sendBytes, 0, $sendBytes.Length) }
    $Stream.Flush()
}

function global:Invoke-HandleClientConnection {
    param($State, $Client, [bool]$UseTls = $false)
    $sslStream = $null
    $global:_connKeepAlive = $false
    $global:_connHeadOnly = $false
    try {
        $Client.ReceiveTimeout = 5000
        $Client.SendTimeout = 300000
        $remoteIp = $Client.Client.RemoteEndPoint.Address.ToString()
        $socketIsLoopback = ($remoteIp -eq "127.0.0.1" -or $remoteIp -eq "::1" -or $remoteIp -eq "::ffff:127.0.0.1")

        $rawStream = $Client.GetStream()
        $stream = $rawStream
        if ($UseTls -and $State.ServerCert) {
            $sslStream = New-Object System.Net.Security.SslStream($rawStream, $false)
            $sslStream.AuthenticateAsServer($State.ServerCert, $false, [System.Security.Authentication.SslProtocols]::Tls12, $false)
            $stream = $sslStream
        }

        $buffer = New-Object byte[] 65536
        for ($reqNum = 0; $reqNum -lt 32; $reqNum++) {
        if ($State.ShutdownRequested) { break }
        $Client.ReceiveTimeout = if ($reqNum -eq 0) { 5000 } else { 8000 }
        $msHeader = New-Object System.IO.MemoryStream
        $headerEndIndex = -1
        try {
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
        } catch {
            $msHeader.Dispose(); break
        }
        if ($headerEndIndex -lt 0) { $msHeader.Dispose(); break }
        $Client.ReceiveTimeout = 300000

        $allBytes = $msHeader.ToArray()
        $msHeader.Dispose()
        $headerStr = [System.Text.Encoding]::ASCII.GetString($allBytes, 0, $headerEndIndex)
        $lines = $headerStr -split "`r`n"
        $reqLine = $lines[0] -split " "
        $method = $reqLine[0].ToUpper()
        $rawUrl = if ($reqLine.Length -ge 2) { $reqLine[1] } else { "/" }
        $httpVer = if ($reqLine.Length -ge 3) { $reqLine[2].ToUpperInvariant() } else { "HTTP/1.0" }

        [int64]$contentLength = 0; $hasContentLength = $false; $badFraming = $false
        $isChunked = $false; $expectContinue = $false
        $reqHost = ""; $reqForwardedHost = ""; $reqForwardedProto = ""; $reqOrigin = ""; $reqConnHdr = ""
        $cookieHeader = ""; $pinHeader = ""; $authHeader = ""; $cfIp = ""; $cfRay = ""; $xffRaw = ""
        $acceptEncoding = ""; $ifNoneMatch = ""
        $hasProxyForwardHeader = $false; $hasTailscaleUser = $false
        foreach ($l in ($lines | Select-Object -Skip 1)) {
            if ($l -match "(?i)^Content-Length:\s*(.+)$") {
                $clStr = $Matches[1].Trim()
                [int64]$parsedCl = 0
                if (-not [int64]::TryParse($clStr, [System.Globalization.NumberStyles]::None, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$parsedCl)) {
                    $badFraming = $true
                } elseif ($hasContentLength -and $parsedCl -ne $contentLength) {
                    $badFraming = $true
                } else {
                    $contentLength = $parsedCl; $hasContentLength = $true
                }
            }
            elseif ($l -match "(?i)^Transfer-Encoding:\s*.*chunked") { $isChunked = $true }
            elseif ($l -match "(?i)^Expect:\s*100-continue") { $expectContinue = $true }
            elseif ($l -match "(?i)^Connection:\s*(.+)$") { $reqConnHdr = $Matches[1].Trim() }
            elseif ($l -match "(?i)^Host:\s*(.+)$") { $reqHost = $Matches[1].Trim() }
            elseif ($l -match "(?i)^X-Forwarded-Host:\s*(.+)$") { $reqForwardedHost = ($Matches[1] -split ",")[0].Trim(); $hasProxyForwardHeader = $true }
            elseif ($l -match "(?i)^X-Forwarded-Proto:\s*(.+)$") { $reqForwardedProto = ($Matches[1] -split ",")[0].Trim().ToLowerInvariant(); $hasProxyForwardHeader = $true }
            elseif ($l -match "(?i)^Origin:\s*(.+)$") { $reqOrigin = $Matches[1].Trim() }
            elseif ($l -match "(?i)^Cookie:\s*(.+)$") { $cookieHeader = $Matches[1].Trim() }
            elseif ($l -match "(?i)^X-Studio-Pin:\s*(.+)$") { $pinHeader = $Matches[1].Trim() }
            elseif ($l -match "(?i)^Authorization:\s*(.+)$") { $authHeader = $Matches[1].Trim() }
            elseif ($l -match "(?i)^Accept-Encoding:\s*(.+)$") { $acceptEncoding = $Matches[1].Trim() }
            elseif ($l -match "(?i)^If-None-Match:\s*(.+)$") { $ifNoneMatch = $Matches[1].Trim() }
            elseif ($l -match "(?i)^CF-Connecting-IP:\s*(.+)$") { $cfIp = $Matches[1].Trim(); $hasProxyForwardHeader = $true }
            elseif ($l -match "(?i)^CF-Ray:\s*(.+)$") { $cfRay = $Matches[1].Trim(); $hasProxyForwardHeader = $true }
            elseif ($l -match "(?i)^X-Forwarded-For:\s*(.+)$") { $xffRaw = $Matches[1].Trim(); $hasProxyForwardHeader = $true }
            elseif ($l -match "(?i)^Tailscale-User-Login:\s*(.+)$") { $hasTailscaleUser = $true; $hasProxyForwardHeader = $true }
            elseif ($l -match "(?i)^(Forwarded|Via):\s*(.+)$") { $hasProxyForwardHeader = $true }
        }
        $acceptGzip = ($acceptEncoding -match '(?i)\bgzip\b')
        if (-not $pinHeader -and $authHeader -match '(?i)^Bearer\s+(.+)$') {
            $pinHeader = $Matches[1].Trim()
        }

        # DNS Rebinding guard (C2): only grant passwordless local Admin if Host is strictly loopback!
        $hostNoPort = ($reqHost.Trim().ToLowerInvariant() -replace ':\d+$', '')
        $hostIsLoopback = ([string]::IsNullOrEmpty($hostNoPort) -or $hostNoPort -in @("localhost", "127.0.0.1", "[::1]", "::1"))
        $isLocal = ($socketIsLoopback -and (-not $hasProxyForwardHeader) -and $hostIsLoopback)
        $isHttpsOrigin = $UseTls -or ($socketIsLoopback -and $reqForwardedProto -eq "https")

        # Anti-spoofing client IP extraction (C4): take RIGHTMOST XFF entry (appended by local proxy); trust CF-Connecting-IP only with CF-Ray & no Tailscale
        $xffRight = ""
        if ($xffRaw) {
            $xffParts = @($xffRaw -split "," | ForEach-Object { $_.Trim() } | Where-Object { $_ })
            if ($xffParts.Count -gt 0) { $xffRight = $xffParts[$xffParts.Count - 1] }
        }
        $rateLimitIp = if ($socketIsLoopback -and $cfIp -and $cfRay -and (-not $hasTailscaleUser)) { $cfIp }
                       elseif ($socketIsLoopback -and $xffRight) { $xffRight }
                       else { $remoteIp }

        $path = ($rawUrl -split "\?")[0]
        $queryStr = if ($rawUrl.Contains("?")) { ($rawUrl -split "\?", 2)[1] } else { "" }

        $isStreamOrExit = ($path -in @("/api/chat-stream","/api/models/pull","/v1/chat/completions","/api/shutdown","/api/update/apply"))
        $global:_connKeepAlive = ($httpVer -eq "HTTP/1.1" -and ($reqConnHdr -notmatch '(?i)\bclose\b') -and (-not $isStreamOrExit) -and ($reqNum -lt 31))
        $global:_connHeadOnly = ($method -eq "HEAD")

        if ($badFraming -or ($hasContentLength -and $isChunked)) {
            $global:_connKeepAlive = $false
            Send-HttpResponse -Stream $stream -StatusCode 400 -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes("Malformed framing")) -IsHttps $isHttpsOrigin
            break
        }
        if ($expectContinue) {
            $cont = [System.Text.Encoding]::ASCII.GetBytes("HTTP/1.1 100 Continue`r`n`r`n")
            $stream.Write($cont, 0, $cont.Length); $stream.Flush()
        }
        if ($contentLength -lt 0 -or $contentLength -gt 52428800) {
            $global:_connKeepAlive = $false
            Send-HttpResponse -Stream $stream -StatusCode 400 -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes("Payload too large")) -IsHttps $isHttpsOrigin
            break
        }

        $bodyBytesReceived = $allBytes.Length - $headerEndIndex
        $msBody = New-Object System.IO.MemoryStream
        $bodyIncomplete = $false
        if ($isChunked) {
            $global:_connKeepAlive = $false
            $rawChunkBuf = New-Object System.Collections.Generic.List[byte]
            if ($bodyBytesReceived -gt 0) {
                $initSlice = New-Object byte[] $bodyBytesReceived
                [System.Buffer]::BlockCopy($allBytes, $headerEndIndex, $initSlice, 0, $bodyBytesReceived)
                $rawChunkBuf.AddRange($initSlice)
            }
            $pos = 0; $doneChunked = $false; $chunkBad = $false
            while (-not $doneChunked) {
                $crlfIdx = -1
                while ($true) {
                    for ($k = $pos; $k -lt ($rawChunkBuf.Count - 1); $k++) {
                        if ($rawChunkBuf[$k] -eq 13 -and $rawChunkBuf[$k + 1] -eq 10) { $crlfIdx = $k; break }
                    }
                    if ($crlfIdx -ge 0) { break }
                    $rd = $stream.Read($buffer, 0, $buffer.Length)
                    if ($rd -le 0) { $chunkBad = $true; $doneChunked = $true; break }
                    if (($rawChunkBuf.Count + $rd) -gt 53000000) { $chunkBad = $true; $doneChunked = $true; break }
                    $slice = New-Object byte[] $rd
                    [System.Buffer]::BlockCopy($buffer, 0, $slice, 0, $rd)
                    $rawChunkBuf.AddRange($slice)
                }
                if ($crlfIdx -lt 0) { $chunkBad = $true; break }
                $sizeLineLen = $crlfIdx - $pos
                $sizeBytes = New-Object byte[] $sizeLineLen
                $rawChunkBuf.CopyTo($pos, $sizeBytes, 0, $sizeLineLen)
                $sizeToken = (([System.Text.Encoding]::ASCII.GetString($sizeBytes)) -split ';')[0].Trim()
                $chunkLen = 0
                if (-not [int]::TryParse($sizeToken, [System.Globalization.NumberStyles]::HexNumber, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$chunkLen) -or $chunkLen -lt 0) { $chunkBad = $true; break }
                $pos = $crlfIdx + 2
                if ($chunkLen -eq 0) { $doneChunked = $true; break }
                if (($msBody.Length + $chunkLen) -gt 52428800) { $chunkBad = $true; break }
                while (($rawChunkBuf.Count - $pos) -lt ($chunkLen + 2)) {
                    $rd = $stream.Read($buffer, 0, $buffer.Length)
                    if ($rd -le 0) { $chunkBad = $true; $doneChunked = $true; break }
                    if (($rawChunkBuf.Count + $rd) -gt 53000000) { $chunkBad = $true; $doneChunked = $true; break }
                    $slice = New-Object byte[] $rd
                    [System.Buffer]::BlockCopy($buffer, 0, $slice, 0, $rd)
                    $rawChunkBuf.AddRange($slice)
                }
                if ($chunkBad -or ($rawChunkBuf.Count - $pos) -lt $chunkLen) { $chunkBad = $true; break }
                $chunkArr = New-Object byte[] $chunkLen
                $rawChunkBuf.CopyTo($pos, $chunkArr, 0, $chunkLen)
                $msBody.Write($chunkArr, 0, $chunkLen)
                $pos += $chunkLen + 2
                if ($pos -gt 131072) {
                    $rawChunkBuf.RemoveRange(0, $pos)
                    $pos = 0
                }
            }
            if ($chunkBad) { $bodyIncomplete = $true }
        } else {
            if ($contentLength -gt 0) {
                $initTake = [int][Math]::Min([int64]$bodyBytesReceived, $contentLength)
                if ($bodyBytesReceived -gt $contentLength) { $global:_connKeepAlive = $false }
                if ($initTake -gt 0) { $msBody.Write($allBytes, $headerEndIndex, $initTake) }
                while ($msBody.Length -lt $contentLength) {
                    $rem = [int][Math]::Min([int64]$buffer.Length, ($contentLength - $msBody.Length))
                    $read = $stream.Read($buffer, 0, $rem)
                    if ($read -le 0) { $bodyIncomplete = $true; break }
                    $msBody.Write($buffer, 0, $read)
                }
            } elseif ($bodyBytesReceived -gt 0) {
                $global:_connKeepAlive = $false
            }
        }
        $bodyStr = [System.Text.Encoding]::UTF8.GetString($msBody.ToArray())
        $msBody.Dispose()
        if ($bodyIncomplete) {
            $global:_connKeepAlive = $false
            Send-HttpResponse -Stream $stream -StatusCode 400 -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes("Incomplete or malformed request body")) -IsHttps $isHttpsOrigin
            break
        }

        # Fail-closed CSRF Origin check on state-changing methods
        if ($reqOrigin -and $method -in @("POST", "PUT", "DELETE")) {
            try {
                $origUri = [uri]$reqOrigin
                $origAuthority = $origUri.Authority.ToLowerInvariant()
                $hostOk = ($reqHost -and ($origAuthority -eq $reqHost.ToLowerInvariant()))
                $fwdHostOk = ($socketIsLoopback -and $reqForwardedHost -and ($origAuthority -eq $reqForwardedHost.ToLowerInvariant()))
                if (-not ($origAuthority -and ($hostOk -or $fwdHostOk))) {
                    $global:_connKeepAlive = $false
                    Send-HttpResponse -Stream $stream -StatusCode 403 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Cross-Origin request blocked."}')) -IsHttps $isHttpsOrigin
                    break
                }
            } catch {
                $global:_connKeepAlive = $false
                Send-HttpResponse -Stream $stream -StatusCode 403 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Malformed Cross-Origin request blocked."}')) -IsHttps $isHttpsOrigin
                break
            }
        }

        if ($method -eq "OPTIONS") { Send-HttpResponse -Stream $stream -StatusCode 204 -IsHttps $isHttpsOrigin; if (-not $global:_connKeepAlive) { break } else { continue } }

        # Resolve session cookie & RBAC role
        $sessionToken = ""
        if ($cookieHeader -match 'onyx_session=([a-f0-9]+)') { $sessionToken = $Matches[1] }
        $sessionInfo = Get-StudioSession -State $State -Token $sessionToken
        $isAuthorized = $false; $sessionRole = ""; $sessionUserId = ""; $sessionUsername = ""; $sessionPerms = $null
        if ($sessionInfo.Valid -and $sessionInfo.UserId) {
            $isAuthorized = $true; $sessionRole = $sessionInfo.Role
            $sessionUserId = [string]$sessionInfo.UserId
            $sessionUsername = [string]$sessionInfo.Username
            $sessionPerms = $sessionInfo.Permissions
        } elseif ($isLocal) {
            $isAuthorized = $true; $sessionRole = "admin"
            $sessionPerms = @{ allowWebSearch = $true; allowUncensored = $true; allowCloudModels = $true; allowAgent = $true; allowedWorkspaces = @("*") }
        } elseif ($sessionInfo.Valid) {
            $isAuthorized = $true; $sessionRole = $sessionInfo.Role
            $sessionUserId = [string]$sessionInfo.UserId
            $sessionUsername = [string]$sessionInfo.Username
            $sessionPerms = $sessionInfo.Permissions
        }

        $guestCfg = Get-GuestConfig -State $State
        if (-not $isAuthorized -and $pinHeader) {
            if ((Test-RemoteLockout -State $State -RemoteIp $rateLimitIp) -eq 0) {
                $savedPin = Get-StudioPin -State $State
                if (Test-SecretEqual -A $pinHeader -B $savedPin) {
                    [void](Register-AuthAttempt -State $State -RemoteIp $rateLimitIp -Success $true)
                    $isAuthorized = $true; $sessionRole = "admin"
                    $sessionPerms = @{ allowWebSearch = $true; allowUncensored = $true; allowCloudModels = $true; allowAgent = $true; allowedWorkspaces = @("*") }
                } elseif ($guestCfg.enabled -and $guestCfg.pin -and (Test-SecretEqual -A $pinHeader -B $guestCfg.pin) -and (-not (Test-SecretEqual -A $guestCfg.pin -B $savedPin))) {
                    [void](Register-AuthAttempt -State $State -RemoteIp $rateLimitIp -Success $true)
                    $isAuthorized = $true; $sessionRole = "guest"
                } else {
                    [void](Register-AuthAttempt -State $State -RemoteIp $rateLimitIp -Success $false)
                }
            }
        }
        $isAdmin = ($isAuthorized -and $sessionRole -eq "admin")
        $isMember = ($isAuthorized -and $sessionRole -eq "member")
        $canUseChats = ($isAdmin -or $isMember)
        $userChatsDir = if ($isMember -and (Get-Command Get-UserChatsDir -ErrorAction SilentlyContinue)) { Get-UserChatsDir -State $State -UserId $sessionUserId } else { "" }
        $effAllowUncensored = if ($isAdmin) { $true } elseif ($isMember -and $sessionPerms) { [bool]$sessionPerms.allowUncensored } else { [bool]$guestCfg.allowUncensored }
        $effAllowWebSearch = if ($isAdmin) { $true } elseif ($isMember -and $sessionPerms) { [bool]$sessionPerms.allowWebSearch } else { [bool]$guestCfg.allowWebSearch }
        $effAllowCloud = if ($isAdmin) { $true } elseif ($isMember -and $sessionPerms) { [bool]$sessionPerms.allowCloudModels } else { [bool]$guestCfg.allowCloudModels }
        $effAllowAgent = if ($isAdmin) { $true } elseif ($isMember -and $sessionPerms) { [bool]$sessionPerms.allowAgent } else { $false }
        $effAllowedWorkspaces = if ($isAdmin) { @("*") } elseif ($isMember -and $sessionPerms -and $sessionPerms.allowedWorkspaces) { @($sessionPerms.allowedWorkspaces) } else { @() }

        # Public PWA & static assets (fetched without cookies by iOS Safari / browsers)
        $iconsDir = $State.IconsDir
        if ($path -eq "/favicon.ico" -or $path -eq "/icon-32.png") {
            $ab = Get-CachedAssetBytes -State $State -FilePath (Join-Path $iconsDir "icon-32.png")
            if ($ab) {
                Send-HttpResponse -Stream $stream -ContentType "image/png" -BodyBytes $ab -CacheControl "public, max-age=86400" -IfNoneMatch $ifNoneMatch -IsHttps $isHttpsOrigin
            } else { Send-HttpResponse -Stream $stream -StatusCode 204 -IsHttps $isHttpsOrigin }
        }
        elseif ($path -in @("/apple-touch-icon.png", "/apple-touch-icon-precomposed.png", "/icon-192.png", "/icon-512.png")) {
            $iconFile = switch ($path) { "/icon-192.png" { "icon-192.png" } "/icon-512.png" { "icon-512.png" } default { "apple-touch-icon.png" } }
            $ab = Get-CachedAssetBytes -State $State -FilePath (Join-Path $iconsDir $iconFile)
            if ($ab) {
                Send-HttpResponse -Stream $stream -ContentType "image/png" -BodyBytes $ab -CacheControl "public, max-age=86400" -IfNoneMatch $ifNoneMatch -IsHttps $isHttpsOrigin
            } else { Send-HttpResponse -Stream $stream -StatusCode 404 -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes("Icon not found")) -IsHttps $isHttpsOrigin }
        }
        elseif ($path -eq "/onyx-mark.svg") {
            $ab = Get-CachedAssetBytes -State $State -FilePath (Join-Path $iconsDir "onyx-mark.svg")
            if ($ab) {
                Send-HttpResponse -Stream $stream -ContentType "image/svg+xml; charset=utf-8" -BodyBytes $ab -CacheControl "public, max-age=86400" -AcceptGzip $acceptGzip -IfNoneMatch $ifNoneMatch -IsHttps $isHttpsOrigin
            } else { Send-HttpResponse -Stream $stream -StatusCode 404 -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes("SVG not found")) -IsHttps $isHttpsOrigin }
        }
        elseif ($path -eq "/manifest.webmanifest") {
            $ab = Get-CachedAssetBytes -State $State -FilePath (Join-Path $State.BaseDir "manifest.webmanifest")
            if ($ab) {
                Send-HttpResponse -Stream $stream -ContentType "application/manifest+json; charset=utf-8" -BodyBytes $ab -CacheControl "public, max-age=0, must-revalidate" -AcceptGzip $acceptGzip -IfNoneMatch $ifNoneMatch -IsHttps $isHttpsOrigin
            } else { Send-HttpResponse -Stream $stream -StatusCode 404 -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes("Manifest not found")) -IsHttps $isHttpsOrigin }
        }
        elseif ($path -eq "/i18n.js") {
            $ab = Get-CachedAssetBytes -State $State -FilePath (Join-Path $State.BaseDir "i18n.js")
            if ($ab) {
                Send-HttpResponse -Stream $stream -ContentType "application/javascript; charset=utf-8" -BodyBytes $ab -CacheControl "public, max-age=0, must-revalidate" -AcceptGzip $acceptGzip -IfNoneMatch $ifNoneMatch -IsHttps $isHttpsOrigin
            } else { Send-HttpResponse -Stream $stream -StatusCode 404 -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes("i18n.js not found")) -IsHttps $isHttpsOrigin }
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
                $ab = Get-CachedAssetBytes -State $State -FilePath (Join-Path $State.VendorDir $fileName)
                if ($ab) {
                    Send-HttpResponse -Stream $stream -ContentType $allowed[$fileName] -BodyBytes $ab -CacheControl "public, max-age=86400" -AcceptGzip $acceptGzip -IfNoneMatch $ifNoneMatch -IsHttps $isHttpsOrigin
                } else { Send-HttpResponse -Stream $stream -StatusCode 404 -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes("Asset not found")) -IsHttps $isHttpsOrigin }
            } else { Send-HttpResponse -Stream $stream -StatusCode 404 -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes("Forbidden asset")) -IsHttps $isHttpsOrigin }
        }
        elseif ($path -eq "/api/auth/status") {
            $lockSecs = if (-not $isLocal) { Test-RemoteLockout -State $State -RemoteIp $rateLimitIp } else { 0 }
            $respObj = @{ isLocal = $isLocal; authenticated = $isAuthorized; role = $sessionRole; userId = $sessionUserId; username = $sessionUsername; lockedOutSeconds = $lockSecs; systemLocale = (Get-SystemLocaleCode) }
            if ($isAdmin) {
                $respObj.isLocalPinRevealable = $isLocal
                if ($isLocal) { $respObj.adminPin = Get-StudioPin -State $State }
                $respObj.permissions = @{ allowUncensored = $true; allowWebSearch = $true; allowCloudModels = $true; allowAgent = $true; allowedWorkspaces = @("*") }
            } elseif ($isAuthorized) {
                $respObj.guestPermissions = @{ allowUncensored = $effAllowUncensored; allowWebSearch = $effAllowWebSearch; allowCloudModels = $effAllowCloud; allowAgent = $effAllowAgent }
                $respObj.permissions = @{ allowUncensored = $effAllowUncensored; allowWebSearch = $effAllowWebSearch; allowCloudModels = $effAllowCloud; allowAgent = $effAllowAgent; allowedWorkspaces = $effAllowedWorkspaces }
            }
            Send-HttpResponse -Stream $stream -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes(($respObj | ConvertTo-Json -Depth 5 -Compress))) -IsHttps $isHttpsOrigin
        }
        elseif ($path -eq "/api/auth/login") {
            if ($method -ne "POST") {
                Send-HttpResponse -Stream $stream -StatusCode 405 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Method not allowed."}')) -IsHttps $isHttpsOrigin
                break
            }
            $lockSecs = Test-RemoteLockout -State $State -RemoteIp $rateLimitIp
            if ($lockSecs -eq 0 -and $socketIsLoopback -and $hasProxyForwardHeader) {
                $proxyRl = Test-RateLimit -State $State -BucketName "proxy_login" -Key "global" -Limit 20 -WindowSec 60
                if ($proxyRl -gt 0) { $lockSecs = $proxyRl }
            }
            if ($lockSecs -gt 0) {
                $ej = (@{ ok = $false; lockedOutSeconds = $lockSecs; error = "Too many failed attempts. Wait $lockSecs seconds." } | ConvertTo-Json -Compress)
                Send-HttpResponse -Stream $stream -StatusCode 429 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes($ej)) -IsHttps $isHttpsOrigin
                break
            }
            $loginPayload = $null
            try { $loginPayload = $bodyStr | ConvertFrom-Json } catch {}
            $attemptUser = if ($loginPayload -and $loginPayload.username) { ([string]$loginPayload.username).Trim() } else { "" }
            $attemptPin = if ($loginPayload) { ([string]$loginPayload.pin).Trim() } else { "" }
            $savedPin = Get-StudioPin -State $State
            $loginRole = ""; $loginUserId = ""; $loginUsername = ""; $loginPerms = $null
            if ($attemptUser -and (Get-Command Test-UserCredentials -ErrorAction SilentlyContinue)) {
                $uMatch = Test-UserCredentials -State $State -Username $attemptUser -Secret $attemptPin
                if ($uMatch) {
                    $loginRole = [string]$uMatch.role
                    $loginUserId = [string]$uMatch.id
                    $loginUsername = [string]$uMatch.username
                    $loginPerms = $uMatch.permissions
                }
            } else {
                if ($attemptPin -and (Test-SecretEqual -A $attemptPin -B $savedPin)) { $loginRole = "admin" }
                elseif ($guestCfg.enabled -and $guestCfg.pin -and (Test-SecretEqual -A $attemptPin -B $guestCfg.pin) -and (-not (Test-SecretEqual -A $guestCfg.pin -B $savedPin))) { $loginRole = "guest" }
            }

            if ($loginRole) {
                [void](Register-AuthAttempt -State $State -RemoteIp $rateLimitIp -Success $true)
                $tok = New-StudioSessionToken -State $State -RemoteIp $rateLimitIp -Role $loginRole -UserId $loginUserId -Username $loginUsername -Permissions $loginPerms
                $maxAge = if ($loginRole -eq "guest") { 86400 } else { 604800 }
                $secAttr = if ($isHttpsOrigin) { "; Secure" } else { "" }
                $cookieHdr = "Set-Cookie: onyx_session=$tok; Path=/; HttpOnly; SameSite=Lax; Max-Age=$maxAge$secAttr`r`n"
                Write-AgentAuditLog -State $State -RemoteIp $rateLimitIp -Action "LOGIN_$($loginRole.ToUpperInvariant())" -Target $(if ($loginUsername) { "user=$loginUsername" } else { "Session issued" }) -Ok $true
                $okObj = @{ ok = $true; role = $loginRole; userId = $loginUserId; username = $loginUsername }
                if ($loginRole -eq "guest") {
                    $okObj.guestPermissions = @{ allowUncensored = [bool]$guestCfg.allowUncensored; allowWebSearch = [bool]$guestCfg.allowWebSearch; allowCloudModels = [bool]$guestCfg.allowCloudModels }
                } elseif ($loginRole -eq "member" -and $loginPerms) {
                    $okObj.guestPermissions = @{ allowUncensored = [bool]$loginPerms.allowUncensored; allowWebSearch = [bool]$loginPerms.allowWebSearch; allowCloudModels = [bool]$loginPerms.allowCloudModels; allowAgent = [bool]$loginPerms.allowAgent }
                    $okObj.permissions = $loginPerms
                }
                Send-HttpResponse -Stream $stream -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes(($okObj | ConvertTo-Json -Depth 5 -Compress))) -ExtraHeaders $cookieHdr -IsHttps $isHttpsOrigin
            } else {
                $failCount = Register-AuthAttempt -State $State -RemoteIp $rateLimitIp -Success $false
                Write-AgentAuditLog -State $State -RemoteIp $rateLimitIp -Action "LOGIN_FAILED" -Target "Attempt $failCount/5" -Ok $false
                $rem = [Math]::Max(0, 5 - $failCount)
                $failMsg = if ($rem -eq 0) { "Incorrect credentials. Locked for 60 seconds." } else { "Incorrect credentials ($failCount/5 attempts)." }
                $ej = (@{ ok = $false; attemptsUsed = $failCount; remainingAttempts = $rem; error = $failMsg } | ConvertTo-Json -Compress)
                Send-HttpResponse -Stream $stream -StatusCode 401 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes($ej)) -IsHttps $isHttpsOrigin
            }
        }
        elseif ($path -eq "/api/auth/logout") {
            if ($method -ne "POST") {
                Send-HttpResponse -Stream $stream -StatusCode 405 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Method not allowed."}')) -IsHttps $isHttpsOrigin
                break
            }
            Remove-StudioSession -State $State -Token $sessionToken
            $secAttr = if ($isHttpsOrigin) { "; Secure" } else { "" }
            $cookieHdr = "Set-Cookie: onyx_session=; Path=/; HttpOnly; SameSite=Lax; Max-Age=0$secAttr`r`n"
            Send-HttpResponse -Stream $stream -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":true}')) -ExtraHeaders $cookieHdr -IsHttps $isHttpsOrigin
        }
        elseif ($path.StartsWith("/v1/") -and -not $isAuthorized) {
            Send-HttpResponse -Stream $stream -StatusCode 401 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"error":{"message":"Authentication required. Provide Authorization: Bearer <PIN>.","type":"auth_error"}}')) -IsHttps $isHttpsOrigin
        }
        elseif ($path -eq "/v1/models") {
            if (-not $isAdmin) {
                Send-HttpResponse -Stream $stream -StatusCode 403 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"error":{"message":"Admin access required for OpenAI-compatible API.","type":"permission_error"}}')) -IsHttps $isHttpsOrigin
            } else {
                $mInfo = Get-AvailableModels -State $State -AllowUncensored $true
                $nowUnix = [int64][Math]::Floor(([DateTime]::UtcNow - [DateTime]::new(1970, 1, 1, 0, 0, 0, [DateTimeKind]::Utc)).TotalSeconds)
                $dataArr = @($mInfo.models | ForEach-Object {
                    $ownerTag = if ($_.isLocalLlama) { "llama-server" } elseif ($_.isExternalLlama) { "external-llama" } elseif ($_.providerName) { [string]$_.providerName } else { "ollama" }
                    @{ id = [string]$_.id; object = "model"; created = $nowUnix; owned_by = $ownerTag }
                })
                $oJson = (@{ object = "list"; data = $dataArr } | ConvertTo-Json -Depth 4 -Compress)
                Send-HttpResponse -Stream $stream -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes($oJson)) -IsHttps $isHttpsOrigin
            }
        }
        elseif ($path -eq "/v1/chat/completions") {
            if ($method -ne "POST") {
                Send-HttpResponse -Stream $stream -StatusCode 405 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"error":{"message":"Method not allowed.","type":"invalid_request_error"}}')) -IsHttps $isHttpsOrigin
            } elseif (-not $isAdmin) {
                Send-HttpResponse -Stream $stream -StatusCode 403 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"error":{"message":"Admin access required for OpenAI-compatible API.","type":"permission_error"}}')) -IsHttps $isHttpsOrigin
            } else {
                $rl = Test-RateLimit -State $State -BucketName "chat" -Key $rateLimitIp -Limit 30 -WindowSec 60
                if ($rl -gt 0) {
                    Send-HttpResponse -Stream $stream -StatusCode 429 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes("{`"error`":{`"message`":`"Rate limit exceeded. Retry in ${rl}s.`",`"type`":`"rate_limit_error`"}}")) -IsHttps $isHttpsOrigin
                } else {
                    $oReq = $null
                    try { $oReq = ConvertFrom-JsonLarge -JsonText $bodyStr } catch {}
                    if (-not $oReq -or -not $oReq.model -or -not $oReq.messages) {
                        Send-HttpResponse -Stream $stream -StatusCode 400 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"error":{"message":"model and messages are required.","type":"invalid_request_error"}}')) -IsHttps $isHttpsOrigin
                    } else {
                        $wantStream = [bool]$oReq.stream
                        # Convert OpenAI multimodal content arrays (text + image_url base64) cleanly to Ollama format
                        $normMsgs = @()
                        foreach ($om in @($oReq.messages)) {
                            if ($om.content -is [System.Collections.IEnumerable] -and -not ($om.content -is [string])) {
                                $txtParts = @(); $imgParts = @()
                                foreach ($part in $om.content) {
                                    if ($part.type -eq "text" -and $part.text) { $txtParts += [string]$part.text }
                                    elseif ($part.type -eq "image_url" -and $part.image_url -and $part.image_url.url -match '^data:image/[^;]+;base64,([A-Za-z0-9+/=]+)$') { $imgParts += $Matches[1] }
                                }
                                $nm = @{ role = [string]$om.role; content = ($txtParts -join "`n") }
                                if ($imgParts.Count -gt 0) { $nm.images = $imgParts }
                                $normMsgs += $nm
                            } else {
                                $normMsgs += $om
                            }
                        }
                        $olBody = @{ model = [string]$oReq.model; messages = @(Repair-ConversationToolSequence -Messages $normMsgs); stream = $wantStream }
                        $oOpts = @{}
                        if ($null -ne $oReq.temperature) { $oOpts.temperature = [double]$oReq.temperature }
                        if ($null -ne $oReq.top_p) { $oOpts.top_p = [double]$oReq.top_p }
                        if ($null -ne $oReq.max_tokens) { $oOpts.num_predict = [Math]::Max(1, [Math]::Min(16384, [int]$oReq.max_tokens)) }
                        if ($null -ne $oReq.seed) { $oOpts.seed = [int]$oReq.seed }
                        if ($oReq.stop) { $oOpts.stop = @($oReq.stop) }
                        if ($oOpts.Count -gt 0) { $olBody.options = $oOpts }
                        if ($oReq.tools -and @($oReq.tools).Count -gt 0) { $olBody.tools = @($oReq.tools) }
                        $pb = [System.Text.Encoding]::UTF8.GetBytes((ConvertTo-JsonLarge -InputObject $olBody))
                        $cmplId = "chatcmpl-" + [guid]::NewGuid().ToString("N").Substring(0, 12)
                        $createdTs = [int64][Math]::Floor(([DateTime]::UtcNow - [DateTime]::new(1970, 1, 1, 0, 0, 0, [DateTimeKind]::Utc)).TotalSeconds)
                        $oModelStr = [string]$oReq.model
                        if ($oModelStr -match '^provider:([^:]+):(.+)$' -and (Get-Command Get-ProviderById -ErrorAction SilentlyContinue) -and (Get-Command Invoke-CloudProviderSseCore -ErrorAction SilentlyContinue)) {
                            $v1ProvId = $Matches[1]; $v1ModelId = $Matches[2]
                            $v1Prov = Get-ProviderById -State $State -ProviderId $v1ProvId -MaskSecrets $false
                            if (-not $v1Prov -or -not $v1Prov.enabled) {
                                Send-HttpResponse -Stream $stream -StatusCode 404 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"error":{"message":"Provider not found or disabled.","type":"invalid_request_error"}}')) -IsHttps $isHttpsOrigin
                            } else {
                                $v1Temp = if ($null -ne $oReq.temperature) { [double]$oReq.temperature } else { $null }
                                $v1Tools = if ($oReq.tools -and @($oReq.tools).Count -gt 0) { @($oReq.tools) } else { @() }
                                $v1SseStarted = $false
                                try {
                                    if ($wantStream) {
                                        $sseHdr = "HTTP/1.1 200 OK`r`nContent-Type: text/event-stream; charset=utf-8`r`nCache-Control: no-cache, no-transform`r`nX-Accel-Buffering: no`r`nConnection: close`r`n`r`n"
                                        $shb = [System.Text.Encoding]::ASCII.GetBytes($sseHdr)
                                        $stream.Write($shb, 0, $shb.Length); $stream.Flush()
                                        $v1SseStarted = $true
                                        $v1Cb = {
                                            param($td, $cd)
                                            $dl = @{}
                                            if ($td) { $dl.reasoning_content = [string]$td }
                                            if ($cd) { $dl.content = [string]$cd }
                                            $chunk = @{ id = $cmplId; object = "chat.completion.chunk"; created = $createdTs; model = $oModelStr; choices = @(@{ index = 0; delta = $dl; finish_reason = $null }) }
                                            $sb = [System.Text.Encoding]::UTF8.GetBytes("data: " + (ConvertTo-JsonLarge -InputObject $chunk) + "`n`n")
                                            $stream.Write($sb, 0, $sb.Length); $stream.Flush()
                                        }
                                        $v1Res = Invoke-CloudProviderSseCore -State $State -Provider $v1Prov -ModelId $v1ModelId -Messages $normMsgs -ToolSchemas $v1Tools -Temperature $v1Temp -OwnerScope "admin" -OnDelta $v1Cb
                                        $endDelta = @{}
                                        $finR = if ($v1Res.ToolCalls -and $v1Res.ToolCalls.Count -gt 0) { $endDelta.tool_calls = @($v1Res.ToolCalls); "tool_calls" } else { "stop" }
                                        $endObj = @{ id = $cmplId; object = "chat.completion.chunk"; created = $createdTs; model = $oModelStr; choices = @(@{ index = 0; delta = $endDelta; finish_reason = $finR }) }
                                        $eb = [System.Text.Encoding]::UTF8.GetBytes("data: " + (ConvertTo-JsonLarge -InputObject $endObj) + "`n`ndata: [DONE]`n`n")
                                        $stream.Write($eb, 0, $eb.Length); $stream.Flush()
                                    } else {
                                        $v1Res = Invoke-CloudProviderSseCore -State $State -Provider $v1Prov -ModelId $v1ModelId -Messages $normMsgs -ToolSchemas $v1Tools -Temperature $v1Temp -OwnerScope "admin"
                                        $msgOut = @{ role = "assistant"; content = [string]$v1Res.Content }
                                        $finReason = "stop"
                                        if ($v1Res.ToolCalls -and $v1Res.ToolCalls.Count -gt 0) { $msgOut.tool_calls = @($v1Res.ToolCalls); $finReason = "tool_calls" }
                                        $pTok = [int]$v1Res.PromptEvalCount; $cTok = [int]$v1Res.EvalCount
                                        $resObj = @{
                                            id = $cmplId; object = "chat.completion"; created = $createdTs; model = $oModelStr
                                            choices = @(@{ index = 0; message = $msgOut; finish_reason = $finReason })
                                            usage = @{ prompt_tokens = $pTok; completion_tokens = $cTok; total_tokens = ($pTok + $cTok) }
                                        }
                                        Send-HttpResponse -Stream $stream -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes((ConvertTo-JsonLarge -InputObject $resObj))) -IsHttps $isHttpsOrigin
                                    }
                                } catch {
                                    $ei = Get-WebExceptionDetails -Exception $_.Exception
                                    if (-not $v1SseStarted) {
                                        Send-HttpResponse -Stream $stream -StatusCode 502 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes((@{ error = @{ message = $ei.Message; type = "upstream_error" } } | ConvertTo-Json -Depth 4 -Compress))) -IsHttps $isHttpsOrigin
                                    }
                                }
                            }
                            return
                        }
                        $sseStarted = $false
                        $hReq = $null; $hResp = $null; $rdr = $null
                        try {
                            $olBaseV1 = Get-OllamaBaseUrl -State $State
                            $hReq = [System.Net.HttpWebRequest]::Create("$olBaseV1/api/chat")
                            $hReq.Method = "POST"; $hReq.ContentType = "application/json; charset=utf-8"
                            $hReq.Timeout = 240000; $hReq.ReadWriteTimeout = 180000
                            $rs = $hReq.GetRequestStream(); $rs.Write($pb, 0, $pb.Length); $rs.Close()
                            $hResp = $hReq.GetResponse()
                            $rdr = New-Object System.IO.StreamReader($hResp.GetResponseStream(), [System.Text.Encoding]::UTF8)
                            if ($wantStream) {
                                $sseHdr = "HTTP/1.1 200 OK`r`nContent-Type: text/event-stream; charset=utf-8`r`nCache-Control: no-cache, no-transform`r`nX-Accel-Buffering: no`r`nConnection: close`r`n`r`n"
                                $shb = [System.Text.Encoding]::ASCII.GetBytes($sseHdr)
                                $stream.Write($shb, 0, $shb.Length); $stream.Flush()
                                $sseStarted = $true
                                while (-not $rdr.EndOfStream) {
                                    $ln = $rdr.ReadLine()
                                    if ([string]::IsNullOrWhiteSpace($ln)) { continue }
                                    $ck = $null; try { $ck = ConvertFrom-JsonLarge -JsonText $ln } catch { continue }
                                    $delta = @{}
                                    if ($ck -and $ck["message"]) {
                                        if ($ck["message"]["content"]) { $delta.content = [string]$ck["message"]["content"] }
                                        if ($ck["message"]["tool_calls"]) { $delta.tool_calls = @($ck["message"]["tool_calls"]) }
                                    }
                                    $fin = if ($ck -and $ck["done"]) { if ($delta.tool_calls) { "tool_calls" } else { "stop" } } else { $null }
                                    $sseObj = @{ id = $cmplId; object = "chat.completion.chunk"; created = $createdTs; model = [string]$oReq.model; choices = @(@{ index = 0; delta = $delta; finish_reason = $fin }) }
                                    $sseLine = "data: " + (ConvertTo-JsonLarge -InputObject $sseObj) + "`n`n"
                                    $sb = [System.Text.Encoding]::UTF8.GetBytes($sseLine)
                                    $stream.Write($sb, 0, $sb.Length); $stream.Flush()
                                }
                                $doneB = [System.Text.Encoding]::ASCII.GetBytes("data: [DONE]`n`n")
                                $stream.Write($doneB, 0, $doneB.Length); $stream.Flush()
                            } else {
                                $fullTxt = $rdr.ReadToEnd()
                                $fj = ConvertFrom-JsonLarge -JsonText $fullTxt
                                $msgOut = @{ role = "assistant"; content = $(if ($fj -and $fj["message"] -and $fj["message"]["content"]) { [string]$fj["message"]["content"] } else { "" }) }
                                $finReason = "stop"
                                if ($fj -and $fj["message"] -and $fj["message"]["tool_calls"] -and @($fj["message"]["tool_calls"]).Count -gt 0) {
                                    $msgOut.tool_calls = @($fj["message"]["tool_calls"])
                                    $finReason = "tool_calls"
                                }
                                $pTok = if ($fj -and $null -ne $fj["prompt_eval_count"]) { [int]$fj["prompt_eval_count"] } else { 0 }
                                $cTok = if ($fj -and $null -ne $fj["eval_count"]) { [int]$fj["eval_count"] } else { 0 }
                                $resObj = @{
                                    id = $cmplId; object = "chat.completion"; created = $createdTs; model = [string]$oReq.model
                                    choices = @(@{ index = 0; message = $msgOut; finish_reason = $finReason })
                                    usage = @{ prompt_tokens = $pTok; completion_tokens = $cTok; total_tokens = ($pTok + $cTok) }
                                }
                                Send-HttpResponse -Stream $stream -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes((ConvertTo-JsonLarge -InputObject $resObj))) -IsHttps $isHttpsOrigin
                            }
                        } catch {
                            $ei = Get-WebExceptionDetails -Exception $_.Exception
                            if (-not $sseStarted) {
                                Send-HttpResponse -Stream $stream -StatusCode 502 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes((@{ error = @{ message = $ei.Message; type = "upstream_error" } } | ConvertTo-Json -Depth 4 -Compress))) -IsHttps $isHttpsOrigin
                            }
                        } finally {
                            if ($hReq) { try { $hReq.Abort() } catch {} }
                            if ($rdr) { try { $rdr.Close() } catch {} }
                            if ($hResp) { try { $hResp.Close() } catch {} }
                        }
                    }
                }
            }
        }
        elseif ($path.StartsWith("/api/") -and -not $isAuthorized) {
            Send-HttpResponse -Stream $stream -StatusCode 401 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"authError":true,"error":"Remote authentication required. Enter your PIN."}')) -IsHttps $isHttpsOrigin
        }
        elseif ($path -eq "/api/auth/guest-config") {
            if (-not $isAdmin) {
                Send-HttpResponse -Stream $stream -StatusCode 403 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Admin access required."}')) -IsHttps $isHttpsOrigin
            } elseif ($method -eq "GET") {
                $cfgJson = (@{ ok = $true; enabled = [bool]$guestCfg.enabled; hasPin = (-not [string]::IsNullOrWhiteSpace($guestCfg.pin)); pin = [string]$guestCfg.pin; allowUncensored = [bool]$guestCfg.allowUncensored; allowWebSearch = [bool]$guestCfg.allowWebSearch; allowCloudModels = [bool]$guestCfg.allowCloudModels } | ConvertTo-Json -Compress)
                Send-HttpResponse -Stream $stream -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes($cfgJson)) -IsHttps $isHttpsOrigin
            } elseif ($method -eq "POST") {
                $gp = $null
                try { $gp = $bodyStr | ConvertFrom-Json } catch {}
                $en = if ($gp) { [bool]$gp.enabled } else { $false }
                $gPin = if ($gp -and $gp.pin) { ([string]$gp.pin).Trim() } else { "" }
                $allowUnc = if ($gp) { [bool]$gp.allowUncensored } else { $false }
                $allowWeb = if ($gp) { [bool]$gp.allowWebSearch } else { $false }
                $allowCld = if ($gp) { [bool]$gp.allowCloudModels } else { $false }
                $adminPin = Get-StudioPin -State $State
                if ($en -and ($gPin.Length -lt 4 -or $gPin.Length -gt 32)) {
                    Send-HttpResponse -Stream $stream -StatusCode 400 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Guest PIN must be 4–32 characters."}')) -IsHttps $isHttpsOrigin
                } elseif ($gPin -and (Test-SecretEqual -A $gPin -B $adminPin)) {
                    Send-HttpResponse -Stream $stream -StatusCode 400 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Guest PIN must differ from the Admin PIN."}')) -IsHttps $isHttpsOrigin
                } else {
                    $savedG = Set-GuestConfig -State $State -Enabled $en -Pin $gPin -AllowUncensored $allowUnc -AllowWebSearch $allowWeb -AllowCloudModels $allowCld
                    Revoke-GuestSessions -State $State
                    Write-AgentAuditLog -State $State -RemoteIp $rateLimitIp -Action "GUEST_CONFIG" -Target "enabled=$($savedG.enabled) unc=$allowUnc web=$allowWeb cloud=$allowCld" -Ok $true
                    $respG = (@{ ok = $true; enabled = $savedG.enabled; allowUncensored = $savedG.allowUncensored; allowWebSearch = $savedG.allowWebSearch; allowCloudModels = $savedG.allowCloudModels } | ConvertTo-Json -Compress)
                    Send-HttpResponse -Stream $stream -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes($respG)) -IsHttps $isHttpsOrigin
                }
            } else {
                Send-HttpResponse -Stream $stream -StatusCode 405 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Method not allowed."}')) -IsHttps $isHttpsOrigin
            }
        }
        elseif ($path -eq "/api/auth/change-pin") {
            if ($method -ne "POST") {
                Send-HttpResponse -Stream $stream -StatusCode 405 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Method not allowed."}')) -IsHttps $isHttpsOrigin
            } elseif (-not $isAdmin) {
                Send-HttpResponse -Stream $stream -StatusCode 403 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Guests cannot change the Admin PIN."}')) -IsHttps $isHttpsOrigin
            } else {
                $pp = $null
                try { $pp = $bodyStr | ConvertFrom-Json } catch {}
                $curPin = if ($pp) { ([string]$pp.currentPin).Trim() } else { "" }
                $newPin = if ($pp) { ([string]$pp.newPin).Trim() } else { "" }
                $savedPin = Get-StudioPin -State $State
                $lockSecs = if (-not $isLocal) { Test-RemoteLockout -State $State -RemoteIp $rateLimitIp } else { 0 }
                if ($lockSecs -gt 0) {
                    Send-HttpResponse -Stream $stream -StatusCode 429 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes((@{ ok = $false; lockedOutSeconds = $lockSecs; error = "Too many failed attempts. Wait $lockSecs seconds." } | ConvertTo-Json -Compress))) -IsHttps $isHttpsOrigin
                } elseif (-not $isLocal -and (-not (Test-SecretEqual -A $curPin -B $savedPin))) {
                    [void](Register-AuthAttempt -State $State -RemoteIp $rateLimitIp -Success $false)
                    Send-HttpResponse -Stream $stream -StatusCode 403 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Current Admin PIN is incorrect."}')) -IsHttps $isHttpsOrigin
                } elseif ($newPin.Length -lt 4 -or $newPin.Length -gt 32) {
                    Send-HttpResponse -Stream $stream -StatusCode 400 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"New PIN must be 4–32 characters."}')) -IsHttps $isHttpsOrigin
                } elseif ($guestCfg.pin -and (Test-SecretEqual -A $newPin -B $guestCfg.pin)) {
                    Send-HttpResponse -Stream $stream -StatusCode 400 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Admin PIN cannot match Guest PIN."}')) -IsHttps $isHttpsOrigin
                } else {
                    Set-StudioPin -State $State -NewPin $newPin
                    Revoke-AdminSessions -State $State -ExceptToken $sessionToken
                    Write-AgentAuditLog -State $State -RemoteIp $rateLimitIp -Action "CHANGE_PIN" -Target "Admin PIN updated" -Ok $true
                    $okObj = @{ ok = $true }
                    if ($isLocal) { $okObj.adminPin = $newPin }
                    Send-HttpResponse -Stream $stream -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes(($okObj | ConvertTo-Json -Compress))) -IsHttps $isHttpsOrigin
                }
            }
        }
        elseif ($path -eq "/api/health") {
            $gpuSnap = Get-GpuTelemetry -State $State
            $uptimeSec = [int][Math]::Max(0, [Math]::Floor(([DateTime]::UtcNow - $State.StartedAt).TotalSeconds))
            $hj = (@{ ok = $true; ollamaOnline = [bool]$gpuSnap.ollamaOnline; uptimeSec = $uptimeSec; version = [string]$State.AppVersion } | ConvertTo-Json -Compress)
            Send-HttpResponse -Stream $stream -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes($hj)) -IsHttps $isHttpsOrigin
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
                Send-HttpResponse -Stream $stream -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes($safeSys)) -IsHttps $isHttpsOrigin
            } else {
                $avail = Get-AvailableModels -State $State -AllowUncensored $true
                $gpuNow = Get-GpuTelemetry -State $State
                # Compute live non-Ollama Windows VRAM overhead (all-uncensored-ai fit.py pattern)
                $liveUsableVramGb = $sys.usableVramGb
                if ($sys.vramMode -ne "free" -and $sys.hasDedicatedGpu -and $gpuNow -and $gpuNow.memTotal -gt 0) {
                    $ollamaMb = 0
                    foreach ($lm in @($gpuNow.loadedModels)) {
                        if ($lm.sizeGb) { $ollamaMb += [int]([double]$lm.sizeGb * 1024) }
                    }
                    $otherMb = [Math]::Max(1024, ([int]$gpuNow.memUsed - $ollamaMb))
                    $liveUsableVramGb = [Math]::Max(0.0, [Math]::Round((($gpuNow.memTotal - $otherMb) / 1024.0), 1))
                }
                $installedIds = New-Object System.Collections.Generic.HashSet[string]([StringComparer]::OrdinalIgnoreCase)
                foreach ($im in $avail.models) {
                    [void]$installedIds.Add([string]$im.id)
                    [void]$installedIds.Add(([string]$im.id -replace ':latest$', ''))
                }
                $recsOut = @()
                foreach ($rec in (Get-RecommendedModelsForTier -Tier $sys.tier)) {
                    $item = $rec.Clone()
                    $item.installed = ($installedIds.Contains([string]$rec.id) -or $installedIds.Contains(([string]$rec.id -replace ':latest$', '')))
                    $estGb = 0.0
                    if ([string]$rec.sizeLabel -match '([\d.]+)\s*GB') {
                        [void][double]::TryParse($Matches[1], [System.Globalization.NumberStyles]::Any, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$estGb)
                    }
                    $fitCeiling = if ($sys.vramMode -eq "free" -and $sys.tuningVramGb -gt 0) { [double]$sys.tuningVramGb } else { [double]$sys.vramGb }
                    $fit = if ($sys.freeDiskGb -ge 0 -and $estGb -gt 0 -and $sys.freeDiskGb -lt ($estGb + 2.0)) { "disk_low" }
                           elseif ($sys.hasDedicatedGpu -and $estGb -gt 0 -and ($estGb + 1.0) -le $liveUsableVramGb) { "fits" }
                           elseif ($sys.hasDedicatedGpu -and $estGb -gt 0 -and $estGb -le $fitCeiling) { "tight" }
                           elseif (-not $sys.hasDedicatedGpu -and $estGb -le ($sys.ramGb * 0.60)) { "fits" }
                           else { "slow" }
                    $item.fitStatus = $fit
                    $recsOut += $item
                }
                $full = $sys.Clone()
                $full.usableVramGb = $liveUsableVramGb
                $full.ok = $true
                $full.ollamaOnline = [bool]$avail.ollamaOnline
                $full.version = [string]$State.AppVersion
                $full.recommendedModels = $recsOut
                Send-HttpResponse -Stream $stream -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes(($full | ConvertTo-Json -Depth 6 -Compress))) -IsHttps $isHttpsOrigin
            }
        }
        elseif ($path -eq "/api/system/vram-mode") {
            if ($method -ne "POST") {
                Send-HttpResponse -Stream $stream -StatusCode 405 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Method not allowed."}')) -IsHttps $isHttpsOrigin
            } elseif (-not $isAdmin) {
                Send-HttpResponse -Stream $stream -StatusCode 403 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Admin access required."}')) -IsHttps $isHttpsOrigin
            } else {
                $vp = $null
                try { $vp = $bodyStr | ConvertFrom-Json } catch {}
                $reqMode = if ($vp -and $vp.mode) { ([string]$vp.mode).Trim().ToLowerInvariant() } else { "" }
                if ($reqMode -notin @("total", "free")) {
                    Send-HttpResponse -Stream $stream -StatusCode 400 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Invalid mode. Use total or free."}')) -IsHttps $isHttpsOrigin
                } else {
                    [void](Save-ServerSettings -State $State -Cfg @{ vramMode = $reqMode })
                    [System.Threading.Monitor]::Enter($State.SysLock)
                    try { $State.SystemProfileCache = $null } finally { [System.Threading.Monitor]::Exit($State.SysLock) }
                    $sysNew = Get-SystemHardwareProfile -State $State
                    Write-AgentAuditLog -State $State -RemoteIp $rateLimitIp -Action "VRAM_MODE" -Target "$reqMode -> $($sysNew.shortLabel) ($($sysNew.tier))" -Ok $true
                    $outObj = $sysNew.Clone()
                    $outObj.ok = $true
                    Send-HttpResponse -Stream $stream -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes(($outObj | ConvertTo-Json -Depth 5 -Compress))) -IsHttps $isHttpsOrigin
                }
            }
        }
        elseif ($path -eq "/api/models/context") {
            if ($method -ne "POST") {
                Send-HttpResponse -Stream $stream -StatusCode 405 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Method not allowed."}')) -IsHttps $isHttpsOrigin
            } elseif (-not $isAdmin) {
                Send-HttpResponse -Stream $stream -StatusCode 403 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Admin access required."}')) -IsHttps $isHttpsOrigin
            } else {
                $mcp = $null; try { $mcp = ConvertFrom-JsonLarge -JsonText $bodyStr } catch {}
                $mIdC = if ($mcp -and $mcp["model"]) { ([string]$mcp["model"]).Trim() } else { "" }
                $ctxIn = 0; if ($mcp -and $null -ne $mcp["ctx"]) { try { $ctxIn = [int]$mcp["ctx"] } catch {} }
                if (-not $mIdC) {
                    Send-HttpResponse -Stream $stream -StatusCode 400 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Missing model id."}')) -IsHttps $isHttpsOrigin
                } else {
                    $cleanCtx = if ($ctxIn -le 0) { 0 } else { [Math]::Max(2048, [Math]::Min(131072, $ctxIn)) }
                    [void](Save-ServerSettings -State $State -Cfg @{ modelContexts = @{ $mIdC = $cleanCtx } })
                    $sysC = Get-SystemHardwareProfile -State $State
                    $srvC = Get-ServerSettings -State $State
                    $kvC = if ($srvC.runtimeOpts -and $srvC.runtimeOpts.ollamaKvCacheType) { [string]$srvC.runtimeOpts.ollamaKvCacheType } else { "q8_0" }
                    $availC = Get-AvailableModels -State $State -AllowUncensored $true -AllowCloudModels $false
                    $mObjC = $null; foreach ($am in @($availC.models)) { if ($am.id -eq $mIdC) { $mObjC = $am; break } }
                    $fitOutC = if ($mObjC) {
                        $effC = if ($cleanCtx -gt 0) { $cleanCtx } else { [int]$mObjC.ctx }
                        $pBillC = 0.0; if ($mObjC.paramSize -match '([\d.]+)\s*B') { [void][double]::TryParse($Matches[1], [System.Globalization.NumberStyles]::Any, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$pBillC) }
                        Get-ModelFitEstimate -WeightGb ([double]$mObjC.sizeGb) -ParamBillions $pBillC -CtxTokens $effC -KvType $kvC -SysProfile $sysC -LiveUsableVramGb ([double]$sysC.usableVramGb) -BlockCount ([int]$mObjC.blockCount) -KvHeadCount ([int]$mObjC.kvHeadCount) -EmbLen ([int]$mObjC.embLen) -KvValuesPerToken ([int]$mObjC.kvValuesPerToken)
                    } else { $null }
                    Write-AgentAuditLog -State $State -RemoteIp $rateLimitIp -Action "MODEL_CTX" -Target "$mIdC -> $(if($cleanCtx -eq 0){'auto'}else{$cleanCtx})" -Ok $true
                    Send-HttpResponse -Stream $stream -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes((ConvertTo-JsonLarge -InputObject @{ ok = $true; model = $mIdC; savedCtx = $cleanCtx; fitDetail = $fitOutC }))) -IsHttps $isHttpsOrigin
                }
            }
        }
        elseif ($path -eq "/api/models/search") {
            if ($method -ne "GET") {
                Send-HttpResponse -Stream $stream -StatusCode 405 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Method not allowed."}')) -IsHttps $isHttpsOrigin
            } elseif (-not $isAdmin) {
                Send-HttpResponse -Stream $stream -StatusCode 403 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Admin access required to search models."}')) -IsHttps $isHttpsOrigin
            } else {
                try {
                    $qVal = Get-QueryParamValue -QueryString $queryStr -Key "q"
                    $catVal = Get-QueryParamValue -QueryString $queryStr -Key "category"
                    $uncVal = Get-QueryParamValue -QueryString $queryStr -Key "uncensored"
                    $srcVal = Get-QueryParamValue -QueryString $queryStr -Key "source"
                    $sortVal = Get-QueryParamValue -QueryString $queryStr -Key "sort"
                    $limRaw = Get-QueryParamValue -QueryString $queryStr -Key "limit"
                    $ctxRaw = Get-QueryParamValue -QueryString $queryStr -Key "ctx"
                    $limVal = 40; if ($limRaw) { try { $limVal = [int]$limRaw } catch {} }
                    $ctxVal = 0; if ($ctxRaw) { try { $ctxVal = [int]$ctxRaw } catch {} }
                    $srch = Search-AllModels -State $State -Query $qVal -Category $(if ($catVal) { $catVal } else { "all" }) -Uncensored $(if ($uncVal) { $uncVal } else { "all" }) -Source $(if ($srcVal) { $srcVal } else { "all" }) -Sort $(if ($sortVal) { $sortVal } else { "popular" }) -Limit $limVal -CtxTokens $ctxVal
                    Send-HttpResponse -Stream $stream -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes(($srch | ConvertTo-Json -Depth 7 -Compress))) -IsHttps $isHttpsOrigin
                } catch {
                    $ej = (@{ ok = $false; error = $_.Exception.Message; models = @() } | ConvertTo-Json -Compress)
                    Send-HttpResponse -Stream $stream -StatusCode 500 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes($ej)) -IsHttps $isHttpsOrigin
                }
            }
        }
        elseif ($path -eq "/api/models/tags") {
            if ($method -ne "GET") {
                Send-HttpResponse -Stream $stream -StatusCode 405 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Method not allowed."}')) -IsHttps $isHttpsOrigin
            } elseif (-not $isAdmin) {
                Send-HttpResponse -Stream $stream -StatusCode 403 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Admin access required."}')) -IsHttps $isHttpsOrigin
            } else {
                try {
                    $srcVal = Get-QueryParamValue -QueryString $queryStr -Key "source"
                    $idVal = Get-QueryParamValue -QueryString $queryStr -Key "id"
                    $ctxRaw = Get-QueryParamValue -QueryString $queryStr -Key "ctx"
                    $ctxVal = 0; if ($ctxRaw) { try { $ctxVal = [int]$ctxRaw } catch {} }
                    $tr = Get-RemoteModelTags -State $State -Source $srcVal -ModelId $idVal -CtxTokens $ctxVal
                    $sc = if ($tr.ok) { 200 } else { 400 }
                    Send-HttpResponse -Stream $stream -StatusCode $sc -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes(($tr | ConvertTo-Json -Depth 6 -Compress))) -IsHttps $isHttpsOrigin
                } catch {
                    $ej = (@{ ok = $false; error = $_.Exception.Message; tags = @() } | ConvertTo-Json -Compress)
                    Send-HttpResponse -Stream $stream -StatusCode 502 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes($ej)) -IsHttps $isHttpsOrigin
                }
            }
        }
        elseif ($path -eq "/api/models") {
            $info = Get-AvailableModels -State $State -AllowUncensored $effAllowUncensored -AllowCloudModels $effAllowCloud
            $mPayload = @{
                ok                  = $true
                ollamaOnline        = [bool]$info.ollamaOnline
                llamaInstalled      = [bool]$info.llamaInstalled
                llamaRunning        = [bool]$info.llamaRunning
                llamaActiveModel    = [string]$info.llamaActiveModel
                externalLlamaOnline = [bool]$info.externalLlamaOnline
                primaryBackend      = [string]$info.primaryBackend
                backendOnline       = [bool]$info.backendOnline
                activeBackendLabel  = [string]$info.activeBackendLabel
                localGgufModels     = if ($isAdmin -and $info.localGgufModels) { @($info.localGgufModels) } else { @() }
                models              = @($info.models)
            }
            $mj = ($mPayload | ConvertTo-Json -Depth 6 -Compress)
            Send-HttpResponse -Stream $stream -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes($mj)) -IsHttps $isHttpsOrigin
        }
        elseif ($path -eq "/api/models/pull") {
            if ($method -ne "POST") {
                Send-HttpResponse -Stream $stream -StatusCode 405 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Method not allowed."}')) -IsHttps $isHttpsOrigin
            } elseif (-not $isAdmin) {
                Send-HttpResponse -Stream $stream -StatusCode 403 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Admin access required to install models."}')) -IsHttps $isHttpsOrigin
            } else {
                $mp = $null
                try { $mp = $bodyStr | ConvertFrom-Json } catch {}
                $mTag = if ($mp -and $mp.name) { ([string]$mp.name).Trim() } else { "" }
                if (-not $mTag -or $mTag -notmatch '^[a-zA-Z0-9._:/-]{2,200}$') {
                    Send-HttpResponse -Stream $stream -StatusCode 400 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Invalid model tag."}')) -IsHttps $isHttpsOrigin
                } else {
                    $freeGb = Get-FreeDiskGbForPath -TargetPath (Get-OllamaModelsDir)
                    if ($freeGb -ge 0 -and $freeGb -lt 2.0) {
                        Send-HttpResponse -Stream $stream -StatusCode 400 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes((@{ ok = $false; error = "Not enough free disk space (${freeGb} GB available; at least 2 GB required)." } | ConvertTo-Json -Compress))) -IsHttps $isHttpsOrigin
                    } else {
                        Write-AgentAuditLog -State $State -RemoteIp $rateLimitIp -Action "MODEL_PULL" -Target $mTag -Ok $true
                        Invoke-PullOllamaModelStream -State $State -ClientStream $stream -ModelName $mTag
                    }
                }
            }
        }
        elseif ($path -eq "/api/models/delete") {
            if ($method -ne "POST") {
                Send-HttpResponse -Stream $stream -StatusCode 405 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Method not allowed."}')) -IsHttps $isHttpsOrigin
            } elseif (-not $isAdmin) {
                Send-HttpResponse -Stream $stream -StatusCode 403 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Admin access required to delete models."}')) -IsHttps $isHttpsOrigin
            } else {
                $md = $null
                try { $md = $bodyStr | ConvertFrom-Json } catch {}
                $mTag = if ($md -and $md.name) { ([string]$md.name).Trim() } else { "" }
                if (-not $mTag -or $mTag -notmatch '^[a-zA-Z0-9._:/-]{2,200}$') {
                    Send-HttpResponse -Stream $stream -StatusCode 400 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Invalid model tag."}')) -IsHttps $isHttpsOrigin
                } else {
                    try {
                        $olBaseDel = Get-OllamaBaseUrl -State $State
                        $delBody = (@{ name = $mTag } | ConvertTo-Json -Compress)
                        Invoke-RestMethod -Uri "$olBaseDel/api/delete" -Method DELETE -Body ([System.Text.Encoding]::UTF8.GetBytes($delBody)) -ContentType "application/json; charset=utf-8" -TimeoutSec 10 | Out-Null
                        if ($State.ShowCacheLock) {
                            [System.Threading.Monitor]::Enter($State.ShowCacheLock)
                            try {
                                $delKeys = @($State.ModelShowCache.Keys | Where-Object { $_ -like "*|$mTag|*" })
                                foreach ($dk in $delKeys) { $State.ModelShowCache.Remove($dk) | Out-Null }
                            } finally { [System.Threading.Monitor]::Exit($State.ShowCacheLock) }
                        }
                        Write-AgentAuditLog -State $State -RemoteIp $rateLimitIp -Action "MODEL_DELETE" -Target $mTag -Ok $true
                        Send-HttpResponse -Stream $stream -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":true}')) -IsHttps $isHttpsOrigin
                    } catch {
                        $ei = Get-WebExceptionDetails -Exception $_.Exception
                        $ej = (@{ ok = $false; error = $ei.Message } | ConvertTo-Json -Compress)
                        Send-HttpResponse -Stream $stream -StatusCode 500 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes($ej)) -IsHttps $isHttpsOrigin
                    }
                }
            }
        }
        elseif ($path -eq "/api/update/status") {
            if ($method -ne "GET") {
                Send-HttpResponse -Stream $stream -StatusCode 405 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Method not allowed."}')) -IsHttps $isHttpsOrigin
            } elseif (-not $isAdmin) {
                Send-HttpResponse -Stream $stream -StatusCode 403 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Admin access required."}')) -IsHttps $isHttpsOrigin
            } else {
                $forceUpd = ($queryStr -match '(?:^|&)force=1(?:&|$)')
                $cachedOnly = ($queryStr -match '(?:^|&)cached=1(?:&|$)')
                $stUpd = Get-OnyxUpdateStatus -State $State -ForceCheck $forceUpd -AllowNetwork (-not $cachedOnly)
                Send-HttpResponse -Stream $stream -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes(($stUpd | ConvertTo-Json -Depth 4 -Compress))) -IsHttps $isHttpsOrigin
            }
        }
        elseif ($path -eq "/api/update/check") {
            if ($method -ne "POST") {
                Send-HttpResponse -Stream $stream -StatusCode 405 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Method not allowed."}')) -IsHttps $isHttpsOrigin
            } elseif (-not $isAdmin) {
                Send-HttpResponse -Stream $stream -StatusCode 403 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Admin access required."}')) -IsHttps $isHttpsOrigin
            } else {
                $stUpd = Get-OnyxUpdateStatus -State $State -ForceCheck $true -AllowNetwork $true
                Send-HttpResponse -Stream $stream -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes(($stUpd | ConvertTo-Json -Depth 4 -Compress))) -IsHttps $isHttpsOrigin
            }
        }
        elseif ($path -eq "/api/update/config") {
            if ($method -ne "POST") {
                Send-HttpResponse -Stream $stream -StatusCode 405 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Method not allowed."}')) -IsHttps $isHttpsOrigin
            } elseif (-not $isAdmin) {
                Send-HttpResponse -Stream $stream -StatusCode 403 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Admin access required."}')) -IsHttps $isHttpsOrigin
            } else {
                $up = $null
                try { $up = $bodyStr | ConvertFrom-Json } catch {}
                $cfg = Get-UpdateConfig -State $State
                if ($up) {
                    if ($null -ne $up.autoUpdate) { $cfg.autoUpdate = [bool]$up.autoUpdate }
                    if ($null -ne $up.checkOnStartup) { $cfg.checkOnStartup = [bool]$up.checkOnStartup }
                    if ($null -ne $up.skippedVersion) { $cfg.skippedVersion = ([string]$up.skippedVersion).Trim() }
                }
                [void](Save-UpdateConfig -State $State -Cfg $cfg)
                Write-AgentAuditLog -State $State -RemoteIp $rateLimitIp -Action "UPDATE_CONFIG" -Target "autoUpdate=$($cfg.autoUpdate) checkOnStartup=$($cfg.checkOnStartup) skipped=$($cfg.skippedVersion)" -Ok $true
                $outCfg = Get-OnyxUpdateStatus -State $State -ForceCheck $false -AllowNetwork $false
                Send-HttpResponse -Stream $stream -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes(($outCfg | ConvertTo-Json -Depth 4 -Compress))) -IsHttps $isHttpsOrigin
            }
        }
        elseif ($path -eq "/api/update/apply") {
            if ($method -ne "POST") {
                Send-HttpResponse -Stream $stream -StatusCode 405 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Method not allowed."}')) -IsHttps $isHttpsOrigin
            } elseif (-not $isAdmin) {
                Write-AgentAuditLog -State $State -RemoteIp $rateLimitIp -Action "GUEST_BLOCKED_UPDATE" -Target "403 Forbidden" -Ok $false
                Send-HttpResponse -Stream $stream -StatusCode 403 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Admin access required to update Onyx."}')) -IsHttps $isHttpsOrigin
            } else {
                $uRes = Invoke-StartOnyxUpdate -State $State -RemoteIp $rateLimitIp
                $uCode = if ($uRes.statusCode) { [int]$uRes.statusCode } else { 200 }
                $uJson = (@{ ok = [bool]$uRes.ok; state = [string]$uRes.state; targetVersion = [string]$uRes.targetVersion; currentVersion = [string]$uRes.currentVersion; error = [string]$uRes.error } | ConvertTo-Json -Compress)
                Send-HttpResponse -Stream $stream -StatusCode $uCode -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes($uJson)) -IsHttps $isHttpsOrigin
                if ($uRes.ok) {
                    try { $Client.Close() } catch {}
                    $State.RestartForUpdate = $true
                    $State.ShutdownRequestedAt = [DateTime]::UtcNow
                    $State.ShutdownRequested = $true
                    return
                }
            }
        }
        elseif ($path -eq "/api/audit-log") {
            if (-not $isAdmin) {
                Send-HttpResponse -Stream $stream -StatusCode 403 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Admin access required."}')) -IsHttps $isHttpsOrigin
            } else {
                $auditEntries = @(Get-RecentAuditLog -State $State -Limit 80)
                $aj = (@{ ok = $true; entries = $auditEntries } | ConvertTo-Json -Depth 5 -Compress)
                Send-HttpResponse -Stream $stream -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes($aj)) -IsHttps $isHttpsOrigin
            }
        }
        elseif ($path -eq "/api/search") {
            if (-not $effAllowWebSearch) {
                Send-HttpResponse -Stream $stream -StatusCode 403 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Web search is disabled for this account."}')) -IsHttps $isHttpsOrigin
            } else {
                $rl = Test-RateLimit -State $State -BucketName "search" -Key $rateLimitIp -Limit 20 -WindowSec 60
                if ($rl -gt 0) {
                    Send-HttpResponse -Stream $stream -StatusCode 429 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes((@{ ok = $false; error = "Too many search requests. Retry in ${rl}s." } | ConvertTo-Json -Compress))) -IsHttps $isHttpsOrigin
                } else {
                    $q = ""
                    if ($queryStr -match "q=([^&]+)") { $q = [uri]::UnescapeDataString(($Matches[1] -replace '\+', ' ')) }
                    $sd = Invoke-LiveWebSearch -Query $q
                    $sj = (@{ query = $q; timestamp = (Get-Date).ToString("yyyy-MM-dd HH:mm:ss"); results = @($sd.results); contextText = $sd.contextText; totalChars = $sd.totalChars } | ConvertTo-Json -Depth 6 -Compress)
                    Send-HttpResponse -Stream $stream -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes($sj)) -IsHttps $isHttpsOrigin
                }
            }
        }
        elseif ($path -eq "/api/gpu" -or $path -eq "/api/telemetry") {
            $gpu = (Get-GpuTelemetry -State $State).Clone()
            $outcomes = Get-ModelLoadOutcomeMap -State $State
            if ((-not $isAdmin) -and (-not $guestCfg.allowUncensored)) {
                if ($gpu.loadedModels) {
                    $gpu.loadedModels = @($gpu.loadedModels | Where-Object { [string]$_.name -notmatch 'uncensored|abliterated' })
                }
                $filtOut = @{}
                foreach ($okKey in $outcomes.Keys) {
                    if ([string]$okKey -notmatch 'uncensored|abliterated') { $filtOut[$okKey] = $outcomes[$okKey] }
                }
                $outcomes = $filtOut
            }
            $gpu.loadOutcomes = $outcomes
            Send-HttpResponse -Stream $stream -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes(($gpu | ConvertTo-Json -Depth 5 -Compress))) -IsHttps $isHttpsOrigin
        }
        elseif ($path -eq "/api/unload") {
            if ($method -ne "POST") {
                Send-HttpResponse -Stream $stream -StatusCode 405 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Method not allowed."}')) -IsHttps $isHttpsOrigin
            } elseif (-not $isAdmin) {
                Send-HttpResponse -Stream $stream -StatusCode 403 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Admin access required."}')) -IsHttps $isHttpsOrigin
            } else {
                $resUnload = Invoke-UnloadAllOllamaModels -State $State
                Send-HttpResponse -Stream $stream -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes(($resUnload | ConvertTo-Json -Depth 4 -Compress))) -IsHttps $isHttpsOrigin
            }
        }
        elseif ($path -eq "/api/shutdown") {
            if ($method -ne "POST") {
                Send-HttpResponse -Stream $stream -StatusCode 405 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Method not allowed."}')) -IsHttps $isHttpsOrigin
            } elseif (-not $isAdmin) {
                Write-AgentAuditLog -State $State -RemoteIp $rateLimitIp -Action "GUEST_BLOCKED_SHUTDOWN" -Target "403 Forbidden" -Ok $false
                Send-HttpResponse -Stream $stream -StatusCode 403 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Only Admin or local session can shut down Onyx."}')) -IsHttps $isHttpsOrigin
            } else {
                Write-AgentAuditLog -State $State -RemoteIp $rateLimitIp -Action "SYSTEM_SHUTDOWN" -Target "Ollama + WebUI" -Ok $true
                $resUnload = Invoke-UnloadAllOllamaModels -State $State
                $sdJson = (@{ ok = $true; unloaded = @($resUnload.unloaded); message = "Shutting down Ollama and Onyx." } | ConvertTo-Json -Depth 4 -Compress)
                Send-HttpResponse -Stream $stream -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes($sdJson)) -IsHttps $isHttpsOrigin
                try { $Client.Close() } catch {}
                $State.ShutdownRequestedAt = [DateTime]::UtcNow
                $State.ShutdownRequested = $true
                return
            }
        }
        elseif ($path -eq "/api/network") {
            if (-not $isAdmin) {
                Send-HttpResponse -Stream $stream -StatusCode 403 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Admin access required."}')) -IsHttps $isHttpsOrigin
            } else {
                $net = Get-NetworkInfo -State $State
                $net.isLocalClient = $isLocal
                Send-HttpResponse -Stream $stream -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes(($net | ConvertTo-Json -Compress))) -IsHttps $isHttpsOrigin
            }
        }
        elseif ($path -eq "/api/repair-json") {
            if ($method -ne "POST") {
                Send-HttpResponse -Stream $stream -StatusCode 405 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Method not allowed."}')) -IsHttps $isHttpsOrigin
            } elseif (-not $isAdmin) {
                Send-HttpResponse -Stream $stream -StatusCode 403 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Admin access required."}')) -IsHttps $isHttpsOrigin
            } else {
                $repaired = Repair-AgentJsonString -RawText $bodyStr
                Send-HttpResponse -Stream $stream -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes($repaired)) -IsHttps $isHttpsOrigin
            }
        }
        elseif ($path -eq "/api/skills") {
            if (-not $isAdmin) {
                Send-HttpResponse -Stream $stream -StatusCode 403 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Admin access required."}')) -IsHttps $isHttpsOrigin
            } else {
                $skills = @(Get-AvailableSkillsList -State $State | ForEach-Object { @{ name = $_.name; title = $_.title } })
                Send-HttpResponse -Stream $stream -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes((@{ ok = $true; skills = $skills } | ConvertTo-Json -Depth 4 -Compress))) -IsHttps $isHttpsOrigin
            }
        }
        elseif ($path -eq "/api/blobs/upload") {
            if ($method -ne "POST") {
                Send-HttpResponse -Stream $stream -StatusCode 405 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Method not allowed."}')) -IsHttps $isHttpsOrigin
            } elseif (-not $isAdmin) {
                Send-HttpResponse -Stream $stream -StatusCode 403 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Admin access required."}')) -IsHttps $isHttpsOrigin
            } else {
                $bp = $null; try { $bp = ConvertFrom-JsonLarge -JsonText $bodyStr } catch {}
                $b64 = if ($bp -and $bp.base64) { ([string]$bp.base64).Trim() } else { "" }
                $ext = if ($bp -and $bp.ext -in @("jpg","jpeg","png","webp")) { [string]$bp.ext } else { "jpg" }
                if (-not $b64 -or $b64.Length -gt 11500000) {
                    Send-HttpResponse -Stream $stream -StatusCode 400 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Invalid or oversized image payload."}')) -IsHttps $isHttpsOrigin
                } else {
                    try {
                        $rawBytes = [Convert]::FromBase64String($b64)
                        if ($rawBytes.Length -gt 8388608) { throw "Image exceeds 8 MB limit." }
                        $blob = Save-BlobImage -State $State -Bytes $rawBytes -Ext $ext
                        Send-HttpResponse -Stream $stream -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes((@{ ok = $true; url = $blob.url; hash = $blob.hash } | ConvertTo-Json -Compress))) -IsHttps $isHttpsOrigin
                    } catch {
                        Send-HttpResponse -Stream $stream -StatusCode 400 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Invalid base64 image."}')) -IsHttps $isHttpsOrigin
                    }
                }
            }
        }
        elseif ($path -match '^/api/blobs/([a-f0-9]{64}\.(?:jpg|jpeg|png|webp))$') {
            if (-not $isAdmin) {
                Send-HttpResponse -Stream $stream -StatusCode 403 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Admin access required."}')) -IsHttps $isHttpsOrigin
            } else {
                $blobFile = Join-Path $State.BlobsDir $Matches[1]
                if (Test-Path -LiteralPath $blobFile -PathType Leaf) {
                    $mime = if ($Matches[1].EndsWith(".png")) { "image/png" } elseif ($Matches[1].EndsWith(".webp")) { "image/webp" } else { "image/jpeg" }
                    Send-HttpResponse -Stream $stream -ContentType $mime -BodyBytes ([System.IO.File]::ReadAllBytes($blobFile)) -CacheControl "private, max-age=86400" -IsHttps $isHttpsOrigin
                } else {
                    Send-HttpResponse -Stream $stream -StatusCode 404 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Blob not found."}')) -IsHttps $isHttpsOrigin
                }
            }
        }
        elseif ($path -eq "/api/agent/validate-dir") {
            if (-not $isAdmin) {
                Send-HttpResponse -Stream $stream -StatusCode 403 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Admin access required."}')) -IsHttps $isHttpsOrigin
            } else {
                $desktopDir = [Environment]::GetFolderPath("Desktop")
                $docsDir = [Environment]::GetFolderPath("MyDocuments")
                $presets = @()
                foreach ($cand in @(
                    @{ label = "Desktop"; path = $desktopDir },
                    @{ label = "Apps"; path = $(if ($desktopDir) { Join-Path $desktopDir "Apps" } else { "" }) },
                    @{ label = "Documents"; path = $docsDir },
                    @{ label = "Onyx"; path = [string]$State.RootDir }
                )) {
                    if ($cand.path -and (Test-Path -LiteralPath $cand.path -PathType Container)) {
                        $normP = [System.IO.Path]::GetFullPath($cand.path)
                        if (-not ($presets | Where-Object { $_.path -ieq $normP })) { $presets += @{ label = $cand.label; path = $normP } }
                    }
                }
                if ($method -eq "GET") {
                    Send-HttpResponse -Stream $stream -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes((@{ ok = $true; presets = $presets } | ConvertTo-Json -Depth 4 -Compress))) -IsHttps $isHttpsOrigin
                } elseif ($method -eq "POST") {
                    $dp = $null; try { $dp = $bodyStr | ConvertFrom-Json } catch {}
                    $rawP = if ($dp -and $dp.path) { ([string]$dp.path).Trim() } else { "" }
                    if (-not $rawP) {
                        Send-HttpResponse -Stream $stream -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes((@{ ok = $true; exists = $false; path = ""; hasGit = $false; hasInstructions = $false; instructionFile = ""; presets = $presets } | ConvertTo-Json -Depth 4 -Compress))) -IsHttps $isHttpsOrigin
                    } else {
                        $fullP = $rawP
                        if ($fullP -eq "~" -or $fullP.StartsWith("~\") -or $fullP.StartsWith("~/")) {
                            $hp = [Environment]::GetFolderPath("UserProfile")
                            $fullP = if ($fullP.Length -le 2) { $hp } else { Join-Path $hp $fullP.Substring(2) }
                        }
                        try { $fullP = [System.IO.Path]::GetFullPath($fullP) } catch {}
                        $exists = (Test-Path -LiteralPath $fullP -PathType Container)
                        $hasGit = $false; $instFile = ""
                        if ($exists) {
                            $hasGit = (Test-Path -LiteralPath (Join-Path $fullP ".git"))
                            foreach ($ic in @("ONYX.md", "AGENTS.md", ".onyx\rules.md")) {
                                if (Test-Path -LiteralPath (Join-Path $fullP $ic) -PathType Leaf) { $instFile = $ic; break }
                            }
                        }
                        Send-HttpResponse -Stream $stream -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes((@{ ok = $true; exists = $exists; path = $fullP; hasGit = $hasGit; hasInstructions = ($instFile -ne ""); instructionFile = $instFile; presets = $presets } | ConvertTo-Json -Depth 4 -Compress))) -IsHttps $isHttpsOrigin
                    }
                } else {
                    Send-HttpResponse -Stream $stream -StatusCode 405 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Method not allowed."}')) -IsHttps $isHttpsOrigin
                }
            }
        }
        elseif ($path -eq "/api/agent/notes") {
            if (-not $isAdmin) {
                Send-HttpResponse -Stream $stream -StatusCode 403 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Admin access required."}')) -IsHttps $isHttpsOrigin
            } else {
                $cid = Get-QueryParamValue -QueryString $queryStr -Key "chatId"
                if (-not $cid) { $cid = "default" }
                if ($method -eq "GET") {
                    $nt = if (Get-Command Get-AgentNotesText -ErrorAction SilentlyContinue) { Get-AgentNotesText -State $State -ChatId $cid } else { "" }
                    Send-HttpResponse -Stream $stream -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes((@{ ok = $true; chatId = $cid; content = $nt } | ConvertTo-Json -Compress))) -IsHttps $isHttpsOrigin
                } elseif ($method -eq "DELETE") {
                    if (Get-Command Remove-AgentNotesFile -ErrorAction SilentlyContinue) { Remove-AgentNotesFile -State $State -ChatId $cid }
                    Send-HttpResponse -Stream $stream -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":true}')) -IsHttps $isHttpsOrigin
                } else {
                    Send-HttpResponse -Stream $stream -StatusCode 405 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Method not allowed."}')) -IsHttps $isHttpsOrigin
                }
            }
        }
        elseif ($path -eq "/api/agent/jobs") {
            if (-not $isAdmin) {
                Send-HttpResponse -Stream $stream -StatusCode 403 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Admin access required."}')) -IsHttps $isHttpsOrigin
            } elseif ($method -eq "GET") {
                $jobs = [object[]]@()
                if (Get-Command Get-BackgroundAgentJobsList -ErrorAction SilentlyContinue) { $jobs = [object[]]@(Get-BackgroundAgentJobsList -State $State) }
                Send-HttpResponse -Stream $stream -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes((@{ ok = $true; jobs = $jobs } | ConvertTo-Json -Depth 4 -Compress))) -IsHttps $isHttpsOrigin
            } else {
                Send-HttpResponse -Stream $stream -StatusCode 405 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Method not allowed."}')) -IsHttps $isHttpsOrigin
            }
        }
        elseif ($path -eq "/api/agent/jobs/log") {
            if (-not $isAdmin) {
                Send-HttpResponse -Stream $stream -StatusCode 403 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Admin access required."}')) -IsHttps $isHttpsOrigin
            } elseif ($method -eq "GET") {
                $jid = Get-QueryParamValue -QueryString $queryStr -Key "id"
                $tailRaw = Get-QueryParamValue -QueryString $queryStr -Key "tail"
                $tailN = 80; if ($tailRaw) { try { $tailN = [int]$tailRaw } catch {} }
                $lr = Read-BackgroundAgentJobLog -State $State -JobId $jid -TailLines $tailN
                Send-HttpResponse -Stream $stream -StatusCode $(if ($lr.ok) { 200 } else { 404 }) -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes(($lr | ConvertTo-Json -Depth 4 -Compress))) -IsHttps $isHttpsOrigin
            } else {
                Send-HttpResponse -Stream $stream -StatusCode 405 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Method not allowed."}')) -IsHttps $isHttpsOrigin
            }
        }
        elseif ($path -eq "/api/agent/jobs/stop") {
            if ($method -ne "POST") {
                Send-HttpResponse -Stream $stream -StatusCode 405 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Method not allowed."}')) -IsHttps $isHttpsOrigin
            } elseif (-not $isAdmin) {
                Send-HttpResponse -Stream $stream -StatusCode 403 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Admin access required."}')) -IsHttps $isHttpsOrigin
            } else {
                $jp = $null; try { $jp = $bodyStr | ConvertFrom-Json } catch {}
                $jid = if ($jp -and $jp.jobId) { ([string]$jp.jobId).Trim() } else { "" }
                $sr = Stop-BackgroundAgentJob -State $State -JobId $jid
                Write-AgentAuditLog -State $State -RemoteIp $rateLimitIp -Action "STOP_BG_JOB" -Target $jid -Ok ([bool]$sr.ok)
                Send-HttpResponse -Stream $stream -StatusCode $(if ($sr.ok) { 200 } else { 404 }) -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes(($sr | ConvertTo-Json -Depth 4 -Compress))) -IsHttps $isHttpsOrigin
            }
        }
        elseif ($path -eq "/api/settings/tools") {
            if (-not $isAdmin) {
                Send-HttpResponse -Stream $stream -StatusCode 403 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Admin access required."}')) -IsHttps $isHttpsOrigin
            } elseif ($method -eq "GET") {
                $sc = Get-ServerSettings -State $State
                $groupsMeta = @(
                    foreach ($gk in @("files", "shell", "planning", "memory", "web", "desktop", "background", "git", "rag")) {
                        $tList = if ($global:AgentToolGroups -and $global:AgentToolGroups.Contains($gk)) { @($global:AgentToolGroups[$gk]) } else { @() }
                        @{ id = $gk; count = $tList.Count; tools = $tList; enabled = [bool]$sc.enabledToolGroups[$gk] }
                    }
                )
                $outG = @{ ok = $true; toolProfile = [string]$sc.toolProfile; enabledToolGroups = $sc.enabledToolGroups; groups = $groupsMeta; totalBuiltIn = $global:AgentToolsSchemaV2.Count }
                Send-HttpResponse -Stream $stream -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes(($outG | ConvertTo-Json -Depth 5 -Compress))) -IsHttps $isHttpsOrigin
            } elseif ($method -eq "POST") {
                $tp = $null; try { $tp = ConvertFrom-JsonLarge -JsonText $bodyStr } catch {}
                if (-not $tp) {
                    Send-HttpResponse -Stream $stream -StatusCode 400 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Invalid JSON."}')) -IsHttps $isHttpsOrigin
                } else {
                    $patch = @{}
                    if ($tp.ContainsKey("toolProfile") -and $tp["toolProfile"] -in @("auto", "all", "custom")) { $patch["toolProfile"] = [string]$tp["toolProfile"] }
                    if ($tp.ContainsKey("enabledToolGroups") -and $tp["enabledToolGroups"] -is [System.Collections.IDictionary]) { $patch["enabledToolGroups"] = $tp["enabledToolGroups"] }
                    $saved = Save-ServerSettings -State $State -Cfg $patch
                    Write-AgentAuditLog -State $State -RemoteIp $rateLimitIp -Action "TOOL_SETTINGS" -Target "profile=$($saved.toolProfile)" -Ok $true
                    Send-HttpResponse -Stream $stream -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes((@{ ok = $true; toolProfile = [string]$saved.toolProfile; enabledToolGroups = $saved.enabledToolGroups } | ConvertTo-Json -Depth 4 -Compress))) -IsHttps $isHttpsOrigin
                }
            } else {
                Send-HttpResponse -Stream $stream -StatusCode 405 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Method not allowed."}')) -IsHttps $isHttpsOrigin
            }
        }
        elseif ($path -eq "/api/system/tools") {
            if (-not $isAdmin) {
                Send-HttpResponse -Stream $stream -StatusCode 403 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Admin access required."}')) -IsHttps $isHttpsOrigin
            } else {
                $rgExeNow = if (Get-Command Find-RipgrepExe -ErrorAction SilentlyContinue) { Find-RipgrepExe -State $State } else { "" }
                $gitCmd = Get-Command git -ErrorAction SilentlyContinue
                $wgCmd = Get-Command winget -ErrorAction SilentlyContinue
                $embModel = if (Get-Command Get-OllamaEmbeddingModel -ErrorAction SilentlyContinue) { Get-OllamaEmbeddingModel -State $State } else { "" }
                $outT = @{
                    ok = $true
                    rg = @{ installed = ($rgExeNow -ne ""); path = $rgExeNow }
                    git = @{ installed = ($null -ne $gitCmd); path = $(if ($gitCmd) { [string]$gitCmd.Source } else { "" }) }
                    winget = @{ installed = ($null -ne $wgCmd); path = $(if ($wgCmd) { [string]$wgCmd.Source } else { "" }) }
                    embedModel = $embModel
                    jobObjects = (('OnyxWinJobObject' -as [type]) -ne $null)
                }
                Send-HttpResponse -Stream $stream -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes(($outT | ConvertTo-Json -Depth 4 -Compress))) -IsHttps $isHttpsOrigin
            }
        }
        elseif ($path -eq "/api/system/install-rg") {
            if ($method -ne "POST") {
                Send-HttpResponse -Stream $stream -StatusCode 405 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Method not allowed."}')) -IsHttps $isHttpsOrigin
            } elseif (-not $isAdmin) {
                Send-HttpResponse -Stream $stream -StatusCode 403 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Admin access required."}')) -IsHttps $isHttpsOrigin
            } else {
                $rgNow = if (Get-Command Find-RipgrepExe -ErrorAction SilentlyContinue) { Find-RipgrepExe -State $State } else { "" }
                if ($rgNow) {
                    Send-HttpResponse -Stream $stream -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes((@{ ok = $true; installed = $true; path = $rgNow; output = "ripgrep is already installed." } | ConvertTo-Json -Compress))) -IsHttps $isHttpsOrigin
                } else {
                    $outTxt = ""; $ec = -1; $usedMethod = ""
                    $wgCmd = Get-Command winget -ErrorAction SilentlyContinue
                    if ($wgCmd) {
                        $usedMethod = "winget"
                        $psi = New-Object System.Diagnostics.ProcessStartInfo
                        $psi.FileName = $wgCmd.Source
                        $psi.Arguments = "install --id BurntSushi.ripgrep.MSVC --exact --silent --accept-package-agreements --accept-source-agreements"
                        $psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true
                        $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true
                        $p = $null
                        try {
                            $p = [System.Diagnostics.Process]::Start($psi)
                            $oT = $p.StandardOutput.ReadToEndAsync()
                            $eT = $p.StandardError.ReadToEndAsync()
                            if ($p.WaitForExit(90000)) {
                                [void]$oT.Wait(1000); [void]$eT.Wait(1000)
                                $ec = $p.ExitCode
                                $outTxt = ($oT.Result + "`n" + $eT.Result).Trim()
                            } else {
                                Stop-ProcessTree -Process $p
                                $outTxt = "winget timed out after 90s."
                            }
                        } finally { if ($p) { try { $p.Dispose() } catch {} } }
                    }
                    $State.RgPathCache = $null
                    $rgAfterPath = if (Get-Command Find-RipgrepExe -ErrorAction SilentlyContinue) { Find-RipgrepExe -State $State } else { "" }
                    # Fallback (e.g. winget blocked from elevated shell with 0x8A15007D, or winget missing): fetch portable rg.exe into webui\data\bin\
                    if (-not $rgAfterPath -and $State.DataDir) {
                        $tmpRgZip = Join-Path $env:TEMP ("onyx_rg_" + [guid]::NewGuid().ToString("N").Substring(0, 8) + ".zip")
                        try {
                            $usedMethod = "github-portable"
                            $wc = New-Object System.Net.WebClient
                            $wc.Headers.Add("User-Agent", "Onyx-Windows")
                            $relJson = $wc.DownloadString("https://api.github.com/repos/BurntSushi/ripgrep/releases/latest")
                            $relObj = $relJson | ConvertFrom-Json
                            $asset = $relObj.assets | Where-Object { $_.name -match 'x86_64-pc-windows-msvc\.zip$' } | Select-Object -First 1
                            if ($asset -and $asset.browser_download_url -and ([string]$asset.browser_download_url -match '^https://github\.com/')) {
                                $wc.DownloadFile([string]$asset.browser_download_url, $tmpRgZip)
                                Add-Type -AssemblyName System.IO.Compression.FileSystem -ErrorAction SilentlyContinue
                                $zipArc = [System.IO.Compression.ZipFile]::OpenRead($tmpRgZip)
                                try {
                                    $rgEntry = $zipArc.Entries | Where-Object { $_.Name -ieq "rg.exe" } | Select-Object -First 1
                                    if ($rgEntry) {
                                        $binDir = Join-Path $State.DataDir "bin"
                                        if (-not (Test-Path -LiteralPath $binDir)) { New-Item -ItemType Directory -Path $binDir -Force | Out-Null }
                                        $destRg = Join-Path $binDir "rg.exe"
                                        $inS = $rgEntry.Open()
                                        $outS = [System.IO.File]::Create($destRg)
                                        try { $inS.CopyTo($outS) } finally { $outS.Dispose(); $inS.Dispose() }
                                        $ec = 0
                                        $outTxt = "Installed portable ripgrep ($($relObj.tag_name)) to webui\data\bin\rg.exe."
                                    } else {
                                        $outTxt = "rg.exe not found inside release archive."
                                    }
                                } finally { $zipArc.Dispose() }
                            } else {
                                $outTxt = "Could not find Windows ripgrep release asset."
                            }
                            $wc.Dispose()
                        } catch {
                            $outTxt = "Portable ripgrep install failed: $($_.Exception.Message)"
                        } finally {
                            if (Test-Path -LiteralPath $tmpRgZip) { Remove-Item -LiteralPath $tmpRgZip -Force -ErrorAction SilentlyContinue }
                        }
                        $State.RgPathCache = $null
                        $rgAfterPath = if (Get-Command Find-RipgrepExe -ErrorAction SilentlyContinue) { Find-RipgrepExe -State $State } else { "" }
                    }
                    $okInst = ($rgAfterPath -ne "")
                    Write-AgentAuditLog -State $State -RemoteIp $rateLimitIp -Action "INSTALL_RG" -Target "$usedMethod exit=$ec" -Ok $okInst
                    if ($outTxt.Length -gt 600) { $outTxt = $outTxt.Substring(0, 600) }
                    Send-HttpResponse -Stream $stream -StatusCode $(if ($okInst) { 200 } else { 500 }) -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes((@{ ok = $okInst; installed = $okInst; path = $rgAfterPath; method = $usedMethod; exitCode = $ec; output = $outTxt } | ConvertTo-Json -Compress))) -IsHttps $isHttpsOrigin
                }
            }
        }
        elseif ($path -eq "/api/rag/status") {
            if (-not $isAdmin) {
                Send-HttpResponse -Stream $stream -StatusCode 403 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Admin access required."}')) -IsHttps $isHttpsOrigin
            } else {
                $rp = Get-QueryParamValue -QueryString $queryStr -Key "path"
                if (-not $rp) { $rp = [string]$State.RootDir }
                $rs = Get-RagIndexStatus -State $State -FolderPath $rp
                Send-HttpResponse -Stream $stream -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes(($rs | ConvertTo-Json -Depth 4 -Compress))) -IsHttps $isHttpsOrigin
            }
        }
        elseif ($path -eq "/api/rag/index") {
            if (-not $isAdmin) {
                Send-HttpResponse -Stream $stream -StatusCode 403 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Admin access required."}')) -IsHttps $isHttpsOrigin
            } elseif ($method -eq "POST") {
                $rpObj = $null; try { $rpObj = $bodyStr | ConvertFrom-Json } catch {}
                $fp = if ($rpObj -and $rpObj.path) { ([string]$rpObj.path).Trim() } else { [string]$State.RootDir }
                $fm = if ($rpObj -and $rpObj.model) { ([string]$rpObj.model).Trim() } else { "" }
                $frc = [bool]($rpObj -and $rpObj.force)
                $ir = Invoke-RagIndexDocs -State $State -FolderPath $fp -PreferredModel $fm -Force $frc
                Write-AgentAuditLog -State $State -RemoteIp $rateLimitIp -Action "RAG_INDEX" -Target "$fp ($($ir.mode))" -Ok ([bool]$ir.ok)
                Send-HttpResponse -Stream $stream -StatusCode $(if ($ir.ok) { 200 } else { 400 }) -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes(($ir | ConvertTo-Json -Depth 4 -Compress))) -IsHttps $isHttpsOrigin
            } elseif ($method -eq "DELETE") {
                $rp = Get-QueryParamValue -QueryString $queryStr -Key "path"
                if (-not $rp) { $rp = [string]$State.RootDir }
                $dr = Remove-RagIndexForPath -State $State -FolderPath $rp
                Send-HttpResponse -Stream $stream -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes(($dr | ConvertTo-Json -Compress))) -IsHttps $isHttpsOrigin
            } else {
                Send-HttpResponse -Stream $stream -StatusCode 405 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Method not allowed."}')) -IsHttps $isHttpsOrigin
            }
        }
        elseif ($path -eq "/api/mcp/servers") {
            if (-not $isAdmin) {
                Send-HttpResponse -Stream $stream -StatusCode 403 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Admin access required."}')) -IsHttps $isHttpsOrigin
            } elseif ($method -eq "GET") {
                $srvs = @(Get-McpServersConfig -State $State -MaskSecrets $true)
                $enriched = @($srvs | ForEach-Object {
                    $ce = if ($State.McpToolsCache -and $State.McpToolsCache.ContainsKey($_.id)) { $State.McpToolsCache[$_.id] } else { $null }
                    @{
                        id = $_.id; name = $_.name; transport = $_.transport
                        url = $_.url; command = $_.command; args = @($_.args)
                        enabled = [bool]$_.enabled; headers = $_.headers; env = $_.env
                        lastOk = $(if ($ce) { [bool]$ce.ok } else { $null })
                        toolCount = $(if ($ce -and $ce.res -and $ce.res.tools) { @($ce.res.tools).Count } else { 0 })
                        lastError = $(if ($ce -and (-not $ce.ok) -and $ce.res) { [string]$ce.res.error } else { "" })
                    }
                })
                Send-HttpResponse -Stream $stream -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes((ConvertTo-JsonLarge -InputObject @{ ok = $true; servers = $enriched }))) -IsHttps $isHttpsOrigin
            } elseif ($method -eq "POST") {
                $mp = $null; try { $mp = ConvertFrom-JsonLarge -JsonText $bodyStr } catch {}
                if (-not $mp -or (-not ($mp.ContainsKey("servers")))) {
                    Send-HttpResponse -Stream $stream -StatusCode 400 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Missing servers array."}')) -IsHttps $isHttpsOrigin
                } else {
                    $svRes = Save-McpServersConfig -State $State -Servers @($mp["servers"])
                    Write-AgentAuditLog -State $State -RemoteIp $rateLimitIp -Action "MCP_SAVE_SERVERS" -Target "count=$($svRes.count)" -Ok ([bool]$svRes.ok)
                    Send-HttpResponse -Stream $stream -StatusCode $(if ($svRes.ok) { 200 } else { 400 }) -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes(($svRes | ConvertTo-Json -Compress))) -IsHttps $isHttpsOrigin
                }
            } else {
                Send-HttpResponse -Stream $stream -StatusCode 405 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Method not allowed."}')) -IsHttps $isHttpsOrigin
            }
        }
        elseif ($path -eq "/api/mcp/test") {
            if ($method -ne "POST") {
                Send-HttpResponse -Stream $stream -StatusCode 405 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Method not allowed."}')) -IsHttps $isHttpsOrigin
            } elseif (-not $isAdmin) {
                Send-HttpResponse -Stream $stream -StatusCode 403 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Admin access required."}')) -IsHttps $isHttpsOrigin
            } else {
                $tp = $null; try { $tp = ConvertFrom-JsonLarge -JsonText $bodyStr } catch {}
                $targetSrv = $null
                if ($tp -and $tp["id"]) {
                    $targetSrv = @(Get-McpServersConfig -State $State -MaskSecrets $false) | Where-Object { $_.id -eq [string]$tp["id"] } | Select-Object -First 1
                } elseif ($tp -and ($tp["url"] -or $tp["command"])) {
                    $trp = if ($tp["transport"] -eq "stdio") { "stdio" } else { "http" }
                    $hdrObj = if ($tp["headers"] -is [System.Collections.IDictionary]) { $tp["headers"] } else { @{} }
                    $envObj = if ($tp["env"] -is [System.Collections.IDictionary]) { $tp["env"] } else { @{} }
                    $argArr = if ($tp["args"]) { @($tp["args"]) } else { @() }
                    $targetSrv = @{ id = "test"; name = $(if ($tp["name"]) { [string]$tp["name"] } else { "test" }); transport = $trp; url = ([string]$tp["url"]).Trim(); command = ([string]$tp["command"]).Trim(); args = $argArr; enabled = $true; headers = $hdrObj; env = $envObj }
                }
                if (-not $targetSrv) {
                    Send-HttpResponse -Stream $stream -StatusCode 400 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Server id, url, or command required."}')) -IsHttps $isHttpsOrigin
                } else {
                    $tr = Get-McpServerSessionAndTools -State $State -Server $targetSrv -TimeoutMs 10000
                    if ($targetSrv.id -ne "test" -and $State.McpToolsCache) {
                        $State.McpToolsCache[$targetSrv.id] = @{ ok = $tr.ok; res = $tr; at = [DateTime]::UtcNow }
                    }
                    $tNames = @($tr.tools | ForEach-Object { if ($_ -is [System.Collections.IDictionary]) { [string]$_["name"] } })
                    $outM = @{ ok = [bool]$tr.ok; ms = [int]$tr.ms; toolCount = $tNames.Count; tools = $tNames; error = [string]$tr.error }
                    Send-HttpResponse -Stream $stream -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes(($outM | ConvertTo-Json -Depth 4 -Compress))) -IsHttps $isHttpsOrigin
                }
            }
        }
        elseif ($path -eq "/api/agent/snapshots") {
            if (-not $isAdmin) {
                Send-HttpResponse -Stream $stream -StatusCode 403 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Admin access required."}')) -IsHttps $isHttpsOrigin
            } else {
                $cid = if ($queryStr -match "chatId=([^&]+)") { [uri]::UnescapeDataString($Matches[1]) } else { "default" }
                $snaps = @(Get-AgentSnapshots -State $State -ChatId $cid -Limit 40)
                Send-HttpResponse -Stream $stream -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes((@{ ok = $true; snapshots = $snaps } | ConvertTo-Json -Depth 4 -Compress))) -IsHttps $isHttpsOrigin
            }
        }
        elseif ($path -eq "/api/agent/undo") {
            if ($method -ne "POST") {
                Send-HttpResponse -Stream $stream -StatusCode 405 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Method not allowed."}')) -IsHttps $isHttpsOrigin
            } elseif (-not $isAdmin) {
                Send-HttpResponse -Stream $stream -StatusCode 403 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Admin access required."}')) -IsHttps $isHttpsOrigin
            } else {
                $up = $null; try { $up = $bodyStr | ConvertFrom-Json } catch {}
                $sid = if ($up -and $up.snapshotId) { ([string]$up.snapshotId).Trim() } else { "" }
                $cid = if ($up -and $up.chatId) { ([string]$up.chatId).Trim() } else { "default" }
                $ur = Restore-AgentSnapshot -State $State -ChatId $cid -SnapshotId $sid
                $ucode = if ($ur.ok) { 200 } else { 400 }
                Write-AgentAuditLog -State $State -RemoteIp $rateLimitIp -Action "AGENT_UNDO" -Target "$sid ($($ur.path))" -Ok ([bool]$ur.ok)
                Send-HttpResponse -Stream $stream -StatusCode $ucode -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes(($ur | ConvertTo-Json -Depth 4 -Compress))) -IsHttps $isHttpsOrigin
            }
        }
        elseif ($path -eq "/api/agent/run/cancel") {
            if ($method -ne "POST") {
                Send-HttpResponse -Stream $stream -StatusCode 405 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Method not allowed."}')) -IsHttps $isHttpsOrigin
            } elseif (-not $effAllowAgent) {
                Send-HttpResponse -Stream $stream -StatusCode 403 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"PC Agent access required."}')) -IsHttps $isHttpsOrigin
            } else {
                $cp = $null; try { $cp = $bodyStr | ConvertFrom-Json } catch {}
                $rid = if ($cp -and $cp.runId) { ([string]$cp.runId).Trim() } else { "" }
                $found = $false; $activeReqId = ""
                [System.Threading.Monitor]::Enter($State.AgentRunsLock)
                try {
                    if ($rid -and $State.AgentRuns.ContainsKey($rid)) {
                        $rn = $State.AgentRuns[$rid]
                        $rn.CancelRequested = $true
                        $activeReqId = [string]$rn.ActiveRequestId
                        $found = $true
                    }
                } finally { [System.Threading.Monitor]::Exit($State.AgentRunsLock) }
                if ($activeReqId) { [void](Request-CancelChatStream -State $State -RequestId $activeReqId) }
                Send-HttpResponse -Stream $stream -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes((@{ ok = $true; found = $found } | ConvertTo-Json -Compress))) -IsHttps $isHttpsOrigin
            }
        }
        elseif ($path -eq "/api/agent/run/confirm") {
            if ($method -ne "POST") {
                Send-HttpResponse -Stream $stream -StatusCode 405 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Method not allowed."}')) -IsHttps $isHttpsOrigin
            } elseif (-not $effAllowAgent) {
                Send-HttpResponse -Stream $stream -StatusCode 403 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"PC Agent access required."}')) -IsHttps $isHttpsOrigin
            } else {
                $cp = $null; try { $cp = $bodyStr | ConvertFrom-Json } catch {}
                $rid = if ($cp -and $cp.runId) { ([string]$cp.runId).Trim() } else { "" }
                $cid = if ($cp -and $cp.confirmId) { ([string]$cp.confirmId).Trim() } else { "" }
                $dec = if ($cp -and $cp.decision) { ([string]$cp.decision).Trim().ToLowerInvariant() } else { "cancel" }
                if ($dec -notin @("run","allow_session","cancel")) { $dec = "cancel" }
                $okFound = $false; $statusCodeC = 404; $errC = "Run not found."
                [System.Threading.Monitor]::Enter($State.AgentRunsLock)
                try {
                    if ($rid -and $State.AgentRuns.ContainsKey($rid)) {
                        $rnC = $State.AgentRuns[$rid]
                        if ($rnC.Status -ne "waiting_confirm" -or (-not $rnC.PendingConfirm)) {
                            $statusCodeC = 409; $errC = "Run is not waiting for confirmation."
                        } elseif ($cid -and $rnC.PendingConfirm.id -and ($cid -ne [string]$rnC.PendingConfirm.id)) {
                            $statusCodeC = 409; $errC = "Stale confirmation ID."
                        } else {
                            $rnC.ConfirmDecision = $dec
                            $okFound = $true; $statusCodeC = 200; $errC = ""
                        }
                    }
                } finally { [System.Threading.Monitor]::Exit($State.AgentRunsLock) }
                Send-HttpResponse -Stream $stream -StatusCode $statusCodeC -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes((@{ ok = $okFound; decision = $dec; error = $errC } | ConvertTo-Json -Compress))) -IsHttps $isHttpsOrigin
            }
        }
        elseif ($path -eq "/api/agent/run") {
            if (-not $effAllowAgent) {
                Write-AgentAuditLog -State $State -RemoteIp $rateLimitIp -Action "BLOCKED_AGENT_RUN" -Target "403 Forbidden ($sessionRole)" -Ok $false
                Send-HttpResponse -Stream $stream -StatusCode 403 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"PC Agent access is disabled for this account."}')) -IsHttps $isHttpsOrigin
            } elseif ($method -eq "GET") {
                $rid = Get-QueryParamValue -QueryString $queryStr -Key "id"
                $qChatId = Get-QueryParamValue -QueryString $queryStr -Key "chatId"
                $sinceRaw = Get-QueryParamValue -QueryString $queryStr -Key "since"
                $since = 0; if ($sinceRaw -match '^\d+$') { $since = [int]$sinceRaw }
                if ($rid) {
                    $snap = Get-ServerAgentRunSnapshot -State $State -RunId $rid -Since $since
                    if ($snap) {
                        Send-HttpResponse -Stream $stream -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes((ConvertTo-JsonLarge -InputObject $snap))) -IsHttps $isHttpsOrigin
                    } else {
                        Send-HttpResponse -Stream $stream -StatusCode 404 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Agent run not found."}')) -IsHttps $isHttpsOrigin
                    }
                } elseif ($qChatId) {
                    $snapC = if (Get-Command Get-ActiveAgentRunForChat -ErrorAction SilentlyContinue) { Get-ActiveAgentRunForChat -State $State -ChatId $qChatId -Since $since } else { $null }
                    if ($snapC) {
                        Send-HttpResponse -Stream $stream -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes((ConvertTo-JsonLarge -InputObject $snapC))) -IsHttps $isHttpsOrigin
                    } else {
                        Send-HttpResponse -Stream $stream -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":true,"active":false}')) -IsHttps $isHttpsOrigin
                    }
                } else {
                    Send-HttpResponse -Stream $stream -StatusCode 404 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Agent run not found."}')) -IsHttps $isHttpsOrigin
                }
            } elseif ($method -eq "POST") {
                $rl = Test-RateLimit -State $State -BucketName "chat" -Key $rateLimitIp -Limit 30 -WindowSec 60
                if ($rl -gt 0) {
                    Send-HttpResponse -Stream $stream -StatusCode 429 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes((@{ ok = $false; error = "Too many requests. Retry in ${rl}s." } | ConvertTo-Json -Compress))) -IsHttps $isHttpsOrigin
                } else {
                    $ap = $null; try { $ap = ConvertFrom-JsonLarge -JsonText $bodyStr } catch {}
                    if (-not $ap -or -not $ap.model -or -not $ap.messages) {
                        Send-HttpResponse -Stream $stream -StatusCode 400 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Missing model or messages."}')) -IsHttps $isHttpsOrigin
                    } else {
                        $rn = Start-ServerAgentRun -State $State -Payload $ap -IsLocal $isLocal -RemoteIp $rateLimitIp
                        if ($rn -and $rn.Busy) {
                            Send-HttpResponse -Stream $stream -StatusCode 429 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes((@{ ok = $false; error = [string]$rn.Error } | ConvertTo-Json -Compress))) -IsHttps $isHttpsOrigin
                        } else {
                            Write-AgentAuditLog -State $State -RemoteIp $rateLimitIp -Action "AGENT_RUN_START" -Target "$($rn.Id) ($($rn.AgentMode) | $($rn.Model))" -Ok $true
                            Send-HttpResponse -Stream $stream -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes((@{ ok = $true; runId = $rn.Id; status = "running" } | ConvertTo-Json -Compress))) -IsHttps $isHttpsOrigin
                        }
                    }
                }
            } else {
                Send-HttpResponse -Stream $stream -StatusCode 405 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Method not allowed."}')) -IsHttps $isHttpsOrigin
            }
        }
        elseif ($path -eq "/api/agent") {
            if ($method -ne "POST") {
                Send-HttpResponse -Stream $stream -StatusCode 405 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Method not allowed."}')) -IsHttps $isHttpsOrigin
            } elseif (-not $effAllowAgent) {
                Write-AgentAuditLog -State $State -RemoteIp $rateLimitIp -Action "BLOCKED_AGENT" -Target "403 Forbidden ($sessionRole)" -Ok $false
                Send-HttpResponse -Stream $stream -StatusCode 403 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"PC Agent access is disabled for this account."}')) -IsHttps $isHttpsOrigin
            } else {
                $payload = $null
                try { $payload = $bodyStr | ConvertFrom-Json } catch {
                    $safeJson = Repair-AgentJsonString -RawText $bodyStr
                    try { $payload = $safeJson | ConvertFrom-Json } catch {
                        $er = (@{ ok = $false; output = "Invalid tool call JSON: $($_.Exception.Message)" } | ConvertTo-Json -Compress)
                        Send-HttpResponse -Stream $stream -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes($er)) -IsHttps $isHttpsOrigin
                        break
                    }
                }
                $aMode = if ($payload.agentMode) { [string]$payload.agentMode } else { "confirm" }
                $cId = if ($payload.chatId) { [string]$payload.chatId } else { "default" }
                $result = if (Get-Command Invoke-AgentToolV2 -ErrorAction SilentlyContinue) {
                    Invoke-AgentToolV2 -State $State -Payload $payload -IsLocal $isLocal -RemoteIp $rateLimitIp -IsSessionAuthenticated $isAuthorized -AgentMode $aMode -ChatId $cId
                } else {
                    Invoke-AgentTool -State $State -Payload $payload -IsLocal $isLocal -RemoteIp $rateLimitIp -IsSessionAuthenticated $isAuthorized
                }
                Send-HttpResponse -Stream $stream -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes((ConvertTo-JsonLarge -InputObject $result))) -IsHttps $isHttpsOrigin
            }
        }
        elseif ($path -eq "/api/chat-cancel") {
            if ($method -ne "POST") {
                Send-HttpResponse -Stream $stream -StatusCode 405 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Method not allowed."}')) -IsHttps $isHttpsOrigin
            } else {
                $rlC = Test-RateLimit -State $State -BucketName "cancel" -Key $rateLimitIp -Limit 30 -WindowSec 60
                if ($rlC -gt 0) {
                    Send-HttpResponse -Stream $stream -StatusCode 429 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Too many cancel requests."}')) -IsHttps $isHttpsOrigin
                } else {
                    $cp = $null
                    try { $cp = $bodyStr | ConvertFrom-Json } catch {}
                    $rid = if ($cp -and $cp.requestId) { ([string]$cp.requestId).Trim() } else { "" }
                    if (-not $rid -or $rid -notmatch '^[a-zA-Z0-9._:-]{4,120}$') {
                        Send-HttpResponse -Stream $stream -StatusCode 400 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Invalid requestId."}')) -IsHttps $isHttpsOrigin
                    } else {
                        $callerScope = if ($isAdmin) { "admin" } else { "guest" }
                        $cancelled = Request-CancelChatStream -State $State -RequestId $rid -CallerScope $callerScope
                        Send-HttpResponse -Stream $stream -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes((@{ ok = $true; cancelled = [bool]$cancelled } | ConvertTo-Json -Compress))) -IsHttps $isHttpsOrigin
                    }
                }
            }
        }
        elseif ($path -eq "/api/settings/runtime") {
            if ($method -eq "GET") {
                $srvRt = Get-ServerSettings -State $State
                $rtObj = if ($srvRt.runtimeOpts) { $srvRt.runtimeOpts } else { Get-DefaultRuntimeOpts }
                $outRt = @{ ok = $true; runtimeOpts = $rtObj; logicalCores = [Environment]::ProcessorCount }
                Send-HttpResponse -Stream $stream -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes(($outRt | ConvertTo-Json -Depth 5 -Compress))) -IsHttps $isHttpsOrigin
            } elseif ($method -eq "POST") {
                if (-not $isAdmin) {
                    Send-HttpResponse -Stream $stream -StatusCode 403 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Admin access required."}')) -IsHttps $isHttpsOrigin
                } else {
                    $rpIn = $null; try { $rpIn = ConvertFrom-JsonLarge -JsonText $bodyStr } catch {}
                    $optsIn = if ($rpIn -is [System.Collections.IDictionary] -and $rpIn.ContainsKey("runtimeOpts")) { $rpIn["runtimeOpts"] } else { $rpIn }
                    $savedRt = Save-ServerSettings -State $State -Cfg @{ runtimeOpts = $optsIn }
                    Write-AgentAuditLog -State $State -RemoteIp $rateLimitIp -Action "RUNTIME_OPTS" -Target "numGpu=$($savedRt.runtimeOpts.numGpu) numThread=$($savedRt.runtimeOpts.numThread) kv=$($savedRt.runtimeOpts.ollamaKvCacheType)" -Ok $true
                    Send-HttpResponse -Stream $stream -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes((@{ ok = $true; runtimeOpts = $savedRt.runtimeOpts } | ConvertTo-Json -Depth 5 -Compress))) -IsHttps $isHttpsOrigin
                }
            } else {
                Send-HttpResponse -Stream $stream -StatusCode 405 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Method not allowed."}')) -IsHttps $isHttpsOrigin
            }
        }
        elseif ($path -eq "/api/settings/backend") {
            if ($method -eq "GET") {
                $scB = Get-ServerSettings -State $State
                $curOlUrl = Get-OllamaBaseUrl -State $State
                $ext = $scB.externalLlama
                $extMask = if ($ext -and $ext.apiKey) { "••••••" } else { "" }
                $llamaExeInfo = if (Get-Command Get-LlamaServerExeInfo -ErrorAction SilentlyContinue) { Get-LlamaServerExeInfo -State $State } else { @{ path = ""; source = "none" } }
                $llamaRunningB = $false
                if ($State.LlamaProc) { try { $llamaRunningB = (-not $State.LlamaProc.HasExited) } catch {} }
                $outB = @{
                    ok              = $true
                    primaryBackend  = [string]$scB.primaryBackend
                    ollamaUrl       = $curOlUrl
                    ollamaIsRemote  = (-not (Test-IsLocalOllamaUrl -BaseUrl $curOlUrl))
                    ollamaInstalled = (Test-IsOllamaInstalledLocal)
                    llamaInstalled  = ($llamaExeInfo.path.Length -gt 0)
                    llamaRunning    = $llamaRunningB
                    llamaExeSource  = [string]$llamaExeInfo.source
                    externalLlama   = @{
                        url       = if ($ext -and $ext.url) { [string]$ext.url } else { "" }
                        name      = if ($ext -and $ext.name) { [string]$ext.name } else { "External llama-server" }
                        ctxSize   = if ($ext -and $ext.ctxSize) { [int]$ext.ctxSize } else { 0 }
                        hasApiKey = [bool]($ext -and $ext.apiKey)
                        apiKey    = $extMask
                    }
                }
                Send-HttpResponse -Stream $stream -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes((ConvertTo-JsonLarge -InputObject $outB))) -IsHttps $isHttpsOrigin
            } elseif ($method -eq "POST") {
                if (-not $isAdmin) {
                    Send-HttpResponse -Stream $stream -StatusCode 403 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Admin access required."}')) -IsHttps $isHttpsOrigin
                } else {
                    $bIn = $null; try { $bIn = ConvertFrom-JsonLarge -JsonText $bodyStr } catch {}
                    $patch = @{}
                    if ($bIn -is [System.Collections.IDictionary]) {
                        if ($bIn.ContainsKey("primaryBackend") -and $bIn["primaryBackend"] -in @("ollama", "llama-server", "external-llama")) {
                            $patch.primaryBackend = [string]$bIn["primaryBackend"]
                        }
                        if ($bIn.ContainsKey("externalLlama") -and ($bIn["externalLlama"] -is [System.Collections.IDictionary])) {
                            $patch.externalLlama = $bIn["externalLlama"]
                        }
                    }
                    $savedB = Save-ServerSettings -State $State -Cfg $patch
                    Sync-ExternalLlamaProvider -State $State
                    if ($State.GpuLock) { [System.Threading.Monitor]::Enter($State.GpuLock); try { $State.GpuCache = $null; $State.LastGpuCheck = [DateTime]::MinValue } finally { [System.Threading.Monitor]::Exit($State.GpuLock) } }
                    Write-AgentAuditLog -State $State -RemoteIp $rateLimitIp -Action "BACKEND_CONFIG" -Target "primary=$($savedB.primaryBackend) extUrl=$($savedB.externalLlama.url)" -Ok $true
                    $extSaved = $savedB.externalLlama
                    $resB = @{
                        ok             = $true
                        primaryBackend = [string]$savedB.primaryBackend
                        externalLlama  = @{
                            url       = [string]$extSaved.url
                            name      = [string]$extSaved.name
                            ctxSize   = [int]$extSaved.ctxSize
                            hasApiKey = [bool]$extSaved.apiKey
                            apiKey    = if ($extSaved.apiKey) { "••••••" } else { "" }
                        }
                    }
                    Send-HttpResponse -Stream $stream -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes((ConvertTo-JsonLarge -InputObject $resB))) -IsHttps $isHttpsOrigin
                }
            } else {
                Send-HttpResponse -Stream $stream -StatusCode 405 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Method not allowed."}')) -IsHttps $isHttpsOrigin
            }
        }
        elseif ($path -eq "/api/backend/test-external") {
            if ($method -ne "POST") {
                Send-HttpResponse -Stream $stream -StatusCode 405 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Method not allowed."}')) -IsHttps $isHttpsOrigin
            } elseif (-not $isAdmin) {
                Send-HttpResponse -Stream $stream -StatusCode 403 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Admin access required."}')) -IsHttps $isHttpsOrigin
            } else {
                $tInE = $null; try { $tInE = ConvertFrom-JsonLarge -JsonText $bodyStr } catch {}
                $scE = Get-ServerSettings -State $State
                $uTest = if ($tInE -and $tInE["url"]) { ([string]$tInE["url"]).Trim() } elseif ($scE.externalLlama -and $scE.externalLlama.url) { [string]$scE.externalLlama.url } else { "" }
                $kTest = ""
                if ($tInE -and $tInE.ContainsKey("apiKey") -and ([string]$tInE["apiKey"]).Trim() -and ([string]$tInE["apiKey"]).Trim() -ne "••••••") {
                    $kTest = ([string]$tInE["apiKey"]).Trim()
                } elseif ($scE.externalLlama -and $scE.externalLlama.apiKey) {
                    $kTest = [string]$scE.externalLlama.apiKey
                }
                $trE = Test-ExternalLlamaServer -Url $uTest -ApiKey $kTest -TimeoutMs 4000
                $codeE = if ($trE.ok) { 200 } else { 502 }
                Send-HttpResponse -Stream $stream -StatusCode $codeE -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes((ConvertTo-JsonLarge -InputObject $trE))) -IsHttps $isHttpsOrigin
            }
        }
        elseif ($path -eq "/api/settings/ollama") {
            if ($method -eq "GET") {
                $curUrl = Get-OllamaBaseUrl -State $State
                $isRem = -not (Test-IsLocalOllamaUrl -BaseUrl $curUrl)
                $outO = @{ ok = $true; ollamaUrl = $curUrl; isRemote = $isRem }
                Send-HttpResponse -Stream $stream -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes(($outO | ConvertTo-Json -Compress))) -IsHttps $isHttpsOrigin
            } elseif ($method -eq "POST") {
                if (-not $isAdmin) {
                    Send-HttpResponse -Stream $stream -StatusCode 403 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Admin access required."}')) -IsHttps $isHttpsOrigin
                } else {
                    $oIn = $null; try { $oIn = $bodyStr | ConvertFrom-Json } catch {}
                    $rawU = if ($oIn -and $null -ne $oIn.ollamaUrl) { ([string]$oIn.ollamaUrl).Trim() } else { "" }
                    if ($rawU) {
                        $normU = Normalize-OllamaBaseUrl -RawUrl $rawU
                        if (-not $normU) {
                            Send-HttpResponse -Stream $stream -StatusCode 400 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Invalid URL. Use http://host:11434 or https://host."}')) -IsHttps $isHttpsOrigin
                        } else {
                            [void](Save-ServerSettings -State $State -Cfg @{ ollamaUrl = $normU })
                            if ($State.ShowCacheLock) { [System.Threading.Monitor]::Enter($State.ShowCacheLock); try { $State.ModelShowCache.Clear() } finally { [System.Threading.Monitor]::Exit($State.ShowCacheLock) } }
                            if ($State.GpuLock) { [System.Threading.Monitor]::Enter($State.GpuLock); try { $State.GpuCache = $null; $State.LastGpuCheck = [DateTime]::MinValue } finally { [System.Threading.Monitor]::Exit($State.GpuLock) } }
                            $isRemN = -not (Test-IsLocalOllamaUrl -BaseUrl $normU)
                            Write-AgentAuditLog -State $State -RemoteIp $rateLimitIp -Action "OLLAMA_URL" -Target $normU -Ok $true
                            Send-HttpResponse -Stream $stream -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes((@{ ok = $true; ollamaUrl = $normU; isRemote = $isRemN } | ConvertTo-Json -Compress))) -IsHttps $isHttpsOrigin
                        }
                    } else {
                        [void](Save-ServerSettings -State $State -Cfg @{ ollamaUrl = "" })
                        if ($State.ShowCacheLock) { [System.Threading.Monitor]::Enter($State.ShowCacheLock); try { $State.ModelShowCache.Clear() } finally { [System.Threading.Monitor]::Exit($State.ShowCacheLock) } }
                        if ($State.GpuLock) { [System.Threading.Monitor]::Enter($State.GpuLock); try { $State.GpuCache = $null; $State.LastGpuCheck = [DateTime]::MinValue } finally { [System.Threading.Monitor]::Exit($State.GpuLock) } }
                        $defU = Get-OllamaBaseUrl -State $State
                        $isRemD = -not (Test-IsLocalOllamaUrl -BaseUrl $defU)
                        Write-AgentAuditLog -State $State -RemoteIp $rateLimitIp -Action "OLLAMA_URL" -Target "RESET ($defU)" -Ok $true
                        Send-HttpResponse -Stream $stream -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes((@{ ok = $true; ollamaUrl = $defU; isRemote = $isRemD } | ConvertTo-Json -Compress))) -IsHttps $isHttpsOrigin
                    }
                }
            } else {
                Send-HttpResponse -Stream $stream -StatusCode 405 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Method not allowed."}')) -IsHttps $isHttpsOrigin
            }
        }
        elseif ($path -eq "/api/ollama/test") {
            if ($method -ne "POST") {
                Send-HttpResponse -Stream $stream -StatusCode 405 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Method not allowed."}')) -IsHttps $isHttpsOrigin
            } elseif (-not $isAdmin) {
                Send-HttpResponse -Stream $stream -StatusCode 403 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Admin access required."}')) -IsHttps $isHttpsOrigin
            } else {
                $tIn = $null; try { $tIn = $bodyStr | ConvertFrom-Json } catch {}
                $rawT = if ($tIn -and $tIn.url) { ([string]$tIn.url).Trim() } else { Get-OllamaBaseUrl -State $State }
                $normT = Normalize-OllamaBaseUrl -RawUrl $rawT
                if (-not $normT) {
                    Send-HttpResponse -Stream $stream -StatusCode 400 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Invalid URL. Use http://host:11434 or https://host."}')) -IsHttps $isHttpsOrigin
                } else {
                    $sw = [System.Diagnostics.Stopwatch]::StartNew()
                    try {
                        $respT = Invoke-RestMethod -Uri "$normT/api/tags" -Method GET -TimeoutSec 5
                        $sw.Stop()
                        $cntT = if ($respT -and $respT.models) { @($respT.models).Count } else { 0 }
                        $isRemT = -not (Test-IsLocalOllamaUrl -BaseUrl $normT)
                        Send-HttpResponse -Stream $stream -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes((@{ ok = $true; url = $normT; isRemote = $isRemT; modelCount = $cntT; latencyMs = [int]$sw.ElapsedMilliseconds } | ConvertTo-Json -Compress))) -IsHttps $isHttpsOrigin
                    } catch {
                        $sw.Stop()
                        $ei = Get-WebExceptionDetails -Exception $_.Exception
                        Send-HttpResponse -Stream $stream -StatusCode 502 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes((@{ ok = $false; url = $normT; error = $ei.Message } | ConvertTo-Json -Compress))) -IsHttps $isHttpsOrigin
                    }
                }
            }
        }
        elseif ($path -eq "/api/memories") {
            if (-not $canUseChats) {
                Send-HttpResponse -Stream $stream -StatusCode 403 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Account access required for persistent memory."}')) -IsHttps $isHttpsOrigin
            } else {
                $memOwner = if ($isAdmin -or (-not $sessionUserId)) { "local" } else { "user:$sessionUserId" }
                if ($method -eq "GET") {
                    $mList = @(Get-UserMemories -State $State -OwnerScope $memOwner)
                    $scMem = Get-ServerSettings -State $State
                    Send-HttpResponse -Stream $stream -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes((ConvertTo-JsonLarge -InputObject @{ ok = $true; enabled = [bool]$scMem.memoryEnabled; count = $mList.Count; memories = [object[]]$mList }))) -IsHttps $isHttpsOrigin
                } elseif ($method -eq "POST") {
                    $mp = $null; try { $mp = ConvertFrom-JsonLarge -JsonText $bodyStr } catch {}
                    $mText = if ($mp -and $mp["text"]) { [string]$mp["text"] } else { "" }
                    $mCat = if ($mp -and $mp["category"]) { [string]$mp["category"] } else { "fact" }
                    $mr = Add-UserMemory -State $State -OwnerScope $memOwner -Text $mText -Category $mCat -Source "manual"
                    $code = if ($mr.ok) { 200 } else { 400 }
                    Send-HttpResponse -Stream $stream -StatusCode $code -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes((ConvertTo-JsonLarge -InputObject $mr))) -IsHttps $isHttpsOrigin
                } elseif ($method -eq "PUT") {
                    $mp = $null; try { $mp = ConvertFrom-JsonLarge -JsonText $bodyStr } catch {}
                    $mid = if ($mp -and $mp["id"]) { [string]$mp["id"] } else { "" }
                    $mText = if ($mp -and $mp["text"]) { [string]$mp["text"] } else { "" }
                    $mCat = if ($mp -and $mp["category"]) { [string]$mp["category"] } else { "" }
                    $mr = Update-UserMemory -State $State -OwnerScope $memOwner -Id $mid -Text $mText -Category $mCat
                    $code = if ($mr.ok) { 200 } else { 400 }
                    Send-HttpResponse -Stream $stream -StatusCode $code -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes((ConvertTo-JsonLarge -InputObject $mr))) -IsHttps $isHttpsOrigin
                } elseif ($method -eq "DELETE") {
                    $mid = Get-QueryParamValue -QueryString $queryStr -Key "id"
                    if (-not $mid -and $bodyStr) { try { $dp = ConvertFrom-JsonLarge -JsonText $bodyStr; if ($dp -and $dp["id"]) { $mid = [string]$dp["id"] } } catch {} }
                    $dr = Remove-UserMemory -State $State -OwnerScope $memOwner -Id $mid
                    Send-HttpResponse -Stream $stream -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes((ConvertTo-JsonLarge -InputObject $dr))) -IsHttps $isHttpsOrigin
                } else {
                    Send-HttpResponse -Stream $stream -StatusCode 405 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Method not allowed."}')) -IsHttps $isHttpsOrigin
                }
            }
        }
        elseif ($path -eq "/api/memories/tidy") {
            if ($method -ne "POST") {
                Send-HttpResponse -Stream $stream -StatusCode 405 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Method not allowed."}')) -IsHttps $isHttpsOrigin
            } elseif (-not $canUseChats) {
                Send-HttpResponse -Stream $stream -StatusCode 403 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Account access required."}')) -IsHttps $isHttpsOrigin
            } else {
                $memOwner = if ($isAdmin -or (-not $sessionUserId)) { "local" } else { "user:$sessionUserId" }
                $tr = Invoke-TidyUserMemories -State $State -OwnerScope $memOwner
                Send-HttpResponse -Stream $stream -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes((ConvertTo-JsonLarge -InputObject $tr))) -IsHttps $isHttpsOrigin
            }
        }
        elseif ($path -eq "/api/memories/toggle") {
            if ($method -ne "POST") {
                Send-HttpResponse -Stream $stream -StatusCode 405 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Method not allowed."}')) -IsHttps $isHttpsOrigin
            } elseif (-not $isAdmin) {
                Send-HttpResponse -Stream $stream -StatusCode 403 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Admin access required."}')) -IsHttps $isHttpsOrigin
            } else {
                $tp = $null; try { $tp = ConvertFrom-JsonLarge -JsonText $bodyStr } catch {}
                $enVal = if ($tp -and $null -ne $tp["enabled"]) { [bool]$tp["enabled"] } else { $true }
                [void](Save-ServerSettings -State $State -Cfg @{ memoryEnabled = $enVal })
                Send-HttpResponse -Stream $stream -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes((@{ ok = $true; enabled = $enVal } | ConvertTo-Json -Compress))) -IsHttps $isHttpsOrigin
            }
        }
        elseif ($path -eq "/api/arena/leaderboard") {
            if ($method -ne "GET") {
                Send-HttpResponse -Stream $stream -StatusCode 405 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Method not allowed."}')) -IsHttps $isHttpsOrigin
            } else {
                $lb = Get-ArenaLeaderboard -State $State
                Send-HttpResponse -Stream $stream -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes((ConvertTo-JsonLarge -InputObject $lb))) -IsHttps $isHttpsOrigin
            }
        }
        elseif ($path -eq "/api/arena/vote") {
            if ($method -ne "POST") {
                Send-HttpResponse -Stream $stream -StatusCode 405 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Method not allowed."}')) -IsHttps $isHttpsOrigin
            } else {
                $vp = $null; try { $vp = ConvertFrom-JsonLarge -JsonText $bodyStr } catch {}
                $ma = if ($vp -and $vp["modelA"]) { [string]$vp["modelA"] } else { "" }
                $mb = if ($vp -and $vp["modelB"]) { [string]$vp["modelB"] } else { "" }
                $win = if ($vp -and $vp["winner"]) { ([string]$vp["winner"]).ToLowerInvariant() } else { "" }
                $bl = if ($vp -and $null -ne $vp["isBlind"]) { [bool]$vp["isBlind"] } else { $true }
                $psn = if ($vp -and $vp["prompt"]) { [string]$vp["prompt"] } else { "" }
                if ((-not $effAllowCloud) -and ((Test-IsBillableCloudModelId -ModelId $ma) -or (Test-IsBillableCloudModelId -ModelId $mb))) {
                    Send-HttpResponse -Stream $stream -StatusCode 403 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Cloud models are disabled for this account."}')) -IsHttps $isHttpsOrigin
                } else {
                    $ownA = if ($isAdmin -or (-not $sessionUserId)) { "local" } else { "user:$sessionUserId" }
                    $vr = Record-ArenaVote -State $State -ModelA $ma -ModelB $mb -Winner $win -IsBlind $bl -PromptSnippet $psn -OwnerScope $ownA
                    $code = if ($vr.ok) { 200 } else { 400 }
                    Send-HttpResponse -Stream $stream -StatusCode $code -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes((ConvertTo-JsonLarge -InputObject $vr))) -IsHttps $isHttpsOrigin
                }
            }
        }
        elseif ($path -eq "/api/arena/reset") {
            if ($method -ne "POST") {
                Send-HttpResponse -Stream $stream -StatusCode 405 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Method not allowed."}')) -IsHttps $isHttpsOrigin
            } elseif (-not $isAdmin) {
                Send-HttpResponse -Stream $stream -StatusCode 403 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Admin access required."}')) -IsHttps $isHttpsOrigin
            } else {
                $rr = Reset-ArenaLeaderboard -State $State
                Send-HttpResponse -Stream $stream -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes((ConvertTo-JsonLarge -InputObject $rr))) -IsHttps $isHttpsOrigin
            }
        }
        elseif ($path -eq "/api/research/start") {
            if ($method -ne "POST") {
                Send-HttpResponse -Stream $stream -StatusCode 405 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Method not allowed."}')) -IsHttps $isHttpsOrigin
            } elseif (-not $canUseChats) {
                Send-HttpResponse -Stream $stream -StatusCode 403 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Account access required for Deep Research."}')) -IsHttps $isHttpsOrigin
            } else {
                $rp = $null; try { $rp = ConvertFrom-JsonLarge -JsonText $bodyStr } catch {}
                $rTopic = if ($rp -and $rp["topic"]) { [string]$rp["topic"] } else { "" }
                $rModel = if ($rp -and $rp["model"]) { [string]$rp["model"] } else { "" }
                $rMax = if ($rp -and $rp["maxSources"]) { [int]$rp["maxSources"] } else { 6 }
                if ((-not $effAllowCloud) -and (Test-IsBillableCloudModelId -ModelId $rModel)) {
                    Send-HttpResponse -Stream $stream -StatusCode 403 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Cloud models are disabled for this account."}')) -IsHttps $isHttpsOrigin
                } else {
                    $ownR = if ($isAdmin -or (-not $sessionUserId)) { "local" } else { "user:$sessionUserId" }
                    $rs = Start-DeepResearchRun -State $State -Topic $rTopic -Model $rModel -MaxSources $rMax -OwnerScope $ownR
                    $code = if ($rs.ok) { 200 } else { 400 }
                    Send-HttpResponse -Stream $stream -StatusCode $code -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes((ConvertTo-JsonLarge -InputObject $rs))) -IsHttps $isHttpsOrigin
                }
            }
        }
        elseif ($path -eq "/api/research/status") {
            if ($method -ne "GET") {
                Send-HttpResponse -Stream $stream -StatusCode 405 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Method not allowed."}')) -IsHttps $isHttpsOrigin
            } else {
                $rid = Get-QueryParamValue -QueryString $queryStr -Key "id"
                $ownR = if ($isAdmin -or (-not $sessionUserId)) { "local" } else { "user:$sessionUserId" }
                $stR = if ($rid) { Get-DeepResearchStatus -State $State -RunId $rid -OwnerScope $ownR -IsAdmin $isAdmin } else { $null }
                if ($stR) {
                    Send-HttpResponse -Stream $stream -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes((ConvertTo-JsonLarge -InputObject $stR))) -IsHttps $isHttpsOrigin
                } else {
                    Send-HttpResponse -Stream $stream -StatusCode 404 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Research run not found."}')) -IsHttps $isHttpsOrigin
                }
            }
        }
        elseif ($path -eq "/api/research/cancel") {
            if ($method -ne "POST") {
                Send-HttpResponse -Stream $stream -StatusCode 405 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Method not allowed."}')) -IsHttps $isHttpsOrigin
            } else {
                $cp = $null; try { $cp = ConvertFrom-JsonLarge -JsonText $bodyStr } catch {}
                $rid = if ($cp -and $cp["id"]) { [string]$cp["id"] } else { Get-QueryParamValue -QueryString $queryStr -Key "id" }
                $ownR = if ($isAdmin -or (-not $sessionUserId)) { "local" } else { "user:$sessionUserId" }
                $cr = Stop-DeepResearchRun -State $State -RunId $rid -OwnerScope $ownR -IsAdmin $isAdmin
                Send-HttpResponse -Stream $stream -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes((ConvertTo-JsonLarge -InputObject $cr))) -IsHttps $isHttpsOrigin
            }
        }
        elseif ($path -eq "/api/llama/status") {
            if (-not $isAdmin) {
                Send-HttpResponse -Stream $stream -StatusCode 403 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Admin access required."}')) -IsHttps $isHttpsOrigin
            } else {
                $ls = Get-LlamaServerStatus -State $State
                Send-HttpResponse -Stream $stream -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes((ConvertTo-JsonLarge -InputObject $ls))) -IsHttps $isHttpsOrigin
            }
        }
        elseif ($path -eq "/api/llama/releases") {
            if (-not $isAdmin) {
                Send-HttpResponse -Stream $stream -StatusCode 403 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Admin access required."}')) -IsHttps $isHttpsOrigin
            } else {
                $vr = Get-QueryParamValue -QueryString $queryStr -Key "variant"
                $lr = Get-LlamaServerReleases -Variant $vr
                Send-HttpResponse -Stream $stream -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes((ConvertTo-JsonLarge -InputObject $lr))) -IsHttps $isHttpsOrigin
            }
        }
        elseif ($path -eq "/api/llama/install") {
            if ($method -ne "POST") {
                Send-HttpResponse -Stream $stream -StatusCode 405 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Method not allowed."}')) -IsHttps $isHttpsOrigin
            } elseif (-not $isAdmin) {
                Send-HttpResponse -Stream $stream -StatusCode 403 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Admin access required."}')) -IsHttps $isHttpsOrigin
            } else {
                $ip = $null; try { $ip = ConvertFrom-JsonLarge -JsonText $bodyStr } catch {}
                $iv = if ($ip -and $ip["variant"]) { [string]$ip["variant"] } else { "" }
                $ir = Start-LlamaServerInstall -State $State -Variant $iv
                $code = if ($ir.ok) { 200 } else { 409 }
                Send-HttpResponse -Stream $stream -StatusCode $code -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes((ConvertTo-JsonLarge -InputObject $ir))) -IsHttps $isHttpsOrigin
            }
        }
        elseif ($path -eq "/api/llama/config") {
            if ($method -ne "POST") {
                Send-HttpResponse -Stream $stream -StatusCode 405 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Method not allowed."}')) -IsHttps $isHttpsOrigin
            } elseif (-not $isAdmin) {
                Send-HttpResponse -Stream $stream -StatusCode 403 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Admin access required."}')) -IsHttps $isHttpsOrigin
            } else {
                $cp = $null; try { $cp = ConvertFrom-JsonLarge -JsonText $bodyStr } catch {}
                $savedL = Save-LlamaServerConfig -State $State -Updates $cp
                $statusL = Get-LlamaServerStatus -State $State
                Send-HttpResponse -Stream $stream -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes((ConvertTo-JsonLarge -InputObject $statusL))) -IsHttps $isHttpsOrigin
            }
        }
        elseif ($path -eq "/api/llama/probe-exe") {
            if ($method -ne "POST") {
                Send-HttpResponse -Stream $stream -StatusCode 405 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Method not allowed."}')) -IsHttps $isHttpsOrigin
            } elseif (-not $isAdmin) {
                Send-HttpResponse -Stream $stream -StatusCode 403 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Admin access required."}')) -IsHttps $isHttpsOrigin
            } else {
                $pp = $null; try { $pp = ConvertFrom-JsonLarge -JsonText $bodyStr } catch {}
                $exeP = if ($pp -and $pp["exePath"]) { [string]$pp["exePath"] } else { Find-LlamaServerExe -State $State }
                $pr = Test-LlamaServerExe -ExePath $exeP
                $codeP = if ($pr.ok) { 200 } else { 400 }
                Send-HttpResponse -Stream $stream -StatusCode $codeP -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes((ConvertTo-JsonLarge -InputObject $pr))) -IsHttps $isHttpsOrigin
            }
        }
        elseif ($path -eq "/api/llama/command-preview") {
            if ($method -ne "POST") {
                Send-HttpResponse -Stream $stream -StatusCode 405 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Method not allowed."}')) -IsHttps $isHttpsOrigin
            } elseif (-not $isAdmin) {
                Send-HttpResponse -Stream $stream -StatusCode 403 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Admin access required."}')) -IsHttps $isHttpsOrigin
            } else {
                $pv = $null; try { $pv = ConvertFrom-JsonLarge -JsonText $bodyStr } catch {}
                $cfgPv = Get-LlamaServerConfig -State $State
                $pModel = if ($pv -and $pv["modelPath"]) { [string]$pv["modelPath"] } else { [string]$cfgPv.lastModelPath }
                $pMm = if ($pv -and $pv["mmprojPath"]) { [string]$pv["mmprojPath"] } else { "" }
                $pPort = if ($pv -and $pv["port"]) { [int]$pv["port"] } else { 0 }
                $pCtx = if ($pv -and $pv["ctxSize"]) { [int]$pv["ctxSize"] } else { 0 }
                $pNgl = if ($pv -and $null -ne $pv["gpuLayers"]) { [int]$pv["gpuLayers"] } else { -99 }
                $pThr = if ($pv -and $null -ne $pv["threads"]) { [int]$pv["threads"] } else { -1 }
                $pFa = if ($pv -and $null -ne $pv["flashAttn"]) { if ([bool]$pv["flashAttn"]) { 1 } else { 0 } } else { -1 }
                $pKv = if ($pv -and $pv["kvCacheType"]) { [string]$pv["kvCacheType"] } else { "" }
                $pExe = if ($pv -and $pv["customExePath"]) { [string]$pv["customExePath"] } else { "" }
                if ($pv -and $pv.ContainsKey("extraArgs")) {
                    $cmdPv = Build-LlamaServerCommandArgs -State $State -Config $cfgPv -ModelPath $pModel -MmprojPath $pMm -Port $pPort -CtxSize $pCtx -GpuLayers $pNgl -Threads $pThr -FlashAttn $pFa -KvCacheType $pKv -ExtraArgs ([string]$pv["extraArgs"]) -ExePathOverride $pExe
                } else {
                    $cmdPv = Build-LlamaServerCommandArgs -State $State -Config $cfgPv -ModelPath $pModel -MmprojPath $pMm -Port $pPort -CtxSize $pCtx -GpuLayers $pNgl -Threads $pThr -FlashAttn $pFa -KvCacheType $pKv -ExePathOverride $pExe -UseSavedExtraArgs
                }
                $cmdPv.ok = $true
                Send-HttpResponse -Stream $stream -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes((ConvertTo-JsonLarge -InputObject $cmdPv))) -IsHttps $isHttpsOrigin
            }
        }
        elseif ($path -eq "/api/llama/logs") {
            if (-not $isAdmin) {
                Send-HttpResponse -Stream $stream -StatusCode 403 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Admin access required."}')) -IsHttps $isHttpsOrigin
            } else {
                $rtL = if (Get-Command Get-LlamaServerRuntimeInfo -ErrorAction SilentlyContinue) { Get-LlamaServerRuntimeInfo -State $State } else { @{ running = $false } }
                $linesL = if (Get-Command Get-LlamaServerRecentLogs -ErrorAction SilentlyContinue) { Get-LlamaServerRecentLogs -State $State -Tail 100 } else { [string[]]@() }
                Send-HttpResponse -Stream $stream -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes((ConvertTo-JsonLarge -InputObject @{ ok = $true; running = [bool]$rtL.running; lines = [string[]]@($linesL) }))) -IsHttps $isHttpsOrigin
            }
        }
        elseif ($path -eq "/api/context/inspect") {
            if ($method -ne "POST") {
                Send-HttpResponse -Stream $stream -StatusCode 405 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Method not allowed."}')) -IsHttps $isHttpsOrigin
            } else {
                $ci = $null; try { $ci = ConvertFrom-JsonLarge -JsonText $bodyStr } catch {}
                $ciModel = if ($ci -and $ci["model"]) { [string]$ci["model"] } else { "" }
                $rootUrl = ""; $apiKeyCI = ""
                if ($ciModel -match '^provider:local-llama-server:' -and (Get-Command Get-LlamaServerRuntimeInfo -ErrorAction SilentlyContinue)) {
                    $rtCI = Get-LlamaServerRuntimeInfo -State $State
                    if ($rtCI -and $rtCI.running -and $rtCI.port -gt 0) { $rootUrl = "http://127.0.0.1:$($rtCI.port)" }
                } elseif ($ciModel -match '^provider:external-llama-server:' -and (Get-Command Get-ProviderById -ErrorAction SilentlyContinue)) {
                    $extP = Get-ProviderById -State $State -ProviderId "external-llama-server" -MaskSecrets $false
                    if ($extP -and $extP.enabled -and $extP.baseUrl) {
                        $rootUrl = ([string]$extP.baseUrl).TrimEnd('/') -replace '/v1$', ''
                        $apiKeyCI = [string]$extP.apiKey
                    }
                }
                if (-not $rootUrl) {
                    Send-HttpResponse -Stream $stream -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":true,"exact":false,"counts":null,"slots":[]}')) -IsHttps $isHttpsOrigin
                } else {
                    $segsIn = if ($ci -and ($ci["segments"] -is [System.Collections.IDictionary])) { $ci["segments"] } else { @{} }
                    $exactCounts = @{}
                    $anyOk = $false
                    foreach ($sk in @("system","memory","tools","rag","user","assistant","toolResults","draft")) {
                        $sTxt = if ($segsIn.ContainsKey($sk) -and $segsIn[$sk]) { [string]$segsIn[$sk] } else { "" }
                        if (-not $sTxt) { $exactCounts[$sk] = 0; continue }
                        $tk = if (Get-Command Invoke-LlamaServerTokenize -ErrorAction SilentlyContinue) { Invoke-LlamaServerTokenize -BaseRootUrl $rootUrl -ApiKey $apiKeyCI -Text $sTxt } else { -1 }
                        if ($tk -ge 0) { $exactCounts[$sk] = [int]$tk; $anyOk = $true }
                        else { $exactCounts[$sk] = -1 }
                    }
                    $slotsOut = if (Get-Command Get-LlamaServerSlots -ErrorAction SilentlyContinue) { @(Get-LlamaServerSlots -BaseRootUrl $rootUrl -ApiKey $apiKeyCI) } else { @() }
                    $resCI = @{ ok = $true; exact = $anyOk; counts = $exactCounts; slots = [object[]]@($slotsOut) }
                    Send-HttpResponse -Stream $stream -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes((ConvertTo-JsonLarge -InputObject $resCI))) -IsHttps $isHttpsOrigin
                }
            }
        }
        elseif ($path -eq "/api/chat/compact") {
            if ($method -ne "POST") {
                Send-HttpResponse -Stream $stream -StatusCode 405 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Method not allowed."}')) -IsHttps $isHttpsOrigin
            } elseif (-not $canUseChats) {
                Send-HttpResponse -Stream $stream -StatusCode 403 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Account access required."}')) -IsHttps $isHttpsOrigin
            } else {
                $cp = $null; try { $cp = ConvertFrom-JsonLarge -JsonText $bodyStr } catch {}
                $cpModel = if ($cp -and $cp["model"]) { [string]$cp["model"] } else { "" }
                $cpMsgs = if ($cp -and $cp["messages"]) { @($cp["messages"]) } else { @() }
                $keepN = if ($cp -and $null -ne $cp["keepRecent"]) { [Math]::Max(2, [Math]::Min(12, [int]$cp["keepRecent"])) } else { 4 }
                if ($cpMsgs.Count -le $keepN) {
                    Send-HttpResponse -Stream $stream -StatusCode 400 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Not enough messages to compact yet."}')) -IsHttps $isHttpsOrigin
                } elseif ((-not $effAllowCloud) -and (Test-IsBillableCloudModelId -ModelId $cpModel)) {
                    Send-HttpResponse -Stream $stream -StatusCode 403 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Cloud models are disabled for this account."}')) -IsHttps $isHttpsOrigin
                } else {
                    $oldSlice = @($cpMsgs[0..($cpMsgs.Count - $keepN - 1)])
                    $sbOld = New-Object System.Text.StringBuilder
                    foreach ($om in $oldSlice) {
                        if (-not $om) { continue }
                        $rl = if ($om -is [System.Collections.IDictionary]) { [string]$om["role"] } else { [string]$om.role }
                        $ct = if ($om -is [System.Collections.IDictionary]) { [string]$om["content"] } else { [string]$om.content }
                        $ct = ([regex]::Replace($ct, '(?is)<think>[\s\S]*?(?:</think>|$)', '') -replace '\s+', ' ').Trim()
                        if ($ct.Length -gt 600) { $ct = $ct.Substring(0, 600) + "..." }
                        if ($ct) { [void]$sbOld.AppendLine("[$rl]: $ct") }
                        if ($sbOld.Length -gt 14000) { break }
                    }
                    $summaryOut = ""
                    $usedLlm = $false
                    if ($cpModel -and (Get-Command Invoke-ResearchLlmText -ErrorAction SilentlyContinue)) {
                        try {
                            $llmSum = Invoke-ResearchLlmText -State $State -Model $cpModel `
                                -SystemPrompt "Summarize the earlier conversation into crisp bullet points preserving exact facts, decisions, file paths, code choices, constraints, and unresolved tasks. No preamble, max 250 words." `
                                -UserPrompt $sbOld.ToString() -MaxTokens 600 -Temp 0.2
                            if ($llmSum -and $llmSum.Trim().Length -ge 20) {
                                $summaryOut = $llmSum.Trim()
                                $usedLlm = $true
                            }
                        } catch {}
                    }
                    if (-not $summaryOut) {
                        $det = $sbOld.ToString()
                        if ($det.Length -gt 1800) { $det = $det.Substring(0, 1800) + "`n..." }
                        $summaryOut = $det.Trim()
                    }
                    $resCp = @{ ok = $true; summary = $summaryOut; usedLlm = $usedLlm; compactedCount = $oldSlice.Count; keptCount = $keepN }
                    Send-HttpResponse -Stream $stream -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes((ConvertTo-JsonLarge -InputObject $resCp))) -IsHttps $isHttpsOrigin
                }
            }
        }
        elseif ($path -eq "/api/llama/models") {
            if (-not $isAdmin) {
                Send-HttpResponse -Stream $stream -StatusCode 403 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Admin access required."}')) -IsHttps $isHttpsOrigin
            } else {
                $lms = @(Get-LocalGgufModels -State $State)
                Send-HttpResponse -Stream $stream -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes((ConvertTo-JsonLarge -InputObject @{ ok = $true; models = [object[]]$lms }))) -IsHttps $isHttpsOrigin
            }
        }
        elseif ($path -eq "/api/llama/download") {
            if ($method -ne "POST") {
                Send-HttpResponse -Stream $stream -StatusCode 405 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Method not allowed."}')) -IsHttps $isHttpsOrigin
            } elseif (-not $isAdmin) {
                Send-HttpResponse -Stream $stream -StatusCode 403 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Admin access required."}')) -IsHttps $isHttpsOrigin
            } else {
                $dp = $null; try { $dp = ConvertFrom-JsonLarge -JsonText $bodyStr } catch {}
                $repo = if ($dp -and $dp["repo"]) { [string]$dp["repo"] } else { "" }
                $qnt = if ($dp -and $dp["quant"]) { [string]$dp["quant"] } else { "" }
                $dr = Start-HfGgufDownload -State $State -RepoId $repo -Quant $qnt
                $code = if ($dr.ok) { 200 } else { 400 }
                Send-HttpResponse -Stream $stream -StatusCode $code -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes((ConvertTo-JsonLarge -InputObject $dr))) -IsHttps $isHttpsOrigin
            }
        }
        elseif ($path -eq "/api/llama/download-cancel") {
            if ($method -ne "POST" -or -not $isAdmin) {
                Send-HttpResponse -Stream $stream -StatusCode 403 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Admin access required."}')) -IsHttps $isHttpsOrigin
            } else {
                $cr = Stop-HfGgufDownload -State $State
                Send-HttpResponse -Stream $stream -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes((ConvertTo-JsonLarge -InputObject $cr))) -IsHttps $isHttpsOrigin
            }
        }
        elseif ($path -eq "/api/llama/start") {
            if ($method -ne "POST") {
                Send-HttpResponse -Stream $stream -StatusCode 405 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Method not allowed."}')) -IsHttps $isHttpsOrigin
            } elseif (-not $isAdmin) {
                Send-HttpResponse -Stream $stream -StatusCode 403 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Admin access required."}')) -IsHttps $isHttpsOrigin
            } else {
                $sp = $null; try { $sp = ConvertFrom-JsonLarge -JsonText $bodyStr } catch {}
                $mp = if ($sp -and $sp["modelPath"]) { [string]$sp["modelPath"] } else { "" }
                $mm = if ($sp -and $sp["mmprojPath"]) { [string]$sp["mmprojPath"] } else { "" }
                $cx = if ($sp -and $sp["ctxSize"]) { [int]$sp["ctxSize"] } else { 0 }
                $ng = if ($sp -and $null -ne $sp["gpuLayers"]) { [int]$sp["gpuLayers"] } else { -99 }
                $th = if ($sp -and $null -ne $sp["threads"]) { [int]$sp["threads"] } else { -1 }
                $kv = if ($sp -and $sp["kvCacheType"]) { [string]$sp["kvCacheType"] } else { "" }
                $fa = if ($sp -and $null -ne $sp["flashAttn"]) { if ([bool]$sp["flashAttn"]) { 1 } else { 0 } } else { -1 }
                $pt = if ($sp -and $sp["port"]) { [int]$sp["port"] } else { 0 }
                $ce = if ($sp -and $sp["customExePath"]) { [string]$sp["customExePath"] } else { "" }
                if ($sp -and $sp.ContainsKey("extraArgs")) {
                    $sr = Start-LlamaServerProcess -State $State -ModelPath $mp -MmprojPath $mm -CtxSize $cx -GpuLayers $ng -Threads $th -KvCacheType $kv -FlashAttn $fa -Port $pt -ExtraArgs ([string]$sp["extraArgs"]) -CustomExePath $ce
                } else {
                    $sr = Start-LlamaServerProcess -State $State -ModelPath $mp -MmprojPath $mm -CtxSize $cx -GpuLayers $ng -Threads $th -KvCacheType $kv -FlashAttn $fa -Port $pt -CustomExePath $ce
                }
                $code = if ($sr.ok) { 200 } else { 400 }
                Send-HttpResponse -Stream $stream -StatusCode $code -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes((ConvertTo-JsonLarge -InputObject $sr))) -IsHttps $isHttpsOrigin
            }
        }
        elseif ($path -eq "/api/llama/stop") {
            if ($method -ne "POST") {
                Send-HttpResponse -Stream $stream -StatusCode 405 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Method not allowed."}')) -IsHttps $isHttpsOrigin
            } elseif (-not $isAdmin) {
                Send-HttpResponse -Stream $stream -StatusCode 403 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Admin access required."}')) -IsHttps $isHttpsOrigin
            } else {
                $sr = Stop-LlamaServerProcess -State $State
                Send-HttpResponse -Stream $stream -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes((ConvertTo-JsonLarge -InputObject $sr))) -IsHttps $isHttpsOrigin
            }
        }
        elseif ($path -eq "/api/gguf/inspect") {
            if (-not $isAdmin) {
                Send-HttpResponse -Stream $stream -StatusCode 403 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Admin access required."}')) -IsHttps $isHttpsOrigin
            } else {
                $fp = Get-QueryParamValue -QueryString $queryStr -Key "path"
                $lay = if ($fp -and (Test-Path -LiteralPath $fp -PathType Leaf)) { Get-GgufKvLayoutFromFile -FilePath $fp -State $State } else { @{} }
                Send-HttpResponse -Stream $stream -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes((ConvertTo-JsonLarge -InputObject @{ ok = ($lay.Count -gt 0); layout = $lay }))) -IsHttps $isHttpsOrigin
            }
        }
        elseif ($path -eq "/api/system/ollama-tuning") {
            if ($method -ne "POST") {
                Send-HttpResponse -Stream $stream -StatusCode 405 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Method not allowed."}')) -IsHttps $isHttpsOrigin
            } elseif (-not $isAdmin) {
                Send-HttpResponse -Stream $stream -StatusCode 403 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Admin access required."}')) -IsHttps $isHttpsOrigin
            } else {
                $tpIn = $null; try { $tpIn = $bodyStr | ConvertFrom-Json } catch {}
                $faBool = if ($tpIn -and $null -ne $tpIn.ollamaFlashAttn) { [bool]$tpIn.ollamaFlashAttn } else { $true }
                $kvStr = if ($tpIn -and $tpIn.ollamaKvCacheType -in @("f16","q8_0","q4_0")) { [string]$tpIn.ollamaKvCacheType } else { "q8_0" }
                $doRestart = [bool]($tpIn -and $tpIn.restart)
                $savedT = Save-ServerSettings -State $State -Cfg @{ runtimeOpts = @{ ollamaFlashAttn = $faBool; ollamaKvCacheType = $kvStr } }
                $restarted = $false
                $curOlBase = Get-OllamaBaseUrl -State $State
                $isRemOl = -not (Test-IsLocalOllamaUrl -BaseUrl $curOlBase)
                if ($doRestart -and (-not $isRemOl)) {
                    try {
                        $olExe = (Get-Command ollama -ErrorAction SilentlyContinue).Source
                        if (-not $olExe) {
                            $cands = @((Join-Path $env:LOCALAPPDATA "Programs\Ollama\ollama.exe"), (Join-Path $env:ProgramFiles "Ollama\ollama.exe"))
                            foreach ($c in $cands) { if ($c -and (Test-Path $c)) { $olExe = $c; break } }
                        }
                        if ($olExe) {
                            Get-Process -ErrorAction SilentlyContinue | Where-Object { $_.ProcessName -in @("ollama","ollama app","ollama_llama_server") } | Stop-Process -Force -ErrorAction SilentlyContinue
                            Start-Sleep -Milliseconds 500
                            [Environment]::SetEnvironmentVariable("OLLAMA_HOST", "127.0.0.1:11434", "Process")
                            [Environment]::SetEnvironmentVariable("OLLAMA_FLASH_ATTENTION", $(if ($faBool) { "1" } else { "0" }), "Process")
                            [Environment]::SetEnvironmentVariable("OLLAMA_KV_CACHE_TYPE", $kvStr, "Process")
                            Start-Process -FilePath $olExe -ArgumentList "serve" -WindowStyle Hidden
                            for ($wi = 0; $wi -lt 16; $wi++) {
                                Start-Sleep -Milliseconds 250
                                if (Get-NetTCPConnection -LocalPort 11434 -State Listen -ErrorAction SilentlyContinue) { $restarted = $true; break }
                            }
                        }
                    } catch {}
                }
                Write-AgentAuditLog -State $State -RemoteIp $rateLimitIp -Action "OLLAMA_TUNING" -Target "fa=$faBool kv=$kvStr restart=$restarted remote=$isRemOl" -Ok $true
                Send-HttpResponse -Stream $stream -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes((@{ ok = $true; restarted = $restarted; isRemote = $isRemOl; runtimeOpts = $savedT.runtimeOpts } | ConvertTo-Json -Depth 5 -Compress))) -IsHttps $isHttpsOrigin
            }
        }
        elseif ($path -eq "/api/providers") {
            if (-not $isAdmin) {
                Send-HttpResponse -Stream $stream -StatusCode 403 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Admin access required."}')) -IsHttps $isHttpsOrigin
            } elseif ($method -eq "GET") {
                $prvs = [object[]]@()
                if (Get-Command Get-ProvidersConfig -ErrorAction SilentlyContinue) { $prvs = [object[]]@(Get-ProvidersConfig -State $State -MaskSecrets $true) }
                $presets = [object[]]@()
                if (Get-Command Get-ProviderPresets -ErrorAction SilentlyContinue) { $presets = [object[]]@(Get-ProviderPresets) }
                Send-HttpResponse -Stream $stream -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes((ConvertTo-JsonLarge -InputObject @{ ok = $true; providers = $prvs; presets = $presets }))) -IsHttps $isHttpsOrigin
            } elseif ($method -eq "POST") {
                $ppIn = $null; try { $ppIn = ConvertFrom-JsonLarge -JsonText $bodyStr } catch {}
                if (-not $ppIn -or -not ($ppIn.ContainsKey("providers"))) {
                    Send-HttpResponse -Stream $stream -StatusCode 400 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Missing providers array."}')) -IsHttps $isHttpsOrigin
                } else {
                    $svP = Save-ProvidersConfig -State $State -Providers @($ppIn["providers"])
                    Write-AgentAuditLog -State $State -RemoteIp $rateLimitIp -Action "PROVIDERS_SAVE" -Target "count=$($svP.count)" -Ok ([bool]$svP.ok)
                    Send-HttpResponse -Stream $stream -StatusCode $(if ($svP.ok) { 200 } else { 400 }) -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes((ConvertTo-JsonLarge -InputObject $svP))) -IsHttps $isHttpsOrigin
                }
            } else {
                Send-HttpResponse -Stream $stream -StatusCode 405 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Method not allowed."}')) -IsHttps $isHttpsOrigin
            }
        }
        elseif ($path -eq "/api/providers/test") {
            if ($method -ne "POST") {
                Send-HttpResponse -Stream $stream -StatusCode 405 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Method not allowed."}')) -IsHttps $isHttpsOrigin
            } elseif (-not $isAdmin) {
                Send-HttpResponse -Stream $stream -StatusCode 403 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Admin access required."}')) -IsHttps $isHttpsOrigin
            } else {
                $tpIn = $null; try { $tpIn = ConvertFrom-JsonLarge -JsonText $bodyStr } catch {}
                $pObj = $null
                if ($tpIn -and $tpIn["id"] -and (-not $tpIn["baseUrl"])) {
                    $pObj = Get-ProviderById -State $State -ProviderId ([string]$tpIn["id"]) -MaskSecrets $false
                } elseif ($tpIn) {
                    $kIn = if ($tpIn.ContainsKey("apiKey") -and $tpIn["apiKey"]) { ([string]$tpIn["apiKey"]).Trim() } else { "" }
                    $exP = if ($tpIn["id"]) { Get-ProviderById -State $State -ProviderId ([string]$tpIn["id"]) -MaskSecrets $false } else { $null }
                    if (($kIn -eq "••••••" -or $kIn -eq "") -and $exP) { $kIn = [string]$exP.apiKey }
                    $tHdrs = @{}
                    if ($tpIn.ContainsKey("headers") -and ($tpIn["headers"] -is [System.Collections.IDictionary])) {
                        $oldH = if ($exP -and $exP.headers) { $exP.headers } else { @{} }
                        foreach ($hk in $tpIn["headers"].Keys) {
                            $hks = ([string]$hk).Trim()
                            $hv = ([string]$tpIn["headers"][$hk]).Trim()
                            if ($hv -eq "••••••" -and $oldH.ContainsKey($hks)) { $hv = [string]$oldH[$hks] }
                            if ($hks -and $hv -and $hv -notmatch '[\r\n]') { $tHdrs[$hks] = $hv }
                        }
                    } elseif ($exP -and $exP.headers) {
                        $tHdrs = $exP.headers
                    }
                    $tSec = if ($tpIn.ContainsKey("timeoutSec") -and $tpIn["timeoutSec"]) { try { [Math]::Max(15, [Math]::Min(600, [int]$tpIn["timeoutSec"])) } catch { 10 } } elseif ($exP -and $exP.timeoutSec) { [int]$exP.timeoutSec } else { 10 }
                    $pObj = @{
                        id = if ($tpIn["id"]) { [string]$tpIn["id"] } else { "test" }
                        name = if ($tpIn["name"]) { [string]$tpIn["name"] } else { "Test" }
                        kind = if ($tpIn["kind"] -eq "anthropic") { "anthropic" } else { "openai" }
                        baseUrl = ([string]$tpIn["baseUrl"]).Trim()
                        apiKey = $kIn
                        headers = $tHdrs
                        timeoutSec = $tSec
                    }
                }
                $trP = Test-ProviderConnection -State $State -Provider $pObj -TimeoutMs 10000
                Send-HttpResponse -Stream $stream -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes((ConvertTo-JsonLarge -InputObject $trP))) -IsHttps $isHttpsOrigin
            }
        }
        elseif ($path -eq "/api/docs/extract") {
            if ($method -ne "POST") {
                Send-HttpResponse -Stream $stream -StatusCode 405 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Method not allowed."}')) -IsHttps $isHttpsOrigin
            } else {
                $rlD = Test-RateLimit -State $State -BucketName "docs" -Key $rateLimitIp -Limit 30 -WindowSec 60
                if ($rlD -gt 0) {
                    Send-HttpResponse -Stream $stream -StatusCode 429 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Too many document uploads."}')) -IsHttps $isHttpsOrigin
                } else {
                    $dp = $null; try { $dp = ConvertFrom-JsonLarge -JsonText $bodyStr } catch {}
                    $fName = if ($dp -and $dp["fileName"]) { [string]$dp["fileName"] } else { "doc.txt" }
                    $b64D = if ($dp -and $dp["base64"]) { ([string]$dp["base64"]).Trim() } else { "" }
                    if (-not $b64D -or $b64D.Length -gt 21000000) {
                        Send-HttpResponse -Stream $stream -StatusCode 400 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Invalid or oversized document (max 15 MB)."}')) -IsHttps $isHttpsOrigin
                    } else {
                        try {
                            $docBytes = [Convert]::FromBase64String($b64D)
                            if ($docBytes.Length -gt 15728640) { throw "Document exceeds 15 MB limit." }
                            $extD = Extract-DocumentText -FileName $fName -Bytes $docBytes
                            Send-HttpResponse -Stream $stream -StatusCode $(if ($extD.ok) { 200 } else { 400 }) -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes((ConvertTo-JsonLarge -InputObject $extD))) -IsHttps $isHttpsOrigin
                        } catch {
                            Send-HttpResponse -Stream $stream -StatusCode 400 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes((@{ ok = $false; error = $_.Exception.Message } | ConvertTo-Json -Compress))) -IsHttps $isHttpsOrigin
                        }
                    }
                }
            }
        }
        elseif ($path -eq "/api/workspaces") {
            if ($method -eq "GET") {
                $wsList = [object[]]@()
                if (Get-Command Get-WorkspacesList -ErrorAction SilentlyContinue) { $wsList = [object[]]@(Get-WorkspacesList -State $State -UserId $sessionUserId -Role $sessionRole -AllowedWorkspaces $effAllowedWorkspaces) }
                Send-HttpResponse -Stream $stream -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes((ConvertTo-JsonLarge -InputObject @{ ok = $true; workspaces = $wsList }))) -IsHttps $isHttpsOrigin
            } elseif ($method -eq "POST") {
                if (-not $isAdmin) {
                    Send-HttpResponse -Stream $stream -StatusCode 403 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Admin access required to manage workspaces."}')) -IsHttps $isHttpsOrigin
                } else {
                    $wp = $null; try { $wp = ConvertFrom-JsonLarge -JsonText $bodyStr } catch {}
                    $svW = Save-Workspace -State $State -WorkspaceObj $wp -OwnerId $sessionUserId
                    Send-HttpResponse -Stream $stream -StatusCode $(if ($svW.ok) { 200 } else { 400 }) -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes((ConvertTo-JsonLarge -InputObject $svW))) -IsHttps $isHttpsOrigin
                }
            } elseif ($method -eq "DELETE") {
                if (-not $isAdmin) {
                    Send-HttpResponse -Stream $stream -StatusCode 403 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Admin access required."}')) -IsHttps $isHttpsOrigin
                } else {
                    $wid = Get-QueryParamValue -QueryString $queryStr -Key "id"
                    $rmW = Remove-Workspace -State $State -WorkspaceId $wid
                    Send-HttpResponse -Stream $stream -StatusCode $(if ($rmW.ok) { 200 } else { 400 }) -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes(($rmW | ConvertTo-Json -Compress))) -IsHttps $isHttpsOrigin
                }
            } else {
                Send-HttpResponse -Stream $stream -StatusCode 405 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Method not allowed."}')) -IsHttps $isHttpsOrigin
            }
        }
        elseif ($path -eq "/api/workspaces/docs") {
            if (-not $isAdmin) {
                Send-HttpResponse -Stream $stream -StatusCode 403 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Admin access required."}')) -IsHttps $isHttpsOrigin
            } elseif ($method -eq "POST") {
                $wdp = $null; try { $wdp = ConvertFrom-JsonLarge -JsonText $bodyStr } catch {}
                $wid = if ($wdp -and $wdp["workspaceId"]) { [string]$wdp["workspaceId"] } else { "" }
                $fnW = if ($wdp -and $wdp["fileName"]) { [string]$wdp["fileName"] } else { "document.txt" }
                $b64W = if ($wdp -and $wdp["base64"]) { ([string]$wdp["base64"]).Trim() } else { "" }
                if (-not $wid -or -not $b64W -or $b64W.Length -gt 21000000) {
                    Send-HttpResponse -Stream $stream -StatusCode 400 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Missing workspaceId or invalid document payload."}')) -IsHttps $isHttpsOrigin
                } else {
                    try {
                        $docBytesW = [Convert]::FromBase64String($b64W)
                        $forceW = [bool]($wdp.ContainsKey("force") -and $wdp["force"])
                        $addW = Add-WorkspaceDocument -State $State -WorkspaceId $wid -FileName $fnW -Bytes $docBytesW -Force $forceW
                        Send-HttpResponse -Stream $stream -StatusCode $(if ($addW.ok) { 200 } elseif ($addW.duplicate) { 409 } else { 400 }) -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes((ConvertTo-JsonLarge -InputObject $addW))) -IsHttps $isHttpsOrigin
                    } catch {
                        Send-HttpResponse -Stream $stream -StatusCode 400 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes((@{ ok = $false; error = $_.Exception.Message } | ConvertTo-Json -Compress))) -IsHttps $isHttpsOrigin
                    }
                }
            } elseif ($method -eq "DELETE") {
                $wid = Get-QueryParamValue -QueryString $queryStr -Key "workspaceId"
                $did = Get-QueryParamValue -QueryString $queryStr -Key "docId"
                $rmD = Remove-WorkspaceDocument -State $State -WorkspaceId $wid -DocId $did
                Send-HttpResponse -Stream $stream -StatusCode $(if ($rmD.ok) { 200 } else { 400 }) -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes(($rmD | ConvertTo-Json -Compress))) -IsHttps $isHttpsOrigin
            } else {
                Send-HttpResponse -Stream $stream -StatusCode 405 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Method not allowed."}')) -IsHttps $isHttpsOrigin
            }
        }
        elseif ($path -eq "/api/workspaces/reindex") {
            if ($method -ne "POST") {
                Send-HttpResponse -Stream $stream -StatusCode 405 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Method not allowed."}')) -IsHttps $isHttpsOrigin
            } elseif (-not $isAdmin) {
                Send-HttpResponse -Stream $stream -StatusCode 403 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Admin access required."}')) -IsHttps $isHttpsOrigin
            } else {
                $wrp = $null; try { $wrp = ConvertFrom-JsonLarge -JsonText $bodyStr } catch {}
                $widR = if ($wrp -and $wrp["workspaceId"]) { [string]$wrp["workspaceId"] } else { "" }
                $rx = Invoke-ReindexWorkspace -State $State -WorkspaceId $widR
                Send-HttpResponse -Stream $stream -StatusCode $(if ($rx.ok) { 200 } else { 400 }) -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes((ConvertTo-JsonLarge -InputObject $rx))) -IsHttps $isHttpsOrigin
            }
        }
        elseif ($path -eq "/api/workspaces/url") {
            if ($method -ne "POST") {
                Send-HttpResponse -Stream $stream -StatusCode 405 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Method not allowed."}')) -IsHttps $isHttpsOrigin
            } elseif (-not $isAdmin) {
                Send-HttpResponse -Stream $stream -StatusCode 403 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Admin access required."}')) -IsHttps $isHttpsOrigin
            } else {
                $rlU = Test-RateLimit -State $State -BucketName "wsurl" -Key $rateLimitIp -Limit 20 -WindowSec 60
                if ($rlU -gt 0) {
                    Send-HttpResponse -Stream $stream -StatusCode 429 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Too many URL imports. Please wait a moment."}')) -IsHttps $isHttpsOrigin
                } else {
                    $wup = $null; try { $wup = ConvertFrom-JsonLarge -JsonText $bodyStr } catch {}
                    $widU = if ($wup -and $wup["workspaceId"]) { [string]$wup["workspaceId"] } else { "" }
                    $urlIn = if ($wup -and $wup["url"]) { ([string]$wup["url"]).Trim() } else { "" }
                    $forceU = [bool]($wup -and $wup.ContainsKey("force") -and $wup["force"])
                    if (-not $widU -or -not $urlIn) {
                        Send-HttpResponse -Stream $stream -StatusCode 400 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Missing workspaceId or url."}')) -IsHttps $isHttpsOrigin
                    } else {
                        $addU = Add-WorkspaceUrl -State $State -WorkspaceId $widU -Url $urlIn -Force $forceU
                        Write-AgentAuditLog -State $State -RemoteIp $rateLimitIp -Action "WS_ADD_URL" -Target $urlIn -Ok ([bool]$addU.ok)
                        Send-HttpResponse -Stream $stream -StatusCode $(if ($addU.ok) { 200 } elseif ($addU.duplicate) { 409 } else { 400 }) -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes((ConvertTo-JsonLarge -InputObject $addU))) -IsHttps $isHttpsOrigin
                    }
                }
            }
        }
        elseif ($path -eq "/api/docs/ocr-status") {
            if ($method -ne "GET") {
                Send-HttpResponse -Stream $stream -StatusCode 405 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Method not allowed."}')) -IsHttps $isHttpsOrigin
            } else {
                $ocrInfo = if (Get-Command Get-WinOcrInfo -ErrorAction SilentlyContinue) { Get-WinOcrInfo } else { @{ available = $false; languages = @(); activeLanguage = ""; error = "OCR module not loaded." } }
                Send-HttpResponse -Stream $stream -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes((ConvertTo-JsonLarge -InputObject $ocrInfo))) -IsHttps $isHttpsOrigin
            }
        }
        elseif ($path -eq "/api/docs/ocr") {
            if ($method -ne "POST") {
                Send-HttpResponse -Stream $stream -StatusCode 405 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Method not allowed."}')) -IsHttps $isHttpsOrigin
            } else {
                $rlO = Test-RateLimit -State $State -BucketName "ocr" -Key $rateLimitIp -Limit 20 -WindowSec 60
                if ($rlO -gt 0) {
                    Send-HttpResponse -Stream $stream -StatusCode 429 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Too many OCR requests. Wait a moment."}')) -IsHttps $isHttpsOrigin
                } else {
                    $op = $null; try { $op = ConvertFrom-JsonLarge -JsonText $bodyStr } catch {}
                    $fO = if ($op -and $op["fileName"]) { [string]$op["fileName"] } else { "image.png" }
                    $b64O = if ($op -and $op["base64"]) { ([string]$op["base64"]).Trim() -replace '^data:[^;]+;base64,', '' } else { "" }
                    if (-not $b64O -or $b64O.Length -gt 28000000) {
                        Send-HttpResponse -Stream $stream -StatusCode 400 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Invalid or oversized file for OCR (max 20 MB)."}')) -IsHttps $isHttpsOrigin
                    } else {
                        try {
                            $ocrBytes = [Convert]::FromBase64String($b64O)
                            $extO = [System.IO.Path]::GetExtension($fO).ToLowerInvariant()
                            $ocrOut = if ($extO -eq ".pdf") { Invoke-WinOcrPdfBytes -Bytes $ocrBytes -MaxPages 20 } else { Invoke-WinOcrImageBytes -Bytes $ocrBytes }
                            Send-HttpResponse -Stream $stream -StatusCode $(if ($ocrOut.ok) { 200 } else { 400 }) -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes((ConvertTo-JsonLarge -InputObject $ocrOut))) -IsHttps $isHttpsOrigin
                        } catch {
                            Send-HttpResponse -Stream $stream -StatusCode 400 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes((@{ ok = $false; error = $_.Exception.Message } | ConvertTo-Json -Compress))) -IsHttps $isHttpsOrigin
                        }
                    }
                }
            }
        }
        elseif ($path -eq "/api/backup/export") {
            if ($method -ne "GET") {
                Send-HttpResponse -Stream $stream -StatusCode 405 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Method not allowed."}')) -IsHttps $isHttpsOrigin
            } elseif (-not $isAdmin) {
                Send-HttpResponse -Stream $stream -StatusCode 403 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Admin access required."}')) -IsHttps $isHttpsOrigin
            } else {
                $incSec = ((Get-QueryParamValue -QueryString $queryStr -Key "includeSecrets") -in @("1","true"))
                $bk = New-OnyxBackupZipBytes -State $State -IncludeSecrets $incSec
                if ($bk.ok -and $bk.bytes) {
                    Write-AgentAuditLog -State $State -RemoteIp $rateLimitIp -Action "BACKUP_EXPORT" -Target "secrets=$incSec bytes=$($bk.bytes.Length)" -Ok $true
                    $hdrsBk = "Content-Disposition: attachment; filename=`"$($bk.fileName)`"`r`nCache-Control: no-store`r`n"
                    Send-HttpResponse -Stream $stream -ContentType "application/zip" -BodyBytes $bk.bytes -ExtraHeaders $hdrsBk -IsHttps $isHttpsOrigin
                } else {
                    Send-HttpResponse -Stream $stream -StatusCode 500 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes((ConvertTo-JsonLarge -InputObject $bk))) -IsHttps $isHttpsOrigin
                }
            }
        }
        elseif ($path -eq "/api/backup/import") {
            if ($method -ne "POST") {
                Send-HttpResponse -Stream $stream -StatusCode 405 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Method not allowed."}')) -IsHttps $isHttpsOrigin
            } elseif (-not $isAdmin) {
                Send-HttpResponse -Stream $stream -StatusCode 403 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Admin access required."}')) -IsHttps $isHttpsOrigin
            } else {
                $bpIn = $null; try { $bpIn = ConvertFrom-JsonLarge -JsonText $bodyStr } catch {}
                $b64B = if ($bpIn -and $bpIn["base64"]) { ([string]$bpIn["base64"]).Trim() -replace '^data:[^;]+;base64,', '' } else { "" }
                if (-not $b64B -or $b64B.Length -gt 48000000) {
                    Send-HttpResponse -Stream $stream -StatusCode 400 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Invalid or oversized backup archive (max ~35 MB)."}')) -IsHttps $isHttpsOrigin
                } else {
                    try {
                        $zipBytes = [Convert]::FromBase64String($b64B)
                        $rst = Restore-OnyxBackupZipBytes -State $State -Bytes $zipBytes
                        Write-AgentAuditLog -State $State -RemoteIp $rateLimitIp -Action "BACKUP_IMPORT" -Target "restored=$($rst.restored) skipped=$($rst.skipped)" -Ok ([bool]$rst.ok)
                        Send-HttpResponse -Stream $stream -StatusCode $(if ($rst.ok) { 200 } else { 400 }) -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes((ConvertTo-JsonLarge -InputObject $rst))) -IsHttps $isHttpsOrigin
                    } catch {
                        Send-HttpResponse -Stream $stream -StatusCode 400 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes((@{ ok = $false; error = $_.Exception.Message } | ConvertTo-Json -Compress))) -IsHttps $isHttpsOrigin
                    }
                }
            }
        }
        elseif ($path -eq "/api/image-gen/config") {
            if (-not $isAdmin) {
                Send-HttpResponse -Stream $stream -StatusCode 403 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Admin access required."}')) -IsHttps $isHttpsOrigin
            } elseif ($method -eq "GET") {
                $igC = Get-ImageGenConfig -State $State -MaskSecrets $true
                Send-HttpResponse -Stream $stream -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes((ConvertTo-JsonLarge -InputObject @{ ok = $true; config = $igC }))) -IsHttps $isHttpsOrigin
            } elseif ($method -eq "POST") {
                $igIn = $null; try { $igIn = ConvertFrom-JsonLarge -JsonText $bodyStr } catch {}
                $svIg = Save-ImageGenConfig -State $State -Cfg $igIn
                Write-AgentAuditLog -State $State -RemoteIp $rateLimitIp -Action "IMAGE_GEN_CONFIG" -Target "mode=$($svIg.config.mode) enabled=$($svIg.config.enabled)" -Ok ([bool]$svIg.ok)
                Send-HttpResponse -Stream $stream -StatusCode $(if ($svIg.ok) { 200 } else { 400 }) -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes((ConvertTo-JsonLarge -InputObject $svIg))) -IsHttps $isHttpsOrigin
            } else {
                Send-HttpResponse -Stream $stream -StatusCode 405 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Method not allowed."}')) -IsHttps $isHttpsOrigin
            }
        }
        elseif ($path -eq "/api/image-gen/test") {
            if ($method -ne "POST") {
                Send-HttpResponse -Stream $stream -StatusCode 405 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Method not allowed."}')) -IsHttps $isHttpsOrigin
            } elseif (-not $isAdmin) {
                Send-HttpResponse -Stream $stream -StatusCode 403 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Admin access required."}')) -IsHttps $isHttpsOrigin
            } else {
                $igT = $null; try { $igT = ConvertFrom-JsonLarge -JsonText $bodyStr } catch {}
                $trIg = Test-ImageGenConnection -State $State -OverrideCfg $igT
                Send-HttpResponse -Stream $stream -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes((ConvertTo-JsonLarge -InputObject $trIg))) -IsHttps $isHttpsOrigin
            }
        }
        elseif ($path -eq "/api/image-gen/generate") {
            if ($method -ne "POST") {
                Send-HttpResponse -Stream $stream -StatusCode 405 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Method not allowed."}')) -IsHttps $isHttpsOrigin
            } elseif (-not $isAdmin) {
                Send-HttpResponse -Stream $stream -StatusCode 403 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Admin access required."}')) -IsHttps $isHttpsOrigin
            } else {
                $rlI = Test-RateLimit -State $State -BucketName "imggen" -Key $rateLimitIp -Limit 15 -WindowSec 60
                if ($rlI -gt 0) {
                    Send-HttpResponse -Stream $stream -StatusCode 429 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Too many image requests. Wait a moment."}')) -IsHttps $isHttpsOrigin
                } else {
                    $igG = $null; try { $igG = ConvertFrom-JsonLarge -JsonText $bodyStr } catch {}
                    $prG = if ($igG -and $igG["prompt"]) { [string]$igG["prompt"] } else { "" }
                    $szG = if ($igG -and $igG["size"]) { [string]$igG["size"] } else { "" }
                    $genRes = Invoke-ImageGeneration -State $State -Prompt $prG -SizeOverride $szG
                    Write-AgentAuditLog -State $State -RemoteIp $rateLimitIp -Action "IMAGE_GEN" -Target "mode=$($genRes.mode) model=$($genRes.model)" -Ok ([bool]$genRes.ok)
                    Send-HttpResponse -Stream $stream -StatusCode $(if ($genRes.ok) { 200 } else { 400 }) -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes((ConvertTo-JsonLarge -InputObject $genRes))) -IsHttps $isHttpsOrigin
                }
            }
        }
        elseif ($path -eq "/api/workspaces/query") {
            if ($method -ne "POST") {
                Send-HttpResponse -Stream $stream -StatusCode 405 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Method not allowed."}')) -IsHttps $isHttpsOrigin
            } else {
                $wqp = $null; try { $wqp = ConvertFrom-JsonLarge -JsonText $bodyStr } catch {}
                $wid = if ($wqp -and $wqp["workspaceId"]) { [string]$wqp["workspaceId"] } else { "" }
                $qW = if ($wqp -and $wqp["query"]) { [string]$wqp["query"] } else { "" }
                $topK = if ($wqp -and $wqp["topK"]) { try { [int]$wqp["topK"] } catch { 5 } } else { 5 }
                $hasVisWs = $false
                foreach ($wc in @(Get-WorkspacesList -State $State -UserId $sessionUserId -Role $sessionRole -AllowedWorkspaces $effAllowedWorkspaces)) {
                    if ($wc -is [System.Collections.IDictionary] -and [string]$wc["id"] -eq $wid) { $hasVisWs = $true; break }
                }
                if (-not $hasVisWs) {
                    Send-HttpResponse -Stream $stream -StatusCode 403 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Workspace not accessible."}')) -IsHttps $isHttpsOrigin
                } else {
                    $qrW = Search-WorkspaceChunks -State $State -WorkspaceId $wid -Query $qW -TopK $topK
                    Send-HttpResponse -Stream $stream -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes((ConvertTo-JsonLarge -InputObject $qrW))) -IsHttps $isHttpsOrigin
                }
            }
        }
        elseif ($path -eq "/api/users") {
            if (-not $isAdmin) {
                Send-HttpResponse -Stream $stream -StatusCode 403 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Admin access required."}')) -IsHttps $isHttpsOrigin
            } elseif ($method -eq "GET") {
                $uList = [object[]]@()
                if (Get-Command Get-UsersConfig -ErrorAction SilentlyContinue) { $uList = [object[]]@(Get-UsersConfig -State $State -IncludeSecrets $false) }
                Send-HttpResponse -Stream $stream -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes((ConvertTo-JsonLarge -InputObject @{ ok = $true; users = $uList }))) -IsHttps $isHttpsOrigin
            } elseif ($method -eq "POST") {
                $upIn = $null; try { $upIn = ConvertFrom-JsonLarge -JsonText $bodyStr } catch {}
                if (-not $upIn) {
                    Send-HttpResponse -Stream $stream -StatusCode 400 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Invalid JSON."}')) -IsHttps $isHttpsOrigin
                } elseif ($sessionUserId -and $upIn["id"] -eq $sessionUserId -and ($upIn.ContainsKey("enabled") -and (-not [bool]$upIn["enabled"]))) {
                    Send-HttpResponse -Stream $stream -StatusCode 400 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"You cannot disable your own active account."}')) -IsHttps $isHttpsOrigin
                } else {
                    $svU = Save-UserAccount -State $State -UserObj $upIn
                    Write-AgentAuditLog -State $State -RemoteIp $rateLimitIp -Action "USER_SAVE" -Target $(if ($upIn["username"]) { [string]$upIn["username"] } else { "" }) -Ok ([bool]$svU.ok)
                    Send-HttpResponse -Stream $stream -StatusCode $(if ($svU.ok) { 200 } else { 400 }) -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes((ConvertTo-JsonLarge -InputObject $svU))) -IsHttps $isHttpsOrigin
                }
            } elseif ($method -eq "DELETE") {
                $uidDel = Get-QueryParamValue -QueryString $queryStr -Key "id"
                $rmU = Remove-UserAccount -State $State -UserId $uidDel -CallerUserId $sessionUserId
                Write-AgentAuditLog -State $State -RemoteIp $rateLimitIp -Action "USER_DELETE" -Target $uidDel -Ok ([bool]$rmU.ok)
                Send-HttpResponse -Stream $stream -StatusCode $(if ($rmU.ok) { 200 } else { 400 }) -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes(($rmU | ConvertTo-Json -Compress))) -IsHttps $isHttpsOrigin
            } else {
                Send-HttpResponse -Stream $stream -StatusCode 405 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Method not allowed."}')) -IsHttps $isHttpsOrigin
            }
        }
        elseif ($path -eq "/api/auth/change-password") {
            if ($method -ne "POST") {
                Send-HttpResponse -Stream $stream -StatusCode 405 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Method not allowed."}')) -IsHttps $isHttpsOrigin
            } elseif (-not $sessionUserId) {
                Send-HttpResponse -Stream $stream -StatusCode 400 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Only team accounts change passwords here. Use Admin PIN settings for PIN login."}')) -IsHttps $isHttpsOrigin
            } else {
                $cpIn = $null; try { $cpIn = ConvertFrom-JsonLarge -JsonText $bodyStr } catch {}
                $resCp = Update-UserOwnPassword -State $State -UserId $sessionUserId -CurrentPassword ([string]$cpIn["currentPassword"]) -NewPassword ([string]$cpIn["newPassword"])
                Send-HttpResponse -Stream $stream -StatusCode $(if ($resCp.ok) { 200 } else { 400 }) -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes(($resCp | ConvertTo-Json -Compress))) -IsHttps $isHttpsOrigin
            }
        }
        elseif ($path -eq "/api/prompts/restore") {
            if ($method -ne "POST") {
                Send-HttpResponse -Stream $stream -StatusCode 405 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Method not allowed."}')) -IsHttps $isHttpsOrigin
            } elseif (-not $isAdmin) {
                Send-HttpResponse -Stream $stream -StatusCode 403 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Admin access required."}')) -IsHttps $isHttpsOrigin
            } else {
                $curList = New-Object System.Collections.ArrayList
                $seenSl = New-Object System.Collections.Generic.HashSet[string]([StringComparer]::OrdinalIgnoreCase)
                foreach ($ep in @(Get-PromptLibrary -State $State)) {
                    [void]$curList.Add($ep); [void]$seenSl.Add([string]$ep["slash"])
                }
                foreach ($sp in @(Get-StarterPrompts)) {
                    if ($seenSl.Add([string]$sp["slash"])) { [void]$curList.Add($sp) }
                }
                $svR = Save-PromptLibrary -State $State -Prompts @($curList.ToArray())
                Send-HttpResponse -Stream $stream -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes((ConvertTo-JsonLarge -InputObject $svR))) -IsHttps $isHttpsOrigin
            }
        }
        elseif ($path -eq "/api/prompts") {
            if ($method -eq "GET") {
                $prList = [object[]]@(Get-PromptLibrary -State $State)
                Send-HttpResponse -Stream $stream -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes((ConvertTo-JsonLarge -InputObject @{ ok = $true; prompts = $prList }))) -IsHttps $isHttpsOrigin
            } elseif ($method -eq "POST") {
                if (-not $isAdmin) {
                    Send-HttpResponse -Stream $stream -StatusCode 403 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Admin access required."}')) -IsHttps $isHttpsOrigin
                } else {
                    $prIn = $null; try { $prIn = ConvertFrom-JsonLarge -JsonText $bodyStr } catch {}
                    $arrIn = if ($prIn -is [System.Collections.IDictionary] -and $prIn.ContainsKey("prompts")) { @($prIn["prompts"]) } elseif ($prIn -is [System.Collections.IDictionary] -and $prIn.ContainsKey("slash")) {
                        $curPr = New-Object System.Collections.ArrayList
                        $replaced = $false
                        foreach ($exPr in @(Get-PromptLibrary -State $State)) {
                            if (($prIn["id"] -and $exPr["id"] -eq $prIn["id"]) -or ($exPr["slash"] -ieq $prIn["slash"])) { [void]$curPr.Add($prIn); $replaced = $true }
                            else { [void]$curPr.Add($exPr) }
                        }
                        if (-not $replaced) { [void]$curPr.Add($prIn) }
                        @($curPr.ToArray())
                    } else { $null }
                    if ($null -eq $arrIn) {
                        Send-HttpResponse -Stream $stream -StatusCode 400 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Invalid prompts payload."}')) -IsHttps $isHttpsOrigin
                    } else {
                        $svPr = Save-PromptLibrary -State $State -Prompts $arrIn
                        Send-HttpResponse -Stream $stream -StatusCode $(if ($svPr.ok) { 200 } else { 400 }) -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes((ConvertTo-JsonLarge -InputObject $svPr))) -IsHttps $isHttpsOrigin
                    }
                }
            } elseif ($method -eq "DELETE") {
                if (-not $isAdmin) {
                    Send-HttpResponse -Stream $stream -StatusCode 403 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Admin access required."}')) -IsHttps $isHttpsOrigin
                } else {
                    $delId = Get-QueryParamValue -QueryString $queryStr -Key "id"
                    $keptPr = New-Object System.Collections.ArrayList
                    foreach ($prItem in @(Get-PromptLibrary -State $State)) {
                        if ($prItem -is [System.Collections.IDictionary] -and [string]$prItem["id"] -ne $delId) { [void]$keptPr.Add($prItem) }
                    }
                    $svPr = Save-PromptLibrary -State $State -Prompts @($keptPr.ToArray())
                    Send-HttpResponse -Stream $stream -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes((ConvertTo-JsonLarge -InputObject $svPr))) -IsHttps $isHttpsOrigin
                }
            } else {
                Send-HttpResponse -Stream $stream -StatusCode 405 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Method not allowed."}')) -IsHttps $isHttpsOrigin
            }
        }
        elseif ($path -eq "/api/chats/search") {
            if (-not $canUseChats) {
                Send-HttpResponse -Stream $stream -StatusCode 403 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Sign in with an Admin or Member account to search saved chats."}')) -IsHttps $isHttpsOrigin
            } else {
                $qSearch = (Get-QueryParamValue -QueryString $queryStr -Key "q").Trim().ToLowerInvariant()
                $hits = New-Object System.Collections.ArrayList
                if ($qSearch.Length -ge 2) {
                    foreach ($c in @(Get-AllChatsLocked -State $State -ChatsDirOverride $userChatsDir)) {
                        $tLow = ([string]$c["title"]).ToLowerInvariant()
                        $matched = $tLow.Contains($qSearch)
                        $snippet = ""
                        foreach ($m in @($c["messages"])) {
                            $mTxt = if ($m["displayText"]) { [string]$m["displayText"] } else { [string]$m["content"] }
                            $idxHit = $mTxt.ToLowerInvariant().IndexOf($qSearch)
                            if ($idxHit -ge 0) {
                                $matched = $true
                                $s0 = [Math]::Max(0, $idxHit - 36)
                                $sLen = [Math]::Min(120, $mTxt.Length - $s0)
                                $snippet = ($mTxt.Substring($s0, $sLen) -replace '\s+', ' ').Trim()
                                if ($s0 -gt 0) { $snippet = "…" + $snippet }
                                if (($s0 + $sLen) -lt $mTxt.Length) { $snippet = $snippet + "…" }
                                break
                            }
                        }
                        if ($matched) {
                            [void]$hits.Add(@{ id = [string]$c["id"]; title = [string]$c["title"]; updatedTs = $c["updatedTs"]; snippet = $snippet })
                            if ($hits.Count -ge 30) { break }
                        }
                    }
                }
                Send-HttpResponse -Stream $stream -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes((ConvertTo-JsonLarge -InputObject @{ ok = $true; results = @($hits.ToArray()) }))) -IsHttps $isHttpsOrigin
            }
        }
        elseif ($path -eq "/api/chat-stream") {
            if ($method -ne "POST") {
                Send-HttpResponse -Stream $stream -StatusCode 405 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Method not allowed."}')) -IsHttps $isHttpsOrigin
                break
            }
            $rl = Test-RateLimit -State $State -BucketName "chat" -Key $rateLimitIp -Limit 30 -WindowSec 60
            if ($rl -gt 0) {
                Send-HttpResponse -Stream $stream -StatusCode 429 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes((@{ ok = $false; error = "Too many requests. Retry in ${rl}s." } | ConvertTo-Json -Compress))) -IsHttps $isHttpsOrigin
                break
            }
            $reqPre = $null
            try { $reqPre = ConvertFrom-JsonLarge -JsonText $bodyStr } catch {}
            $reqModelPre = if ($reqPre -and $reqPre.model) { [string]$reqPre.model } else { "" }
            if ($reqPre -and $reqPre.messages -and @($reqPre.messages).Count -gt 0 -and $canUseChats -and (Get-Command Get-MemoryPromptBlock -ErrorAction SilentlyContinue)) {
                try {
                    $memScopeCS = if ($isAdmin -or (-not $sessionUserId)) { "local" } else { "user:$sessionUserId" }
                    $isArenaCS = [bool]($reqPre.ContainsKey("isArena") -and $reqPre["isArena"])
                    if (-not $isArenaCS) {
                        $lastUserMsg = ""
                        $msArr = @($reqPre.messages)
                        for ($mi = $msArr.Count - 1; $mi -ge 0; $mi--) {
                            if ($msArr[$mi] -is [System.Collections.IDictionary] -and $msArr[$mi]["role"] -eq "user" -and $msArr[$mi]["content"]) {
                                $lastUserMsg = [string]$msArr[$mi]["content"]; break
                            }
                        }
                        if ($lastUserMsg) { [void](Invoke-AutoCaptureUserMemories -State $State -OwnerScope $memScopeCS -UserText $lastUserMsg) }
                    }
                    $memBlkCS = Get-MemoryPromptBlock -State $State -OwnerScope $memScopeCS
                    if ($memBlkCS) {
                        $newMsgsCS = New-Object System.Collections.ArrayList
                        $injectedCS = $false
                        foreach ($mItem in @($reqPre.messages)) {
                            if ((-not $injectedCS) -and $mItem -is [System.Collections.IDictionary] -and $mItem["role"] -eq "system") {
                                $mClone = @{}
                                foreach ($mk in $mItem.Keys) { $mClone[[string]$mk] = $mItem[$mk] }
                                $mClone["content"] = ([string]$mClone["content"]).TrimEnd() + "`n`n" + $memBlkCS
                                [void]$newMsgsCS.Add($mClone)
                                $injectedCS = $true
                            } else {
                                [void]$newMsgsCS.Add($mItem)
                            }
                        }
                        if (-not $injectedCS) {
                            $newMsgsCS.Insert(0, @{ role = "system"; content = $memBlkCS })
                        }
                        $reqPre["messages"] = [object[]]@($newMsgsCS.ToArray())
                        $bodyStr = ConvertTo-JsonLarge -InputObject $reqPre
                    }
                } catch {}
            }
            if (-not $reqPre) {
                Send-HttpResponse -Stream $stream -StatusCode 400 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Invalid JSON."}')) -IsHttps $isHttpsOrigin
            } elseif ([string]::IsNullOrWhiteSpace($reqModelPre) -or -not $reqPre.messages -or @($reqPre.messages).Count -eq 0) {
                Send-HttpResponse -Stream $stream -StatusCode 400 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Missing model or messages."}')) -IsHttps $isHttpsOrigin
            } elseif ($reqModelPre -match '^provider:([^:]+):(.+)$') {
                $pIdReq = $Matches[1]; $pModelReq = $Matches[2]
                if ((-not $effAllowCloud) -and (Test-IsBillableCloudModelId -ModelId $reqModelPre)) {
                    Send-HttpResponse -Stream $stream -StatusCode 403 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"guestBlocked":true,"error":"Cloud API models are disabled for this account."}')) -IsHttps $isHttpsOrigin
                } else {
                    $provObj = Get-ProviderById -State $State -ProviderId $pIdReq -MaskSecrets $false
                    if (-not $provObj -or -not $provObj.enabled) {
                        Send-HttpResponse -Stream $stream -StatusCode 400 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Cloud provider not found or disabled."}')) -IsHttps $isHttpsOrigin
                    } else {
                        $ownScope = if ($isAdmin) { "admin" } else { "guest" }
                        Invoke-CloudChatStream -State $State -ClientStream $stream -RequestBodyJson $bodyStr -Provider $provObj -ModelId $pModelReq -AllowAgent $effAllowAgent -OwnerScope $ownScope
                    }
                }
            } elseif ((-not $effAllowUncensored) -and ($reqModelPre -match 'uncensored|abliterated')) {
                Send-HttpResponse -Stream $stream -StatusCode 403 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"guestBlocked":true,"error":"Uncensored models are disabled for this account."}')) -IsHttps $isHttpsOrigin
            } else {
                Invoke-OllamaChatStreamWithLoopBreaker -State $State -Client $Client -ClientStream $stream -RequestBodyJson $bodyStr -MaxThinkTokens 1200 -AllowAgent $effAllowAgent -AllowUncensored $effAllowUncensored
            }
        }
        elseif ($path -eq "/api/chat") {
            if (-not $canUseChats) {
                Send-HttpResponse -Stream $stream -StatusCode 403 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"guestBlocked":true,"error":"Guests store chats locally in their browser."}')) -IsHttps $isHttpsOrigin
            } elseif ($method -eq "GET") {
                $cid = if ($queryStr -match "id=([^&]+)") { [uri]::UnescapeDataString($Matches[1]) } else { "" }
                $foundChat = if ($cid) { @(Get-AllChatsLocked -State $State -ChatsDirOverride $userChatsDir) | Where-Object { $_["id"] -eq $cid } | Select-Object -First 1 } else { $null }
                if ($foundChat) {
                    Send-HttpResponse -Stream $stream -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes((ConvertTo-JsonLarge -InputObject $foundChat))) -IsHttps $isHttpsOrigin
                } else {
                    Send-HttpResponse -Stream $stream -StatusCode 404 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Chat not found."}')) -IsHttps $isHttpsOrigin
                }
            } elseif ($method -eq "POST") {
                $chatObj = $null
                try { $chatObj = ConvertFrom-JsonLarge -JsonText $bodyStr } catch {}
                if ($chatObj -and $chatObj.id) {
                    $saved = Save-SingleChatLocked -State $State -ChatObj $chatObj -ChatsDirOverride $userChatsDir
                    $okTxt = if ($saved) { '{"ok":true}' } else { '{"ok":false}' }
                    Send-HttpResponse -Stream $stream -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes($okTxt)) -IsHttps $isHttpsOrigin
                } else {
                    Send-HttpResponse -Stream $stream -StatusCode 400 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Missing chat id."}')) -IsHttps $isHttpsOrigin
                }
            } elseif ($method -eq "DELETE") {
                $cid = ""
                if ($queryStr -match "id=([^&]+)") { $cid = [uri]::UnescapeDataString($Matches[1]) }
                if ($cid) {
                    [void](Remove-SingleChatLocked -State $State -ChatId $cid -ChatsDirOverride $userChatsDir)
                    Send-HttpResponse -Stream $stream -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":true}')) -IsHttps $isHttpsOrigin
                } else {
                    Send-HttpResponse -Stream $stream -StatusCode 400 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Missing id query parameter."}')) -IsHttps $isHttpsOrigin
                }
            } else {
                Send-HttpResponse -Stream $stream -StatusCode 405 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Method not allowed."}')) -IsHttps $isHttpsOrigin
            }
        }
        elseif ($path -eq "/api/chats") {
            if (-not $canUseChats) {
                Send-HttpResponse -Stream $stream -StatusCode 403 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"guestBlocked":true,"error":"Guests cannot access Admin chats."}')) -IsHttps $isHttpsOrigin
            } elseif ($method -eq "GET") {
                $chatsArr = @(Get-AllChatsLocked -State $State -ChatsDirOverride $userChatsDir)
                if ($queryStr -match '(?:^|&)meta=1(?:&|$)') {
                    $metaArr = @($chatsArr | ForEach-Object {
                        @{ id = [string]$_["id"]; title = [string]$_["title"]; model = [string]$_["model"]; pinned = [bool]$_["pinned"]; workDir = [string]$_["workDir"]; workspaceId = [string]$_["workspaceId"]; lockToWorkDir = [bool]$_["lockToWorkDir"]; updatedAt = [string]$_["updatedAt"]; updatedTs = $_["updatedTs"]; messageCount = $(if ($_["messages"]) { @($_["messages"]).Count } else { 0 }) }
                    })
                    $json = if ($metaArr.Count -eq 0) { "[]" } else { ConvertTo-JsonLarge -InputObject $metaArr }
                } else {
                    $json = if ($chatsArr.Count -eq 0) { "[]" } else { ConvertTo-JsonLarge -InputObject $chatsArr }
                }
                Send-HttpResponse -Stream $stream -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes($json)) -IsHttps $isHttpsOrigin
            } elseif ($method -eq "POST") {
                if ([string]::IsNullOrWhiteSpace($bodyStr) -or -not $bodyStr.Trim().StartsWith("[")) {
                    Send-HttpResponse -Stream $stream -StatusCode 400 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"JSON array expected."}')) -IsHttps $isHttpsOrigin
                } else {
                    try {
                        $inc = ConvertFrom-JsonLarge -JsonText $bodyStr
                        $incArr = @(Get-FlatChatsList -Node $inc)
                        [void](Merge-BulkChatsLocked -State $State -IncomingChats $incArr -ChatsDirOverride $userChatsDir)
                        Send-HttpResponse -Stream $stream -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":true}')) -IsHttps $isHttpsOrigin
                    } catch {
                        Send-HttpResponse -Stream $stream -StatusCode 400 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Invalid JSON."}')) -IsHttps $isHttpsOrigin
                    }
                }
            } elseif ($method -eq "DELETE") {
                [System.Threading.Monitor]::Enter($State.ChatsLock)
                try { Write-ChatsFileAtomic -State $State -ChatsArray @() -ChatsDirOverride $userChatsDir } finally { [System.Threading.Monitor]::Exit($State.ChatsLock) }
                if ($isAdmin -and $State.AgentNotesDir -and (Test-Path -LiteralPath $State.AgentNotesDir)) {
                    Get-ChildItem -LiteralPath $State.AgentNotesDir -Filter "*.md" -File -ErrorAction SilentlyContinue | Remove-Item -Force -ErrorAction SilentlyContinue
                }
                Write-AgentAuditLog -State $State -RemoteIp $rateLimitIp -Action "CLEAR_ALL_CHATS" -Target $(if ($sessionUsername) { "user=$sessionUsername" } else { "All conversations deleted" }) -Ok $true
                Send-HttpResponse -Stream $stream -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":true}')) -IsHttps $isHttpsOrigin
            } else {
                Send-HttpResponse -Stream $stream -StatusCode 405 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Method not allowed."}')) -IsHttps $isHttpsOrigin
            }
        }
        elseif ($path.StartsWith("/api/")) {
            Send-HttpResponse -Stream $stream -StatusCode 404 -ContentType "application/json; charset=utf-8" -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"API endpoint not found."}')) -IsHttps $isHttpsOrigin
        }
        else {
            $htmlBytes = Get-CachedAssetBytes -State $State -FilePath $State.HtmlPath
            if (-not $htmlBytes) { $htmlBytes = [System.IO.File]::ReadAllBytes($State.HtmlPath) }
            Send-HttpResponse -Stream $stream -ContentType "text/html; charset=utf-8" -BodyBytes $htmlBytes -CacheControl "public, max-age=0, must-revalidate" -AcceptGzip $acceptGzip -IfNoneMatch $ifNoneMatch -IsHttps $isHttpsOrigin
        }
        if (-not $global:_connKeepAlive -or $State.ShutdownRequested) { break }
        }
    } catch {
        # Client disconnect or unexpected socket error — cleaned up in finally
    } finally {
        $global:_connKeepAlive = $false
        $global:_connHeadOnly = $false
        if ($sslStream) { try { $sslStream.Dispose() } catch {} }
        if ($Client) { try { $Client.Close() } catch {} }
    }
}
