# Onyx — Multi-Provider Cloud & Remote OpenAI/Anthropic Proxy Module
# Pure PowerShell 5.1 + .NET Framework 4.8 (zero external dependencies)

function global:Get-ProviderPresets {
    return @(
        @{ id = "openai";     name = "OpenAI";                   kind = "openai";    baseUrl = "https://api.openai.com/v1";                                      placeholderKey = "sk-...";      defaultModels = @("gpt-4o-mini", "gpt-4o", "gpt-4.1", "o3-mini") },
        @{ id = "anthropic";  name = "Anthropic (Claude)";       kind = "anthropic"; baseUrl = "https://api.anthropic.com/v1";                                   placeholderKey = "sk-ant-...";  defaultModels = @("claude-sonnet-4-20250514", "claude-3-7-sonnet-20250219", "claude-3-5-haiku-20241022") },
        @{ id = "openrouter"; name = "OpenRouter";               kind = "openai";    baseUrl = "https://openrouter.ai/api/v1";                                   placeholderKey = "sk-or-...";   defaultModels = @("anthropic/claude-sonnet-4", "openai/gpt-4o-mini", "google/gemini-2.5-flash", "deepseek/deepseek-chat") },
        @{ id = "groq";       name = "Groq";                     kind = "openai";    baseUrl = "https://api.groq.com/openai/v1";                                 placeholderKey = "gsk_...";     defaultModels = @("llama-3.3-70b-versatile", "qwen/qwen3-32b", "meta-llama/llama-4-scout-17b-16e-instruct") },
        @{ id = "deepseek";   name = "DeepSeek";                 kind = "openai";    baseUrl = "https://api.deepseek.com/v1";                                    placeholderKey = "sk-...";      defaultModels = @("deepseek-chat", "deepseek-reasoner") },
        @{ id = "gemini";     name = "Google Gemini";            kind = "openai";    baseUrl = "https://generativelanguage.googleapis.com/v1beta/openai";        placeholderKey = "AIza...";     defaultModels = @("gemini-2.5-flash", "gemini-2.5-pro", "gemini-2.0-flash") },
        @{ id = "custom";     name = "Custom OpenAI-Compatible"; kind = "openai";    baseUrl = "http://127.0.0.1:1234/v1";                                       placeholderKey = "(optional)";  defaultModels = @() }
    )
}

function global:Test-ProviderBaseUrl {
    param([string]$Url)
    if ([string]::IsNullOrWhiteSpace($Url)) { return $false }
    $uStr = $Url.Trim()
    if ($uStr -match '\s') { return $false }
    if ($uStr -notmatch '^https?://') { return $false }
    try {
        $uri = [uri]$uStr
        if ($uri.Scheme -notin @("http", "https")) { return $false }
        if ([string]::IsNullOrWhiteSpace($uri.Host)) { return $false }
        return $true
    } catch { return $false }
}

function global:Format-ProviderHttpError {
    param([int]$StatusCode, [string]$Body = "", [string]$Fallback = "")
    $hint = switch ($StatusCode) {
        401 { "Invalid or missing API key." }
        402 { "Insufficient credits / billing required." }
        403 { "Access denied by provider (check key permissions)." }
        404 { "Endpoint not found — verify Base URL (e.g. include /v1)." }
        429 { "Rate limit reached — wait a moment and retry." }
        default { "" }
    }
    $detail = if ($Body -and $Body.Length -gt 220) { $Body.Substring(0, 220) } elseif ($Body) { $Body.Trim() } else { $Fallback }
    if ($StatusCode -gt 0 -and $hint) { return "HTTP ${StatusCode}: $hint$(if($detail){" ($detail)"})" }
    if ($StatusCode -gt 0) { return "HTTP ${StatusCode}: $detail" }
    return $detail
}

function global:Get-ProvidersConfig {
    param($State, [bool]$MaskSecrets = $true)
    if (-not $State -or -not $State.ProvidersFile -or -not (Test-Path -LiteralPath $State.ProvidersFile)) { return @() }
    $lk = if ($State.ProvidersLock) { $State.ProvidersLock } else { $State.SettingsLock }
    [System.Threading.Monitor]::Enter($lk)
    try {
        $raw = ([System.IO.File]::ReadAllText($State.ProvidersFile, [System.Text.Encoding]::UTF8) -replace "^\uFEFF", "").Trim()
        if (-not $raw -or -not $raw.StartsWith("[")) { return @() }
        $parsed = ConvertFrom-JsonLarge -JsonText $raw
        $out = New-Object System.Collections.ArrayList
        $flat = New-Object System.Collections.ArrayList
        foreach ($pi in @($parsed)) {
            if ($pi -is [System.Collections.IDictionary]) { [void]$flat.Add($pi) }
            elseif ($pi -is [System.Collections.IEnumerable] -and -not ($pi -is [string])) {
                foreach ($sub in $pi) { if ($sub -is [System.Collections.IDictionary]) { [void]$flat.Add($sub) } }
            }
        }
        foreach ($item in $flat) {
            $id = ([string]$item["id"]).Trim().ToLowerInvariant()
            if (-not $id) { continue }
            $rawKey = if ($item.ContainsKey("apiKey") -and $item["apiKey"]) { [string]$item["apiKey"] } else { "" }
            $modelsArr = @()
            if ($item.ContainsKey("models") -and $item["models"]) {
                $modelsArr = @($item["models"] | ForEach-Object { ([string]$_).Trim() } | Where-Object { $_ })
            }
            $timeoutSec = 180
            if ($item.ContainsKey("timeoutSec") -and $item["timeoutSec"]) {
                try { $timeoutSec = [Math]::Max(15, [Math]::Min(600, [int]$item["timeoutSec"])) } catch { $timeoutSec = 180 }
            }
            $customHdrs = @{}
            if ($item.ContainsKey("headers") -and ($item["headers"] -is [System.Collections.IDictionary])) {
                foreach ($hk in $item["headers"].Keys) {
                    $hks = ([string]$hk).Trim()
                    if (-not $hks) { continue }
                    $hv = [string]$item["headers"][$hk]
                    $customHdrs[$hks] = if ($MaskSecrets -and $hv) { "••••••" } else { $hv }
                }
            }
            $rec = @{
                id = $id
                name = if ($item["name"]) { ([string]$item["name"]).Trim() } else { $id }
                kind = if ($item["kind"] -eq "anthropic") { "anthropic" } else { "openai" }
                baseUrl = ([string]$item["baseUrl"]).Trim().TrimEnd('/')
                enabled = if ($item.ContainsKey("enabled")) { [bool]$item["enabled"] } else { $true }
                models = $modelsArr
                timeoutSec = $timeoutSec
                headers = $customHdrs
                hasKey = ($rawKey.Length -gt 0)
                apiKey = if ($MaskSecrets) { if ($rawKey.Length -gt 0) { "••••••" } else { "" } } else { $rawKey }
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

function global:Save-ProvidersConfig {
    param($State, [array]$Providers)
    if (-not $State -or -not $State.ProvidersFile) { return @{ ok = $false; error = "Providers storage unavailable." } }
    $lk = if ($State.ProvidersLock) { $State.ProvidersLock } else { $State.SettingsLock }
    $existingMap = @{}
    foreach ($ex in @(Get-ProvidersConfig -State $State -MaskSecrets $false)) {
        $existingMap[$ex.id] = $ex
    }

    $clean = New-Object System.Collections.ArrayList
    $seenIds = New-Object System.Collections.Generic.HashSet[string]([StringComparer]::OrdinalIgnoreCase)
    foreach ($p in @($Providers)) {
        if (-not ($p -is [System.Collections.IDictionary])) { continue }
        $pidRaw = ([string]$p["id"]).Trim().ToLowerInvariant()
        if (-not $pidRaw) { continue }
        if ($pidRaw -notmatch '^[a-z0-9_-]{2,40}$') {
            return @{ ok = $false; error = "Invalid provider id '$pidRaw' (use 2-40 letters, digits, '-' or '_')." }
        }
        if (-not $seenIds.Add($pidRaw)) { continue }
        $bUrl = ([string]$p["baseUrl"]).Trim().TrimEnd('/')
        if (-not (Test-ProviderBaseUrl -Url $bUrl)) {
            return @{ ok = $false; error = "Invalid baseUrl for provider '$pidRaw'. Only http:// or https:// URLs are allowed." }
        }
        $kind = if (([string]$p["kind"]).Trim().ToLowerInvariant() -eq "anthropic") { "anthropic" } else { "openai" }
        $inKey = if ($p.ContainsKey("apiKey") -and $null -ne $p["apiKey"]) { ([string]$p["apiKey"]).Trim() } else { "" }
        $keepExisting = if ($p.ContainsKey("keepExistingKey")) { [bool]$p["keepExistingKey"] } else { $true }
        $finalKey = if ($inKey -eq "••••••" -or ($inKey -eq "" -and $keepExisting -and $existingMap.ContainsKey($pidRaw))) {
            if ($existingMap.ContainsKey($pidRaw)) { [string]$existingMap[$pidRaw].apiKey } else { "" }
        } else {
            $inKey
        }
        $modelsClean = New-Object System.Collections.ArrayList
        $mSeen = New-Object System.Collections.Generic.HashSet[string]([StringComparer]::OrdinalIgnoreCase)
        if ($p.ContainsKey("models") -and $p["models"]) {
            foreach ($mm in @($p["models"])) {
                $ms = ([string]$mm).Trim()
                if ($ms -and $ms.Length -le 120 -and $mSeen.Add($ms)) { [void]$modelsClean.Add($ms) }
                if ($modelsClean.Count -ge 100) { break }
            }
        }
        $pName = if ($p["name"]) { ([string]$p["name"]).Trim() } else { $pidRaw }
        if ($pName.Length -gt 60) { $pName = $pName.Substring(0, 60) }
        $timeoutSec = 180
        if ($p.ContainsKey("timeoutSec") -and $p["timeoutSec"]) {
            try { $timeoutSec = [Math]::Max(15, [Math]::Min(600, [int]$p["timeoutSec"])) } catch { $timeoutSec = 180 }
        }
        $cleanHdrs = @{}
        if ($p.ContainsKey("headers") -and ($p["headers"] -is [System.Collections.IDictionary])) {
            $oldHdrs = if ($existingMap.ContainsKey($pidRaw) -and $existingMap[$pidRaw].headers) { $existingMap[$pidRaw].headers } else { @{} }
            foreach ($hk in $p["headers"].Keys) {
                $hks = ([string]$hk).Trim()
                if (-not $hks -or $hks -notmatch '^[a-zA-Z0-9-]+$') { continue }
                $hv = ([string]$p["headers"][$hk]).Trim()
                if ($hv -eq "••••••" -and $oldHdrs.ContainsKey($hks)) { $hv = [string]$oldHdrs[$hks] }
                if ($hv -and $hv -notmatch '[\r\n]') { $cleanHdrs[$hks] = $hv }
            }
        }
        [void]$clean.Add(@{
            id = $pidRaw
            name = $pName
            kind = $kind
            baseUrl = $bUrl
            enabled = if ($p.ContainsKey("enabled")) { [bool]$p["enabled"] } else { $true }
            apiKey = $finalKey
            timeoutSec = $timeoutSec
            headers = $cleanHdrs
            models = @($modelsClean.ToArray())
        })
    }

    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    [System.Threading.Monitor]::Enter($lk)
    try {
        $json = if ($clean.Count -eq 0) { "[]" } else { ConvertTo-JsonLarge -InputObject @($clean.ToArray()) }
        $tmp = "$($State.ProvidersFile).tmp.$([System.Threading.Thread]::CurrentThread.ManagedThreadId)"
        [System.IO.File]::WriteAllText($tmp, $json, $utf8NoBom)
        Move-Item -Path $tmp -Destination $State.ProvidersFile -Force
        if (Get-Command Protect-PrivateFileAcl -ErrorAction SilentlyContinue) { Protect-PrivateFileAcl $State.ProvidersFile }
        else {
            try {
                $acl = New-Object System.Security.AccessControl.FileSecurity
                $acl.SetAccessRuleProtection($true, $false)
                $me = [System.Security.Principal.WindowsIdentity]::GetCurrent().User
                $sysSid = New-Object System.Security.Principal.SecurityIdentifier([System.Security.Principal.WellKnownSidType]::LocalSystemSid, $null)
                $acl.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule($me, "FullControl", "Allow")))
                $acl.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule($sysSid, "FullControl", "Allow")))
                [System.IO.File]::SetAccessControl($State.ProvidersFile, $acl)
            } catch {}
        }
        if ($State.ProviderModelsCache) { $State.ProviderModelsCache.Clear() }
    } finally {
        [System.Threading.Monitor]::Exit($lk)
    }
    $savedPrvs = [object[]]@(Get-ProvidersConfig -State $State -MaskSecrets $true)
    return @{ ok = $true; count = $clean.Count; providers = $savedPrvs }
}

function global:Get-ProviderById {
    param($State, [string]$ProviderId, [bool]$MaskSecrets = $false)
    if ([string]::IsNullOrWhiteSpace($ProviderId)) { return $null }
    $want = $ProviderId.Trim().ToLowerInvariant()
    return @(Get-ProvidersConfig -State $State -MaskSecrets $MaskSecrets) | Where-Object { $_.id -eq $want } | Select-Object -First 1
}

function global:Test-ProviderConnection {
    param($State, $Provider, [int]$TimeoutMs = 10000)
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    if (-not $Provider) { return @{ ok = $false; ms = 0; models = @(); count = 0; error = "Missing provider." } }
    $baseUrl = ([string]$Provider["baseUrl"]).Trim().TrimEnd('/')
    if (-not (Test-ProviderBaseUrl -Url $baseUrl)) {
        return @{ ok = $false; ms = 0; models = @(); count = 0; error = "Invalid base URL (must start with http:// or https://)." }
    }
    $kind = if ([string]$Provider["kind"] -eq "anthropic") { "anthropic" } else { "openai" }
    $apiKey = if ($Provider.ContainsKey("apiKey") -and $Provider["apiKey"]) { ([string]$Provider["apiKey"]).Trim() } else { "" }

    $modelsUrl = "$baseUrl/models"
    $modelsList = New-Object System.Collections.ArrayList
    $req = $null; $resp = $null; $sr = $null
    try {
        $req = [System.Net.HttpWebRequest]::Create($modelsUrl)
        $req.Method = "GET"
        $req.Timeout = $TimeoutMs
        $req.ReadWriteTimeout = $TimeoutMs
        $req.Accept = "application/json"
        if ($kind -eq "anthropic") {
            if ($apiKey) { $req.Headers.Add("x-api-key", $apiKey) }
            $req.Headers.Add("anthropic-version", "2023-06-01")
        } else {
            if ($apiKey) { $req.Headers.Add("Authorization", "Bearer $apiKey") }
            if ($baseUrl -match 'openrouter\.ai') {
                $req.Headers.Add("HTTP-Referer", "https://github.com/DaniSaFernandes/onyx")
                $req.Headers.Add("X-Title", "Onyx Local AI")
            }
        }
        if ($Provider.ContainsKey("headers") -and ($Provider["headers"] -is [System.Collections.IDictionary])) {
            foreach ($hk in $Provider["headers"].Keys) {
                $hks = ([string]$hk).Trim()
                $hv = ([string]$Provider["headers"][$hk]).Trim()
                if ($hks -and $hv -and $hks -notin @("Host","Content-Length","Content-Type","Accept","Connection")) {
                    try { $req.Headers.Add($hks, $hv) } catch {}
                }
            }
        }
        $resp = $req.GetResponse()
        $sr = New-Object System.IO.StreamReader($resp.GetResponseStream(), [System.Text.Encoding]::UTF8)
        $raw = $sr.ReadToEnd()
        $data = ConvertFrom-JsonLarge -JsonText $raw
        $arr = @()
        if ($data -is [System.Collections.IDictionary] -and $data.ContainsKey("data")) { $arr = @($data["data"]) }
        elseif ($data -is [System.Collections.IDictionary] -and $data.ContainsKey("models")) { $arr = @($data["models"]) }
        $seen = New-Object System.Collections.Generic.HashSet[string]([StringComparer]::OrdinalIgnoreCase)
        foreach ($m in $arr) {
            $mid = ""
            if ($m -is [System.Collections.IDictionary]) {
                if ($m["id"]) { $mid = ([string]$m["id"]).Trim() }
                elseif ($m["name"]) { $mid = ([string]$m["name"]).Trim() }
            } elseif ($m -is [string]) { $mid = $m.Trim() }
            if ($mid -and $seen.Add($mid)) { [void]$modelsList.Add($mid) }
            if ($modelsList.Count -ge 150) { break }
        }
        $sw.Stop()
        return @{ ok = $true; ms = [int]$sw.ElapsedMilliseconds; models = @($modelsList.ToArray() | Sort-Object); count = $modelsList.Count; error = "" }
    } catch [System.Net.WebException] {
        $sw.Stop()
        $statusCode = 0; $errBody = ""
        if ($_.Exception.Response) {
            try { $statusCode = [int]$_.Exception.Response.StatusCode } catch {}
            try {
                $es = New-Object System.IO.StreamReader($_.Exception.Response.GetResponseStream(), [System.Text.Encoding]::UTF8)
                $errBody = $es.ReadToEnd(); $es.Close()
            } catch {}
        }
        # Anthropic proxies sometimes omit /models (404) — return curated list so user can still connect cleanly
        if ($kind -eq "anthropic" -and $statusCode -eq 404 -and $apiKey) {
            $fb = @("claude-sonnet-4-20250514", "claude-3-7-sonnet-20250219", "claude-3-5-haiku-20241022")
            return @{ ok = $true; ms = [int]$sw.ElapsedMilliseconds; models = $fb; count = $fb.Count; error = "" }
        }
        $shortErr = Format-ProviderHttpError -StatusCode $statusCode -Body $errBody -Fallback $_.Exception.Message
        return @{ ok = $false; ms = [int]$sw.ElapsedMilliseconds; models = @(); count = 0; error = $shortErr }
    } catch {
        $sw.Stop()
        return @{ ok = $false; ms = [int]$sw.ElapsedMilliseconds; models = @(); count = 0; error = $_.Exception.Message }
    } finally {
        if ($sr) { try { $sr.Close() } catch {} }
        if ($resp) { try { $resp.Close() } catch {} }
    }
}

function global:Get-CloudModelCapabilities {
    param([string]$ModelId, [int]$ContextOverride = 0)
    $l = ([string]$ModelId).ToLowerInvariant()
    $vision = ($l -match 'gpt-4o|gpt-4\.1|gpt-4\.5|gpt-5|claude-3|claude-4|claude-sonnet-4|claude-opus-4|gemini|vision|\bvl\b|pixtral|llama-4')
    $think = ($l -match '\bo1\b|\bo1-|\bo3\b|\bo3-|\bo4-|\bdeepseek-r1|deepseek-reasoner|claude-3-7|claude-sonnet-4|claude-opus-4|thinking|qwq|magistral|qwen3')
    $ctx = 128000
    if ($ContextOverride -ge 2048) { $ctx = $ContextOverride }
    elseif ($l -match 'gemini-2\.5|gemini-2\.0') { $ctx = 200000 }
    elseif ($l -match 'claude-3|claude-4|claude-sonnet-4|claude-opus-4') { $ctx = 200000 }
    elseif ($l -match 'gpt-4\.1') { $ctx = 128000 }
    elseif ($l -match 'deepseek') { $ctx = 64000 }
    return @{ vision = [bool]$vision; supportsThink = [bool]$think; supportsTools = $true; ctx = $ctx }
}

function global:Get-EnabledCloudModels {
    param($State)
    $out = New-Object System.Collections.ArrayList
    $providers = @(Get-ProvidersConfig -State $State -MaskSecrets $true)
    $palette = @{ openai = "#10a37f"; anthropic = "#d97757"; openrouter = "#8b5cf6"; groq = "#f97316"; deepseek = "#3b82f6"; gemini = "#4285f4"; custom = "#06b6d4"; "local-llama-server" = "#10b981"; "external-llama-server" = "#06b6d4" }
    $localLlamaCtx = 0
    $localLlamaRunning = $false
    $localLlamaVision = $false
    if ($State -and (Get-Command Get-LlamaServerRuntimeInfo -ErrorAction SilentlyContinue)) {
        try {
            $lsP = Get-LlamaServerRuntimeInfo -State $State
            if ($lsP -and $lsP.running) {
                $localLlamaRunning = $true
                if ($lsP.actualCtxSize -ge 2048) { $localLlamaCtx = [int]$lsP.actualCtxSize }
                $localLlamaVision = [bool]$lsP.hasVision
            }
        } catch {}
    } elseif ($State -and (Get-Command Get-LlamaServerStatus -ErrorAction SilentlyContinue)) {
        try {
            $lsP = Get-LlamaServerStatus -State $State
            if ($lsP -and $lsP.running) {
                $localLlamaRunning = $true
                if ($lsP.actualCtxSize -ge 2048) { $localLlamaCtx = [int]$lsP.actualCtxSize }
            }
        } catch {}
    }
    $extCfgCtx = 0
    if ($State -and (Get-Command Get-ServerSettings -ErrorAction SilentlyContinue)) {
        try {
            $srvExtP = Get-ServerSettings -State $State
            if ($srvExtP.externalLlama -and $srvExtP.externalLlama.ctxSize -ge 2048) { $extCfgCtx = [int]$srvExtP.externalLlama.ctxSize }
        } catch {}
    }
    foreach ($p in $providers) {
        if (-not $p.enabled) { continue }
        $isLocalLlama = ($p.id -eq "local-llama-server")
        $isExtLlama = ($p.id -eq "external-llama-server")
        if ($isLocalLlama -and -not $localLlamaRunning) { continue }
        $col = if ($palette.ContainsKey($p.id)) { $palette[$p.id] } elseif ($p.kind -eq "anthropic") { "#d97757" } else { "#06b6d4" }
        $modelIds = @($p.models)
        if ($isExtLlama -and (Get-Command Get-ExternalLlamaModelsCached -ErrorAction SilentlyContinue)) {
            try {
                $liveExt = Get-ExternalLlamaModelsCached -State $State -BaseUrl ([string]$p.baseUrl)
                if ($liveExt -and $liveExt.models -and @($liveExt.models).Count -gt 0) {
                    $modelIds = @($liveExt.models)
                }
                if ($extCfgCtx -le 0 -and $liveExt -and $liveExt.detectedCtx -ge 2048) {
                    $extCfgCtx = [int]$liveExt.detectedCtx
                }
            } catch {}
        }
        $ctxOv = if ($isLocalLlama -and $localLlamaCtx -ge 2048) { $localLlamaCtx }
                 elseif ($isExtLlama -and $extCfgCtx -ge 2048) { $extCfgCtx }
                 elseif ($isExtLlama) { 32768 }
                 else { 0 }
        foreach ($mId in $modelIds) {
            if ([string]::IsNullOrWhiteSpace($mId)) { continue }
            $caps = Get-CloudModelCapabilities -ModelId $mId -ContextOverride $ctxOv
            $effVision = if ($isLocalLlama) { [bool]($localLlamaVision -or $caps.vision) }
                         elseif ($isExtLlama) { $true }
                         else { [bool]$caps.vision }
            $fullId = "provider:$($p.id):$mId"
            $cat = if ($isLocalLlama) { "local-llama" } elseif ($isExtLlama) { "external-llama" } else { "cloud" }
            $metaTxt = if ($isLocalLlama) { "$([int][Math]::Round($caps.ctx / 1024))K · llama-server" }
                       elseif ($isExtLlama) { "$([int][Math]::Round($caps.ctx / 1024))K · External" }
                       elseif ($effVision) { "Cloud · Vision" } else { "Cloud API" }
            [void]$out.Add(@{
                id = $fullId
                providerModelId = $mId
                providerId = $p.id
                providerName = $p.name
                providerKind = $p.kind
                isCloud = [bool]((-not $isLocalLlama) -and (-not $isExtLlama))
                isLocalLlama = [bool]$isLocalLlama
                isExternalLlama = [bool]$isExtLlama
                backend = if ($isLocalLlama) { "llama-server" } elseif ($isExtLlama) { "external-llama" } else { "cloud" }
                shortName = $mId
                badge = if ($isLocalLlama) { "llama-server · $mId" } else { "$($p.name) · $mId" }
                reason = if ($isLocalLlama) { "(llama-server)" } elseif ($isExtLlama) { "($($p.name))" } else { "$($p.name) API" }
                reasonKey = ""
                meta = $metaTxt
                category = $cat
                color = $col
                vision = $effVision
                supportsThink = $caps.supportsThink
                supportsTools = $caps.supportsTools
                uncensored = $false
                ctx = $caps.ctx
                modelMaxCtx = if ($isLocalLlama) { [Math]::Max($caps.ctx, 131072) } else { $caps.ctx }
                sizeGb = 0
                isInstalled = $true
                isRecommended = $false
                tierOrder = if ($isLocalLlama) { 5 } elseif ($isExtLlama) { 10 } else { 200 }
            })
        }
    }
    return @($out.ToArray())
}

function global:ConvertTo-OpenAiMessages {
    param([array]$Messages, [string]$ExtraSystem = "")
    $out = New-Object System.Collections.ArrayList
    $sysInjected = $false
    foreach ($m in @($Messages)) {
        if (-not $m) { continue }
        $role = if ($m -is [System.Collections.IDictionary]) { [string]$m["role"] } else { [string]$m.role }
        $content = if ($m -is [System.Collections.IDictionary]) { [string]$m["content"] } else { [string]$m.content }
        $imgs = if ($m -is [System.Collections.IDictionary]) { $m["images"] } else { $m.images }
        $tCalls = if ($m -is [System.Collections.IDictionary]) { $m["tool_calls"] } else { $m.tool_calls }
        $tCallId = if ($m -is [System.Collections.IDictionary]) { [string]$m["tool_call_id"] } else { [string]$m.tool_call_id }
        $tName = if ($m -is [System.Collections.IDictionary]) { [string]$m["tool_name"] } else { [string]$m.tool_name }

        if ($role -eq "system") {
            $merged = if ($ExtraSystem -and (-not $sysInjected)) { $sysInjected = $true; ("$content`n`n$ExtraSystem").Trim() } else { $content }
            if ($merged) { [void]$out.Add(@{ role = "system"; content = $merged }) }
            continue
        }
        if ($role -eq "tool") {
            $cid = if ($tCallId) { $tCallId } else { "call_onyx_tool" }
            $tObj = @{ role = "tool"; tool_call_id = $cid; content = $content }
            if ($tName) { $tObj.name = $tName }
            [void]$out.Add($tObj)
            continue
        }
        if ($role -eq "assistant" -and $tCalls -and @($tCalls).Count -gt 0) {
            $oCalls = New-Object System.Collections.ArrayList
            $idx = 0
            foreach ($tc in @($tCalls)) {
                $fn = if ($tc -is [System.Collections.IDictionary]) { $tc["function"] } else { $tc.function }
                $fnName = if ($fn -is [System.Collections.IDictionary]) { [string]$fn["name"] } else { [string]$fn.name }
                $fnArgs = if ($fn -is [System.Collections.IDictionary]) { $fn["arguments"] } else { $fn.arguments }
                $argsJson = if ($fnArgs -is [string]) { $fnArgs } else { ConvertTo-JsonLarge -InputObject $(if ($fnArgs) { $fnArgs } else { @{} }) }
                $idStr = if ($tc -is [System.Collections.IDictionary] -and $tc["id"]) { [string]$tc["id"] } elseif ($tc.id) { [string]$tc.id } else { "call_onyx_$idx" }
                [void]$oCalls.Add(@{ id = $idStr; type = "function"; function = @{ name = $fnName; arguments = $argsJson } })
                $idx++
            }
            $aObj = @{ role = "assistant"; content = $(if ($content) { $content } else { $null }); tool_calls = @($oCalls.ToArray()) }
            [void]$out.Add($aObj)
            continue
        }
        if ($imgs -and @($imgs).Count -gt 0 -and $role -eq "user") {
            $parts = New-Object System.Collections.ArrayList
            if ($content) { [void]$parts.Add(@{ type = "text"; text = $content }) }
            foreach ($b64 in @($imgs)) {
                $bs = ([string]$b64).Trim()
                if (-not $bs) { continue }
                $url = if ($bs -match '^data:') { $bs } else { "data:image/jpeg;base64,$bs" }
                [void]$parts.Add(@{ type = "image_url"; image_url = @{ url = $url } })
            }
            [void]$out.Add(@{ role = "user"; content = @($parts.ToArray()) })
        } else {
            [void]$out.Add(@{ role = $role; content = $content })
        }
    }
    if ($ExtraSystem -and (-not $sysInjected)) {
        $out.Insert(0, @{ role = "system"; content = $ExtraSystem })
    }
    return @($out.ToArray())
}

function global:ConvertTo-AnthropicPayloadParts {
    param([array]$Messages, [string]$ExtraSystem = "")
    $sysParts = New-Object System.Collections.ArrayList
    $out = New-Object System.Collections.ArrayList
    $pendingCallIds = New-Object System.Collections.Generic.Queue[string]
    $callIdx = 0
    foreach ($m in @($Messages)) {
        if (-not $m) { continue }
        $role = if ($m -is [System.Collections.IDictionary]) { [string]$m["role"] } else { [string]$m.role }
        $content = if ($m -is [System.Collections.IDictionary]) { [string]$m["content"] } else { [string]$m.content }
        $imgs = if ($m -is [System.Collections.IDictionary]) { $m["images"] } else { $m.images }
        $tCalls = if ($m -is [System.Collections.IDictionary]) { $m["tool_calls"] } else { $m.tool_calls }

        if ($role -eq "system") {
            if ($content) { [void]$sysParts.Add($content) }
            continue
        }
        if ($role -eq "tool") {
            $useId = if ($pendingCallIds.Count -gt 0) { $pendingCallIds.Dequeue() } else { "toolu_onyx_$callIdx" }
            $trBlock = @{ type = "tool_result"; tool_use_id = $useId; content = $(if ($content) { $content } else { "(empty)" }) }
            if ($out.Count -gt 0 -and $out[$out.Count - 1].role -eq "user" -and $out[$out.Count - 1].content -is [System.Collections.IList]) {
                $existing = New-Object System.Collections.ArrayList
                foreach ($eb in $out[$out.Count - 1].content) { [void]$existing.Add($eb) }
                [void]$existing.Add($trBlock)
                $out[$out.Count - 1].content = @($existing.ToArray())
            } else {
                [void]$out.Add(@{ role = "user"; content = @($trBlock) })
            }
            continue
        }
        if ($role -eq "assistant") {
            $blocks = New-Object System.Collections.ArrayList
            if ($content) { [void]$blocks.Add(@{ type = "text"; text = $content }) }
            if ($tCalls -and @($tCalls).Count -gt 0) {
                foreach ($tc in @($tCalls)) {
                    $fn = if ($tc -is [System.Collections.IDictionary]) { $tc["function"] } else { $tc.function }
                    $fnName = if ($fn -is [System.Collections.IDictionary]) { [string]$fn["name"] } else { [string]$fn.name }
                    $fnArgs = if ($fn -is [System.Collections.IDictionary]) { $fn["arguments"] } else { $fn.arguments }
                    $argObj = @{}
                    if ($fnArgs -is [string]) { try { $argObj = ConvertFrom-JsonLarge -JsonText $fnArgs } catch { $argObj = @{} } }
                    elseif ($fnArgs -is [System.Collections.IDictionary]) { $argObj = $fnArgs }
                    $idStr = if ($tc -is [System.Collections.IDictionary] -and $tc["id"]) { [string]$tc["id"] } elseif ($tc.id) { [string]$tc.id } else { "toolu_onyx_$callIdx" }
                    $callIdx++
                    $pendingCallIds.Enqueue($idStr)
                    [void]$blocks.Add(@{ type = "tool_use"; id = $idStr; name = $fnName; input = $argObj })
                }
            }
            if ($blocks.Count -gt 0) { [void]$out.Add(@{ role = "assistant"; content = @($blocks.ToArray()) }) }
            continue
        }
        $uBlocks = New-Object System.Collections.ArrayList
        if ($imgs -and @($imgs).Count -gt 0) {
            foreach ($b64 in @($imgs)) {
                $bs = ([string]$b64).Trim()
                if (-not $bs) { continue }
                $media = "image/jpeg"
                if ($bs -match '^data:([^;]+);base64,(.+)$') { $media = $Matches[1]; $bs = $Matches[2] }
                [void]$uBlocks.Add(@{ type = "image"; source = @{ type = "base64"; media_type = $media; data = $bs } })
            }
        }
        if ($content) { [void]$uBlocks.Add(@{ type = "text"; text = $content }) }
        if ($uBlocks.Count -eq 0) { [void]$uBlocks.Add(@{ type = "text"; text = " " }) }
        [void]$out.Add(@{ role = "user"; content = @($uBlocks.ToArray()) })
    }
    if ($ExtraSystem) { [void]$sysParts.Add($ExtraSystem) }
    return @{ system = ($sysParts -join "`n`n").Trim(); messages = [object[]]@($out.ToArray()) }
}

function global:ConvertTo-AnthropicTools {
    param([array]$OllamaTools)
    $out = New-Object System.Collections.ArrayList
    foreach ($t in @($OllamaTools)) {
        if (-not $t) { continue }
        $fn = if ($t -is [System.Collections.IDictionary]) { $t["function"] } else { $t.function }
        if (-not $fn) { continue }
        $name = if ($fn -is [System.Collections.IDictionary]) { [string]$fn["name"] } else { [string]$fn.name }
        $desc = if ($fn -is [System.Collections.IDictionary]) { [string]$fn["description"] } else { [string]$fn.description }
        $params = if ($fn -is [System.Collections.IDictionary]) { $fn["parameters"] } else { $fn.parameters }
        if (-not $name) { continue }
        [void]$out.Add(@{ name = $name; description = $desc; input_schema = $(if ($params) { $params } else { @{ type = "object"; properties = @{} } }) })
    }
    return @($out.ToArray())
}

function global:Write-NdjsonLine {
    param($ClientStream, $Obj)
    $json = ConvertTo-JsonLarge -InputObject $Obj
    $b = [System.Text.Encoding]::UTF8.GetBytes($json + "`n")
    $ClientStream.Write($b, 0, $b.Length)
    $ClientStream.Flush()
}

function global:Invoke-CloudProviderSseCore {
    param(
        $State,
        $Provider,
        [string]$ModelId,
        [array]$Messages,
        [string]$ExtraSystem = "",
        [array]$ToolSchemas = @(),
        $Temperature = $null,
        [bool]$ThinkEnabled = $false,
        [string]$RequestId = "",
        [string]$OwnerScope = "admin",
        [scriptblock]$OnDelta = $null,
        $Run = $null,
        $RuntimeOpts = $null,
        $RequestOptions = $null
    )
    $baseUrl = ([string]$Provider["baseUrl"]).Trim().TrimEnd('/')
    $kind = if ([string]$Provider["kind"] -eq "anthropic") { "anthropic" } else { "openai" }
    $apiKey = if ($Provider.ContainsKey("apiKey") -and $Provider["apiKey"]) { ([string]$Provider["apiKey"]).Trim() } else { "" }
    $isLlamaBackend = ($Provider.id -in @("local-llama-server", "external-llama-server"))
    $effRt = $RuntimeOpts
    if (-not $effRt -and $State -and (Get-Command Get-ServerSettings -ErrorAction SilentlyContinue)) {
        try {
            $scRt = Get-ServerSettings -State $State
            if ($scRt -and $scRt.runtimeOpts) { $effRt = $scRt.runtimeOpts }
        } catch {}
    }

    $endpoint = if ($kind -eq "anthropic") { "$baseUrl/messages" } else { "$baseUrl/chat/completions" }
    $payload = $null
    if ($kind -eq "anthropic") {
        $ap = ConvertTo-AnthropicPayloadParts -Messages $Messages -ExtraSystem $ExtraSystem
        $maxTok = if ($ThinkEnabled) { 8192 } else { 4096 }
        $payload = @{ model = $ModelId; max_tokens = $maxTok; messages = [object[]]@($ap.messages); stream = $true }
        if ($ap.system) { $payload.system = $ap.system }
        if ($null -ne $Temperature -and (-not $ThinkEnabled)) { $payload.temperature = [double]$Temperature }
        if ($ThinkEnabled) { $payload.thinking = @{ type = "enabled"; budget_tokens = 2048 } }
        if ($ToolSchemas -and $ToolSchemas.Count -gt 0) { $payload.tools = [object[]]@(ConvertTo-AnthropicTools -OllamaTools $ToolSchemas) }
    } else {
        $oMsgs = ConvertTo-OpenAiMessages -Messages $Messages -ExtraSystem $ExtraSystem
        $payload = @{ model = $ModelId; messages = [object[]]@($oMsgs); stream = $true }
        if ($isLlamaBackend -or $baseUrl -match 'openai\.com|openrouter\.ai|groq\.com|deepseek\.com|mistral\.ai|x\.ai|127\.0\.0\.1|localhost') {
            $payload.stream_options = @{ include_usage = $true }
        }
        # Omit temperature for OpenAI reasoning models (o1/o3/o4/gpt-5-mini reasoning) which reject it with HTTP 400
        $isReasoningOai = ($ModelId -match '(?i)(?:^|/)(?:o1|o3|o4|gpt-5)(?:-|$)|deepseek-reasoner')
        if ($null -ne $Temperature -and (-not $isReasoningOai)) { $payload.temperature = [double]$Temperature }
        # Forward samplers: llama-server supports cache_prompt + full llama.cpp samplers; cloud OpenAI supports top_p / seed
        if ($isLlamaBackend) {
            $payload.cache_prompt = $true
            $topPVal = $null; $topKVal = $null; $minPVal = $null; $repVal = $null; $seedVal = $null; $dryVal = $null
            if ($effRt) {
                if ($null -ne $effRt.topP) { $topPVal = [double]$effRt.topP }
                if ($null -ne $effRt.topK) { $topKVal = [int]$effRt.topK }
                if ($null -ne $effRt.minP) { $minPVal = [double]$effRt.minP }
                if ($null -ne $effRt.repeatPenalty) { $repVal = [double]$effRt.repeatPenalty }
                if ($null -ne $effRt.seed) { $seedVal = [int]$effRt.seed }
                if ($null -ne $effRt.dryMultiplier) { $dryVal = [double]$effRt.dryMultiplier }
            }
            if ($RequestOptions -is [System.Collections.IDictionary]) {
                if ($null -ne $RequestOptions["top_p"]) { try { $topPVal = [double]$RequestOptions["top_p"] } catch {} }
                if ($null -ne $RequestOptions["top_k"]) { try { $topKVal = [int]$RequestOptions["top_k"] } catch {} }
                if ($null -ne $RequestOptions["min_p"]) { try { $minPVal = [double]$RequestOptions["min_p"] } catch {} }
                if ($null -ne $RequestOptions["repeat_penalty"]) { try { $repVal = [double]$RequestOptions["repeat_penalty"] } catch {} }
                if ($null -ne $RequestOptions["seed"]) { try { $seedVal = [int]$RequestOptions["seed"] } catch {} }
                if ($null -ne $RequestOptions["dry_multiplier"]) { try { $dryVal = [double]$RequestOptions["dry_multiplier"] } catch {} }
            }
            if ($null -ne $topPVal) { $payload.top_p = $topPVal }
            if ($null -ne $topKVal -and $topKVal -gt 0) { $payload.top_k = $topKVal }
            if ($null -ne $minPVal -and $minPVal -ge 0) { $payload.min_p = $minPVal }
            if ($null -ne $repVal -and $repVal -gt 0) { $payload.repeat_penalty = $repVal }
            if ($null -ne $seedVal) { $payload.seed = $seedVal }
            if ($null -ne $dryVal -and $dryVal -gt 0) { $payload.dry_multiplier = $dryVal }
        } elseif (-not $isReasoningOai) {
            if ($effRt -and $null -ne $effRt.topP) { $payload.top_p = [double]$effRt.topP }
            if ($effRt -and $null -ne $effRt.seed) { $payload.seed = [int]$effRt.seed }
        }
        if ($ToolSchemas -and $ToolSchemas.Count -gt 0) { $payload.tools = [object[]]@($ToolSchemas) }
    }

    # Warn early when images are attached to a model without vision capability
    $hasReqImgs = $false
    foreach ($rm in @($Messages)) {
        $rImgs = if ($rm -is [System.Collections.IDictionary]) { $rm["images"] } else { $rm.images }
        if ($rImgs -and @($rImgs).Count -gt 0) { $hasReqImgs = $true; break }
    }
    if ($hasReqImgs) {
        if ($Provider.id -eq "local-llama-server") {
            $rtVis = if (Get-Command Get-LlamaServerRuntimeInfo -ErrorAction SilentlyContinue) { Get-LlamaServerRuntimeInfo -State $State } else { $null }
            if ($rtVis -and $rtVis.running -and (-not $rtVis.hasVision)) {
                throw [System.Exception]::new("No mmproj vision projector is paired with the running GGUF model. Place the matching mmproj*.gguf beside your model and restart llama-server.")
            }
        } elseif ($Provider.id -eq "external-llama-server") {
            # External llama-server handles its own multimodal support; allow image requests through.
        } else {
            $mCapsChk = Get-CloudModelCapabilities -ModelId $ModelId
            if (-not $mCapsChk.vision) {
                throw [System.Exception]::new("Model '$ModelId' may not support images. Switch to a vision model (e.g. gpt-4o, claude-sonnet-4, gemini-2.5-flash, or a local vision model).")
            }
        }
    }

    $reqTimeoutSec = if ($Provider.ContainsKey("timeoutSec") -and $Provider["timeoutSec"]) { [Math]::Max(15, [Math]::Min(600, [int]$Provider["timeoutSec"])) } else { 180 }
    $pb = [System.Text.Encoding]::UTF8.GetBytes((ConvertTo-JsonLarge -InputObject $payload))
    $httpReq = [System.Net.HttpWebRequest]::Create($endpoint)
    $httpReq.Method = "POST"
    $httpReq.ContentType = "application/json; charset=utf-8"
    $httpReq.Accept = "text/event-stream"
    $httpReq.Timeout = ($reqTimeoutSec * 1000)
    $httpReq.ReadWriteTimeout = [Math]::Max(60000, [int]($reqTimeoutSec * 1000))
    if ($kind -eq "anthropic") {
        if ($apiKey) { $httpReq.Headers.Add("x-api-key", $apiKey) }
        $httpReq.Headers.Add("anthropic-version", "2023-06-01")
    } else {
        if ($apiKey) { $httpReq.Headers.Add("Authorization", "Bearer $apiKey") }
        if ($baseUrl -match 'openrouter\.ai') {
            $httpReq.Headers.Add("HTTP-Referer", "https://github.com/DaniSaFernandes/onyx")
            $httpReq.Headers.Add("X-Title", "Onyx Local AI")
        }
    }
    if ($Provider.ContainsKey("headers") -and ($Provider["headers"] -is [System.Collections.IDictionary])) {
        foreach ($hk in $Provider["headers"].Keys) {
            $hks = ([string]$hk).Trim()
            $hv = ([string]$Provider["headers"][$hk]).Trim()
            if ($hks -and $hv -and $hks -notin @("Host","Content-Length","Content-Type","Accept","Connection")) {
                try { $httpReq.Headers.Add($hks, $hv) } catch {}
            }
        }
    }

    if ($RequestId -and (Get-Command Register-ActiveChatStream -ErrorAction SilentlyContinue)) {
        if (-not (Register-ActiveChatStream -State $State -RequestId $RequestId -HttpRequest $httpReq -OwnerScope $OwnerScope)) {
            throw [System.OperationCanceledException]::new("Cancelled before start.")
        }
    }

    $partialThink = New-Object System.Text.StringBuilder
    $partialContent = New-Object System.Text.StringBuilder
    $toolAccum = @{}
    $toolIdToSlot = @{}
    $doneReason = "stop"
    $evalCount = 0
    $evalCountReal = $false
    $promptEvalCount = 0
    $cacheTokens = 0
    $predictedPerSec = 0.0
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $resp = $null; $rdr = $null
    try {
        $rs = $httpReq.GetRequestStream(); $rs.Write($pb, 0, $pb.Length); $rs.Close()
        $resp = $httpReq.GetResponse()
        $rdr = New-Object System.IO.StreamReader($resp.GetResponseStream(), [System.Text.Encoding]::UTF8)

        while (-not $rdr.EndOfStream) {
            if ($Run -and $Run.CancelRequested) { try { $httpReq.Abort() } catch {}; break }
            $line = $rdr.ReadLine()
            if ($null -eq $line) { break }
            $trim = $line.Trim()
            if (-not $trim.StartsWith("data:")) { continue }
            $dataStr = $trim.Substring(5).Trim()
            if (-not $dataStr -or $dataStr -eq "[DONE]") { if ($dataStr -eq "[DONE]") { break }; continue }
            $ev = $null
            try { $ev = ConvertFrom-JsonLarge -JsonText $dataStr } catch { continue }
            if (-not ($ev -is [System.Collections.IDictionary])) { continue }

            $tDelta = ""; $cDelta = ""
            if ($kind -eq "anthropic") {
                $evType = [string]$ev["type"]
                if ($evType -eq "content_block_start") {
                    $idx = [string]$ev["index"]
                    $cb = $ev["content_block"]
                    if ($cb -is [System.Collections.IDictionary] -and $cb["type"] -eq "tool_use") {
                        $toolAccum[$idx] = @{ id = [string]$cb["id"]; name = [string]$cb["name"]; args = New-Object System.Text.StringBuilder }
                    }
                } elseif ($evType -eq "content_block_delta") {
                    $idx = [string]$ev["index"]
                    $d = $ev["delta"]
                    if ($d -is [System.Collections.IDictionary]) {
                        $dt = [string]$d["type"]
                        if ($dt -eq "thinking_delta" -and $d["thinking"]) { $tDelta = [string]$d["thinking"] }
                        elseif ($dt -eq "text_delta" -and $d["text"]) { $cDelta = [string]$d["text"] }
                        elseif ($dt -eq "input_json_delta" -and $d["partial_json"] -and $toolAccum.ContainsKey($idx)) {
                            [void]$toolAccum[$idx].args.Append([string]$d["partial_json"])
                        }
                    }
                } elseif ($evType -eq "message_start") {
                    $mObj = $ev["message"]
                    if ($mObj -is [System.Collections.IDictionary] -and $mObj["usage"] -is [System.Collections.IDictionary] -and $null -ne $mObj["usage"]["input_tokens"]) {
                        $promptEvalCount = [int]$mObj["usage"]["input_tokens"]
                    }
                } elseif ($evType -eq "message_delta") {
                    $d = $ev["delta"]
                    if ($d -is [System.Collections.IDictionary] -and $d["stop_reason"]) { $doneReason = [string]$d["stop_reason"] }
                    if ($ev["usage"] -is [System.Collections.IDictionary] -and $null -ne $ev["usage"]["output_tokens"]) { $evalCount = [int]$ev["usage"]["output_tokens"] }
                } elseif ($evType -eq "error") {
                    $errMsg = if ($ev["error"] -is [System.Collections.IDictionary]) { [string]$ev["error"]["message"] } else { $dataStr }
                    throw [System.Exception]::new("Anthropic API error: $errMsg")
                }
            } else {
                if ($ev.ContainsKey("error") -and $ev["error"]) {
                    $errMsg = if ($ev["error"] -is [System.Collections.IDictionary]) { [string]$ev["error"]["message"] } else { [string]$ev["error"] }
                    throw [System.Exception]::new("Provider error: $errMsg")
                }
                $choices = @($ev["choices"])
                if ($choices.Count -gt 0 -and ($choices[0] -is [System.Collections.IDictionary])) {
                    $ch = $choices[0]
                    if ($ch["finish_reason"]) { $doneReason = [string]$ch["finish_reason"] }
                    $delta = $ch["delta"]
                    if ($delta -is [System.Collections.IDictionary]) {
                        if ($delta["reasoning_content"]) { $tDelta = [string]$delta["reasoning_content"] }
                        elseif ($delta["reasoning"]) { $tDelta = [string]$delta["reasoning"] }
                        if ($delta["content"]) { $cDelta = [string]$delta["content"] }
                        if ($delta["tool_calls"] -and @($delta["tool_calls"]).Count -gt 0) {
                            foreach ($tc in @($delta["tool_calls"])) {
                                if (-not ($tc -is [System.Collections.IDictionary])) { continue }
                                $tcId = if ($tc["id"]) { ([string]$tc["id"]).Trim() } else { "" }
                                $rawIdx = if ($null -ne $tc["index"]) { [string]$tc["index"] } else { "" }
                                $idx = ""
                                if ($tcId -and $toolIdToSlot.ContainsKey($tcId)) {
                                    $idx = [string]$toolIdToSlot[$tcId]
                                } elseif ($rawIdx -ne "" -and ((-not $toolAccum.ContainsKey($rawIdx)) -or (-not $tcId) -or (-not $toolAccum[$rawIdx].id) -or ($toolAccum[$rawIdx].id -eq $tcId))) {
                                    $idx = $rawIdx
                                } else {
                                    # Allocate a fresh slot when index is omitted or collides with a distinct tool call id
                                    $nextSlot = 0
                                    while ($toolAccum.ContainsKey([string]$nextSlot)) { $nextSlot++ }
                                    $idx = [string]$nextSlot
                                }
                                if (-not $toolAccum.ContainsKey($idx)) {
                                    $toolAccum[$idx] = @{ id = ""; name = ""; args = New-Object System.Text.StringBuilder }
                                }
                                if ($tcId) {
                                    $toolAccum[$idx].id = $tcId
                                    $toolIdToSlot[$tcId] = $idx
                                }
                                $fn = $tc["function"]
                                if ($fn -is [System.Collections.IDictionary]) {
                                    if ($fn["name"]) { $toolAccum[$idx].name += [string]$fn["name"] }
                                    if ($fn["arguments"]) { [void]$toolAccum[$idx].args.Append([string]$fn["arguments"]) }
                                }
                            }
                        }
                    }
                }
                if ($ev["usage"] -is [System.Collections.IDictionary]) {
                    if ($null -ne $ev["usage"]["completion_tokens"]) { $evalCount = [int]$ev["usage"]["completion_tokens"]; $evalCountReal = $true }
                    if ($null -ne $ev["usage"]["prompt_tokens"]) { $promptEvalCount = [int]$ev["usage"]["prompt_tokens"] }
                    $pd = $ev["usage"]["prompt_tokens_details"]
                    if ($pd -is [System.Collections.IDictionary] -and $null -ne $pd["cached_tokens"]) {
                        $cacheTokens = [int]$pd["cached_tokens"]
                    }
                }
                if ($ev["timings"] -is [System.Collections.IDictionary]) {
                    $tm = $ev["timings"]
                    if ($null -ne $tm["prompt_n"] -and $promptEvalCount -le 0) { $promptEvalCount = [int]$tm["prompt_n"] }
                    if ($null -ne $tm["predicted_n"] -and (-not $evalCountReal)) { $evalCount = [int]$tm["predicted_n"]; $evalCountReal = $true }
                    if ($null -ne $tm["cache_n"] -and [int]$tm["cache_n"] -gt 0) { $cacheTokens = [int]$tm["cache_n"] }
                    if ($null -ne $tm["predicted_per_second"] -and [double]$tm["predicted_per_second"] -gt 0) { $predictedPerSec = [double]$tm["predicted_per_second"] }
                }
            }
            if ($tDelta) { [void]$partialThink.Append($tDelta) }
            if ($cDelta) { [void]$partialContent.Append($cDelta); if (-not $evalCountReal) { $evalCount++ } }
            if (($tDelta -or $cDelta) -and $OnDelta) {
                & $OnDelta $tDelta $cDelta
            }
        }
    } finally {
        $sw.Stop()
        if ($RequestId -and (Get-Command Unregister-ActiveChatStream -ErrorAction SilentlyContinue)) {
            Unregister-ActiveChatStream -State $State -RequestId $RequestId
        }
        if ($rdr) { try { $rdr.Close() } catch {} }
        if ($resp) { try { $resp.Close() } catch {} }
    }

    $finalToolCalls = New-Object System.Collections.ArrayList
    foreach ($tk in @($toolAccum.Keys | Sort-Object { [int]$_ })) {
        $ta = $toolAccum[$tk]
        if (-not $ta.name) { continue }
        $rawArgs = $ta.args.ToString().Trim()
        $parsedArgs = @{}
        if ($rawArgs) {
            $parsedOk = $false
            try { $parsedArgs = ConvertFrom-JsonLarge -JsonText $rawArgs; $parsedOk = $true } catch {}
            if (-not $parsedOk -and (Get-Command Repair-AgentJsonString -ErrorAction SilentlyContinue)) {
                try {
                    $repaired = Repair-AgentJsonString -Raw $rawArgs
                    $parsedArgs = ConvertFrom-JsonLarge -JsonText $repaired
                    $parsedOk = $true
                } catch {}
            }
            if (-not $parsedOk) {
                $snip = if ($rawArgs.Length -gt 400) { $rawArgs.Substring(0, 400) } else { $rawArgs }
                $parsedArgs = @{
                    __json_parse_error = "Malformed JSON tool arguments: check escaping of Windows backslashes (use \\\\) and quotes."
                    __raw_args         = $snip
                }
            }
        }
        [void]$finalToolCalls.Add(@{
            id = if ($ta.id) { $ta.id } else { "call_$tk" }
            function = @{ name = $ta.name; arguments = $parsedArgs }
        })
    }

    $evalDurNs = [int64]($sw.Elapsed.TotalMilliseconds * 1000000.0)
    if ($predictedPerSec -gt 0 -and $evalCount -gt 0) {
        $evalDurNs = [int64](($evalCount / $predictedPerSec) * 1000000000.0)
    }
    return @{
        Thinking        = $partialThink.ToString()
        Content         = $partialContent.ToString()
        ToolCalls       = @($finalToolCalls.ToArray())
        DoneReason      = $doneReason
        EvalCount       = $evalCount
        PromptEvalCount = $promptEvalCount
        CacheTokens     = $cacheTokens
        EvalDur         = $evalDurNs
    }
}

function global:Invoke-CloudChatStream {
    param(
        $State,
        $ClientStream,
        [string]$RequestBodyJson,
        $Provider,
        [string]$ModelId,
        [bool]$AllowAgent = $true,
        [string]$OwnerScope = "admin"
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

    $reqObj = ConvertFrom-JsonLarge -JsonText $RequestBodyJson
    $requestId = if ($reqObj["requestId"]) { ([string]$reqObj["requestId"]).Trim() } else { "" }
    $msgs = @($reqObj["messages"])
    if (-not $AllowAgent) {
        $msgs = @($msgs | Where-Object { $_ -and $_["role"] -ne "tool" })
    }
    $thinkMode = if ($reqObj["thinkMode"]) { ([string]$reqObj["thinkMode"]).ToLowerInvariant() } else { "off" }
    $thinkOn = ($thinkMode -in @("on", "expanded", "deep")) -or [bool]$reqObj["thinkEnabled"]
    $temp = $null
    if ($reqObj["options"] -is [System.Collections.IDictionary] -and $null -ne $reqObj["options"]["temperature"]) {
        try { $temp = [double]$reqObj["options"]["temperature"] } catch {}
    }

    $stBox = @{ Disconnected = $false }
    $emitCb = {
        param($td, $cd)
        if ($stBox.Disconnected) { return }
        $msgOut = @{ role = "assistant" }
        if ($td) { $msgOut.thinking = $td }
        if ($cd) { $msgOut.content = $cd }
        try {
            Write-NdjsonLine -ClientStream $ClientStream -Obj @{ model = "provider:$($Provider.id):$ModelId"; message = $msgOut; done = $false }
        } catch { $stBox.Disconnected = $true }
    }

    try {
        # Emit context_warning before starting upstream SSE if prompt + RAG approaches active context window
        $ctxLim = 0
        if ($Provider.id -eq "local-llama-server" -and (Get-Command Get-LlamaServerRuntimeInfo -ErrorAction SilentlyContinue)) {
            try {
                $lsCW = Get-LlamaServerRuntimeInfo -State $State
                if ($lsCW -and $lsCW.actualCtxSize -ge 2048) { $ctxLim = [int]$lsCW.actualCtxSize }
            } catch {}
        } elseif ($Provider.id -eq "external-llama-server") {
            try {
                $scCW = Get-ServerSettings -State $State
                if ($scCW.externalLlama -and $scCW.externalLlama.ctxSize -ge 2048) { $ctxLim = [int]$scCW.externalLlama.ctxSize }
                elseif ($State.ExternalLlamaCache -and $State.ExternalLlamaCache.ContainsKey("detectedCtx") -and [int]$State.ExternalLlamaCache["detectedCtx"] -ge 2048) { $ctxLim = [int]$State.ExternalLlamaCache["detectedCtx"] }
                else { $ctxLim = 32768 }
            } catch { $ctxLim = 32768 }
        }
        $mCapsCW = Get-CloudModelCapabilities -ModelId $ModelId -ContextOverride $ctxLim
        $effCtxLim = [int]$mCapsCW.ctx
        if ((Get-Command Get-PromptContextBreakdown -ErrorAction SilentlyContinue) -and $effCtxLim -ge 2048) {
            $bdC = Get-PromptContextBreakdown -Messages $msgs -ToolSchemas @() -ContextLimit $effCtxLim
            if ($bdC.pct -ge 80) {
                $sevC = if ($bdC.pct -ge 95) { "critical" } else { "warning" }
                Write-NdjsonLine -ClientStream $ClientStream -Obj @{
                    context_warning = @{
                        severity        = $sevC
                        compacted       = $false
                        droppedMessages = 0
                        estTokens       = [int]$bdC.totalTokens
                        contextLimit    = $effCtxLim
                        pct             = [int]$bdC.pct
                        breakdown       = @{ system = [int]$bdC.systemTokens; history = [int]$bdC.historyTokens; rag = [int]$bdC.ragTokens; tools = 0 }
                    }
                    done = $false
                }
            }
        }

        $reqOptsIn = if ($reqObj["options"] -is [System.Collections.IDictionary]) { $reqObj["options"] } else { $null }
        $res = Invoke-CloudProviderSseCore -State $State -Provider $Provider -ModelId $ModelId -Messages $msgs -Temperature $temp -ThinkEnabled $thinkOn -RequestId $requestId -OwnerScope $OwnerScope -OnDelta $emitCb -RequestOptions $reqOptsIn
        if (-not $stBox.Disconnected) {
            if ($res.ToolCalls -and $res.ToolCalls.Count -gt 0) {
                Write-NdjsonLine -ClientStream $ClientStream -Obj @{ model = "provider:$($Provider.id):$ModelId"; message = @{ role = "assistant"; tool_calls = @($res.ToolCalls) }; done = $false }
            }
            $doneObj = @{
                model = "provider:$($Provider.id):$ModelId"
                message = @{ role = "assistant"; content = "" }
                done = $true
                done_reason = $res.DoneReason
                eval_count = $res.EvalCount
                eval_duration = $res.EvalDur
            }
            if ($res.PromptEvalCount -gt 0) { $doneObj.prompt_eval_count = [int]$res.PromptEvalCount }
            if ($res.CacheTokens -gt 0) { $doneObj.cache_tokens = [int]$res.CacheTokens }
            Write-NdjsonLine -ClientStream $ClientStream -Obj $doneObj
        }
    } catch [System.OperationCanceledException] {
        try { Write-NdjsonLine -ClientStream $ClientStream -Obj @{ error = "Cancelled by user."; done = $true } } catch {}
    } catch [System.Net.WebException] {
        $scErr = 0; $eb = ""
        if ($_.Exception.Response) {
            try { $scErr = [int]$_.Exception.Response.StatusCode } catch {}
            try {
                $es = New-Object System.IO.StreamReader($_.Exception.Response.GetResponseStream(), [System.Text.Encoding]::UTF8)
                $eb = $es.ReadToEnd(); $es.Close()
            } catch {}
        }
        $msg = Format-ProviderHttpError -StatusCode $scErr -Body $eb -Fallback $_.Exception.Message
        try { Write-NdjsonLine -ClientStream $ClientStream -Obj @{ error = $msg; done = $true } } catch {}
    } catch {
        try { Write-NdjsonLine -ClientStream $ClientStream -Obj @{ error = "Cloud provider error: $($_.Exception.Message)"; done = $true } } catch {}
    }
}

function global:Invoke-CloudAgentTurn {
    param(
        $State,
        $Provider,
        [string]$ModelId,
        [array]$Messages,
        [array]$ToolSchemas = @(),
        $Temperature = $null,
        [bool]$ThinkEnabled = $false,
        [string]$RequestId = "",
        $Run = $null,
        [int]$Step = 1,
        $RuntimeOpts = $null
    )
    $emitBox = @{ Last = [DateTime]::UtcNow }
    $thinkAcc = New-Object System.Text.StringBuilder
    $textAcc = New-Object System.Text.StringBuilder
    $cb = {
        param($td, $cd)
        if ($td) { [void]$thinkAcc.Append($td) }
        if ($cd) { [void]$textAcc.Append($cd) }
        $now = [DateTime]::UtcNow
        if ($Run -and (Get-Command Add-AgentRunEvent -ErrorAction SilentlyContinue) -and ($now - $emitBox.Last).TotalMilliseconds -ge 65) {
            $emitBox.Last = $now
            Add-AgentRunEvent -State $State -Run $Run -Type "delta" -Data @{
                thinking = $thinkAcc.ToString()
                content = $textAcc.ToString()
                step = $Step
            }
        }
    }
    $res = Invoke-CloudProviderSseCore -State $State -Provider $Provider -ModelId $ModelId -Messages $Messages -ToolSchemas $ToolSchemas -Temperature $Temperature -ThinkEnabled $ThinkEnabled -RequestId $RequestId -OwnerScope "admin" -OnDelta $cb -Run $Run -RuntimeOpts $RuntimeOpts
    if ($Run -and (Get-Command Add-AgentRunEvent -ErrorAction SilentlyContinue)) {
        Add-AgentRunEvent -State $State -Run $Run -Type "delta" -Data @{
            thinking = $res.Thinking
            content = $res.Content
            step = $Step
        }
    }
    return $res
}
