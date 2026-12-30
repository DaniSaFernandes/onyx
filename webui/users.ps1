# Onyx — Multi-User Team Accounts & RBAC Module
# Uses salted PBKDF2-SHA256 (100,000 iterations) with NTFS ACL protection

function global:New-UserPasswordHash {
    param([string]$Password)
    $salt = New-Object byte[] 16
    $rng = [System.Security.Cryptography.RNGCryptoServiceProvider]::new()
    try { $rng.GetBytes($salt) } finally { $rng.Dispose() }
    $pbkdf2 = New-Object System.Security.Cryptography.Rfc2898DeriveBytes($Password, $salt, 100000, [System.Security.Cryptography.HashAlgorithmName]::SHA256)
    try { $hash = $pbkdf2.GetBytes(32) } finally { $pbkdf2.Dispose() }
    return @{
        salt = [Convert]::ToBase64String($salt)
        hash = [Convert]::ToBase64String($hash)
    }
}

function global:Test-UserPasswordHash {
    param([string]$Password, [string]$SaltB64, [string]$HashB64)
    if ([string]::IsNullOrEmpty($Password) -or [string]::IsNullOrEmpty($SaltB64) -or [string]::IsNullOrEmpty($HashB64)) { return $false }
    try {
        $salt = [Convert]::FromBase64String($SaltB64)
        $pbkdf2 = New-Object System.Security.Cryptography.Rfc2898DeriveBytes($Password, $salt, 100000, [System.Security.Cryptography.HashAlgorithmName]::SHA256)
        try { $computed = [Convert]::ToBase64String($pbkdf2.GetBytes(32)) } finally { $pbkdf2.Dispose() }
        if (Get-Command Test-SecretEqual -ErrorAction SilentlyContinue) {
            return Test-SecretEqual -A $computed -B $HashB64
        }
        return ($computed -ceq $HashB64)
    } catch {
        return $false
    }
}

function global:Get-DefaultPermissionsForRole {
    param([string]$Role = "member")
    if ($Role -eq "admin") {
        return @{ allowWebSearch = $true; allowUncensored = $true; allowCloudModels = $true; allowAgent = $true; allowedWorkspaces = @("*") }
    }
    if ($Role -eq "guest") {
        return @{ allowWebSearch = $false; allowUncensored = $false; allowCloudModels = $false; allowAgent = $false; allowedWorkspaces = @() }
    }
    return @{ allowWebSearch = $true; allowUncensored = $false; allowCloudModels = $false; allowAgent = $false; allowedWorkspaces = @() }
}

function global:Get-UsersConfig {
    param($State, [bool]$IncludeSecrets = $false)
    if (-not $State -or -not $State.UsersFile -or -not (Test-Path -LiteralPath $State.UsersFile)) { return @() }
    $lk = if ($State.UsersLock) { $State.UsersLock } else { $State.AuthLock }
    [System.Threading.Monitor]::Enter($lk)
    try {
        $raw = ([System.IO.File]::ReadAllText($State.UsersFile, [System.Text.Encoding]::UTF8) -replace "^\uFEFF", "").Trim()
        if (-not $raw -or -not $raw.StartsWith("[")) { return @() }
        $parsed = ConvertFrom-JsonLarge -JsonText $raw
        $out = New-Object System.Collections.ArrayList
        $flatItems = New-Object System.Collections.ArrayList
        foreach ($pi in @($parsed)) {
            if ($pi -is [System.Collections.IDictionary]) { [void]$flatItems.Add($pi) }
            elseif ($pi -is [System.Collections.IEnumerable] -and -not ($pi -is [string])) {
                foreach ($sub in $pi) { if ($sub -is [System.Collections.IDictionary]) { [void]$flatItems.Add($sub) } }
            }
        }
        foreach ($u in $flatItems) {
            if (-not ($u -is [System.Collections.IDictionary])) { continue }
            $role = if ($u["role"] -in @("admin", "member", "guest")) { [string]$u["role"] } else { "member" }
            $defP = Get-DefaultPermissionsForRole -Role $role
            $inP = if ($u["permissions"] -is [System.Collections.IDictionary]) { $u["permissions"] } else { @{} }
            $wsListU = New-Object System.Collections.ArrayList
            if ($inP.ContainsKey("allowedWorkspaces") -and $inP["allowedWorkspaces"]) {
                foreach ($wi in @($inP["allowedWorkspaces"])) { $wsS = ([string]$wi).Trim(); if ($wsS) { [void]$wsListU.Add($wsS) } }
            } else {
                foreach ($wi in @($defP.allowedWorkspaces)) { $wsS = ([string]$wi).Trim(); if ($wsS) { [void]$wsListU.Add($wsS) } }
            }
            $perms = @{
                allowWebSearch = if ($inP.ContainsKey("allowWebSearch")) { [bool]$inP["allowWebSearch"] } else { [bool]$defP.allowWebSearch }
                allowUncensored = if ($inP.ContainsKey("allowUncensored")) { [bool]$inP["allowUncensored"] } else { [bool]$defP.allowUncensored }
                allowCloudModels = if ($inP.ContainsKey("allowCloudModels")) { [bool]$inP["allowCloudModels"] } else { [bool]$defP.allowCloudModels }
                allowAgent = if ($role -eq "admin") { $true } elseif ($inP.ContainsKey("allowAgent")) { [bool]$inP["allowAgent"] } else { $false }
                allowedWorkspaces = [object[]]@($wsListU.ToArray())
            }
            $rec = @{
                id = [string]$u["id"]
                username = [string]$u["username"]
                displayName = if ($u["displayName"]) { [string]$u["displayName"] } else { [string]$u["username"] }
                role = $role
                enabled = if ($u.ContainsKey("enabled")) { [bool]$u["enabled"] } else { $true }
                permissions = $perms
                createdUtc = [string]$u["createdUtc"]
            }
            if ($IncludeSecrets) {
                $rec.salt = [string]$u["salt"]
                $rec.hash = [string]$u["hash"]
            }
            [void]$out.Add($rec)
        }
        return @($out.ToArray())
    } catch {
        return @()
    } finally {
        [System.Threading.Monitor]::Exit($lk)
    }
}

function global:Save-UsersRawLocked {
    param($State, [array]$Users)
    $json = if (-not $Users -or $Users.Count -eq 0) { "[]" } else { ConvertTo-JsonLarge -InputObject @($Users) }
    $tmp = "$($State.UsersFile).tmp.$([System.Threading.Thread]::CurrentThread.ManagedThreadId)"
    [System.IO.File]::WriteAllText($tmp, $json, (New-Object System.Text.UTF8Encoding($false)))
    Move-Item -Path $tmp -Destination $State.UsersFile -Force
    try {
        $acl = New-Object System.Security.AccessControl.FileSecurity
        $acl.SetAccessRuleProtection($true, $false)
        $me = [System.Security.Principal.WindowsIdentity]::GetCurrent().User
        $sysSid = New-Object System.Security.Principal.SecurityIdentifier([System.Security.Principal.WellKnownSidType]::LocalSystemSid, $null)
        $acl.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule($me, "FullControl", "Allow")))
        $acl.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule($sysSid, "FullControl", "Allow")))
        [System.IO.File]::SetAccessControl($State.UsersFile, $acl)
    } catch {}
}

function global:Save-UserAccount {
    param($State, $UserObj)
    if (-not $State -or -not $State.UsersFile) { return @{ ok = $false; error = "Users storage unavailable." } }
    $username = if ($UserObj["username"]) { ([string]$UserObj["username"]).Trim() } else { "" }
    if ($username -notmatch '^[a-zA-Z0-9._-]{2,32}$') {
        return @{ ok = $false; error = "Username must be 2-32 characters (letters, numbers, '.', '_', '-')." }
    }
    $role = if ($UserObj["role"] -in @("admin", "member", "guest")) { [string]$UserObj["role"] } else { "member" }
    $display = if ($UserObj["displayName"]) { ([string]$UserObj["displayName"]).Trim() } else { $username }
    if ($display.Length -gt 48) { $display = $display.Substring(0, 48) }
    $password = if ($UserObj.ContainsKey("password") -and $null -ne $UserObj["password"]) { ([string]$UserObj["password"]).Trim() } else { "" }
    $enabled = if ($UserObj.ContainsKey("enabled")) { [bool]$UserObj["enabled"] } else { $true }
    $inId = if ($UserObj["id"]) { ([string]$UserObj["id"]).Trim() } else { "" }

    $lk = if ($State.UsersLock) { $State.UsersLock } else { $State.AuthLock }
    [System.Threading.Monitor]::Enter($lk)
    try {
        $all = New-Object System.Collections.ArrayList
        $existing = $null
        foreach ($u in @(Get-UsersConfig -State $State -IncludeSecrets $true)) {
            if ($inId -and $u.id -eq $inId) { $existing = $u }
            elseif ((-not $inId) -and ($u.username -ieq $username)) {
                return @{ ok = $false; error = "Username '$username' already exists." }
            } else {
                if ($inId -and $u.id -ne $inId -and ($u.username -ieq $username)) {
                    return @{ ok = $false; error = "Username '$username' is already used by another account." }
                }
                [void]$all.Add($u)
            }
        }
        if (-not $existing -and $password.Length -lt 4) {
            return @{ ok = $false; error = "Password/PIN must be at least 4 characters." }
        }
        if ($existing -and $password -and $password.Length -lt 4) {
            return @{ ok = $false; error = "New password/PIN must be at least 4 characters." }
        }
        $creds = if ($password) { New-UserPasswordHash -Password $password } else { @{ salt = $existing.salt; hash = $existing.hash } }
        $defP = Get-DefaultPermissionsForRole -Role $role
        $inP = if ($UserObj["permissions"] -is [System.Collections.IDictionary]) { $UserObj["permissions"] } else { @{} }
        $wsListS = New-Object System.Collections.ArrayList
        if ($inP.ContainsKey("allowedWorkspaces") -and $inP["allowedWorkspaces"]) {
            foreach ($wi in @($inP["allowedWorkspaces"])) { $wsS = ([string]$wi).Trim(); if ($wsS) { [void]$wsListS.Add($wsS) } }
        }
        $perms = @{
            allowWebSearch = if ($inP.ContainsKey("allowWebSearch")) { [bool]$inP["allowWebSearch"] } else { [bool]$defP.allowWebSearch }
            allowUncensored = if ($inP.ContainsKey("allowUncensored")) { [bool]$inP["allowUncensored"] } else { [bool]$defP.allowUncensored }
            allowCloudModels = if ($inP.ContainsKey("allowCloudModels")) { [bool]$inP["allowCloudModels"] } else { [bool]$defP.allowCloudModels }
            allowAgent = if ($role -eq "admin") { $true } elseif ($inP.ContainsKey("allowAgent")) { [bool]$inP["allowAgent"] } else { $false }
            allowedWorkspaces = [object[]]@($wsListS.ToArray())
        }
        $finalId = if ($existing) { $existing.id } else { "usr_" + [guid]::NewGuid().ToString("N").Substring(0, 10) }
        $newRec = @{
            id = $finalId
            username = $username
            displayName = $display
            role = $role
            enabled = $enabled
            permissions = $perms
            salt = $creds.salt
            hash = $creds.hash
            createdUtc = if ($existing -and $existing.createdUtc) { $existing.createdUtc } else { [DateTime]::UtcNow.ToString("o") }
        }
        [void]$all.Add($newRec)
        Save-UsersRawLocked -State $State -Users @($all.ToArray())
        if (-not $enabled) { Revoke-UserSessions -State $State -UserId $finalId }
        return @{ ok = $true; user = @{ id = $finalId; username = $username; displayName = $display; role = $role; enabled = $enabled; permissions = $perms; createdUtc = $newRec.createdUtc } }
    } finally {
        [System.Threading.Monitor]::Exit($lk)
    }
}

function global:Revoke-UserSessions {
    param($State, [string]$UserId)
    if ([string]::IsNullOrWhiteSpace($UserId)) { return }
    [System.Threading.Monitor]::Enter($State.AuthLock)
    try {
        $toRemove = @()
        foreach ($k in $State.Sessions.Keys) {
            if ($State.Sessions[$k].UserId -eq $UserId) { $toRemove += $k }
        }
        foreach ($k in $toRemove) { $State.Sessions.Remove($k) | Out-Null }
        if (Get-Command Save-SessionsLockedInternal -ErrorAction SilentlyContinue) {
            Save-SessionsLockedInternal -State $State
        }
    } finally {
        [System.Threading.Monitor]::Exit($State.AuthLock)
    }
}

function global:Remove-UserAccount {
    param($State, [string]$UserId, [string]$CallerUserId = "")
    if ([string]::IsNullOrWhiteSpace($UserId)) { return @{ ok = $false; error = "Missing user id." } }
    if ($CallerUserId -and $CallerUserId -eq $UserId) {
        return @{ ok = $false; error = "You cannot delete your own active account." }
    }
    $lk = if ($State.UsersLock) { $State.UsersLock } else { $State.AuthLock }
    [System.Threading.Monitor]::Enter($lk)
    try {
        $all = @(Get-UsersConfig -State $State -IncludeSecrets $true)
        $kept = @($all | Where-Object { $_.id -ne $UserId })
        if ($kept.Count -eq $all.Count) { return @{ ok = $false; error = "User not found." } }
        Save-UsersRawLocked -State $State -Users $kept
        Revoke-UserSessions -State $State -UserId $UserId
        return @{ ok = $true }
    } finally {
        [System.Threading.Monitor]::Exit($lk)
    }
}

function global:Update-UserOwnPassword {
    param($State, [string]$UserId, [string]$CurrentPassword, [string]$NewPassword)
    if ([string]::IsNullOrWhiteSpace($UserId)) { return @{ ok = $false; error = "Not signed in as a team account." } }
    if ([string]::IsNullOrWhiteSpace($NewPassword) -or $NewPassword.Trim().Length -lt 4) {
        return @{ ok = $false; error = "New password must be at least 4 characters." }
    }
    $lk = if ($State.UsersLock) { $State.UsersLock } else { $State.AuthLock }
    [System.Threading.Monitor]::Enter($lk)
    try {
        $all = @(Get-UsersConfig -State $State -IncludeSecrets $true)
        $target = $null
        foreach ($u in $all) { if ($u.id -eq $UserId) { $target = $u; break } }
        if (-not $target) { return @{ ok = $false; error = "Account not found." } }
        if (-not (Test-UserPasswordHash -Password $CurrentPassword -SaltB64 $target.salt -HashB64 $target.hash)) {
            return @{ ok = $false; error = "Current password is incorrect." }
        }
        $creds = New-UserPasswordHash -Password $NewPassword.Trim()
        $target.salt = $creds.salt
        $target.hash = $creds.hash
        Save-UsersRawLocked -State $State -Users $all
        return @{ ok = $true }
    } finally {
        [System.Threading.Monitor]::Exit($lk)
    }
}

function global:Test-UserCredentials {
    param($State, [string]$Username, [string]$Secret)
    if ([string]::IsNullOrWhiteSpace($Username) -or [string]::IsNullOrEmpty($Secret)) { return $null }
    $want = $Username.Trim()
    foreach ($u in @(Get-UsersConfig -State $State -IncludeSecrets $true)) {
        if ($u.enabled -and ($u.username -ieq $want)) {
            if (Test-UserPasswordHash -Password $Secret -SaltB64 $u.salt -HashB64 $u.hash) {
                return @{
                    id = $u.id
                    username = $u.username
                    displayName = $u.displayName
                    role = $u.role
                    permissions = $u.permissions
                }
            }
            return $null
        }
    }
    return $null
}

function global:Get-UserChatsDir {
    param($State, [string]$UserId = "")
    if ([string]::IsNullOrWhiteSpace($UserId)) { return $State.ChatsDir }
    $safe = ($UserId -replace '[^a-zA-Z0-9_-]', '')
    if (-not $safe) { return $State.ChatsDir }
    $root = if ($State.UsersChatsDir) { $State.UsersChatsDir } else { Join-Path $State.DataDir "users_chats" }
    $dir = Join-Path $root $safe
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    return $dir
}
