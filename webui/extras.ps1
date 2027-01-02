# Onyx — Extras Module (Windows Native OCR, URL->Workspace, 1-Click Backup/Restore, Image Generation)
# Pure PowerShell 5.1 + .NET Framework 4.8 + built-in Windows.Media.Ocr (zero Docker, zero Python, zero npm)

Add-Type -AssemblyName System.IO.Compression -ErrorAction SilentlyContinue
Add-Type -AssemblyName System.IO.Compression.FileSystem -ErrorAction SilentlyContinue

# ==============================================================================
# 1. NATIVE WINDOWS OCR (Windows.Media.Ocr + Windows.Data.Pdf)
# ==============================================================================
function global:Initialize-WinOcrTypes {
    try {
        Add-Type -AssemblyName System.Runtime.WindowsRuntime -ErrorAction Stop
        [void][Windows.Media.Ocr.OcrEngine, Windows.Foundation, ContentType=WindowsRuntime]
        [void][Windows.Data.Pdf.PdfDocument, Windows.Foundation, ContentType=WindowsRuntime]
        [void][Windows.Data.Pdf.PdfPageRenderOptions, Windows.Foundation, ContentType=WindowsRuntime]
        [void][Windows.Graphics.Imaging.BitmapDecoder, Windows.Foundation, ContentType=WindowsRuntime]
        [void][Windows.Graphics.Imaging.SoftwareBitmap, Windows.Foundation, ContentType=WindowsRuntime]
        [void][Windows.Graphics.Imaging.BitmapPixelFormat, Windows.Foundation, ContentType=WindowsRuntime]
        [void][Windows.Graphics.Imaging.BitmapAlphaMode, Windows.Foundation, ContentType=WindowsRuntime]
        [void][Windows.Storage.Streams.InMemoryRandomAccessStream, Windows.Foundation, ContentType=WindowsRuntime]
        [void][Windows.Globalization.Language, Windows.Foundation, ContentType=WindowsRuntime]
        return $true
    } catch {
        return $false
    }
}

function global:Wait-WinRtAsyncOp {
    param($Operation, [Type]$ResultType)
    $asTask = ([System.WindowsRuntimeSystemExtensions].GetMethods() | Where-Object {
        $_.Name -eq 'AsTask' -and $_.IsGenericMethod -and $_.GetParameters().Count -eq 1 -and $_.GetParameters()[0].ParameterType.Name -eq 'IAsyncOperation`1'
    }) | Select-Object -First 1
    if (-not $asTask) { throw "WinRT AsTask<T> helper unavailable." }
    $task = $asTask.MakeGenericMethod($ResultType).Invoke($null, @($Operation))
    $task.Wait()
    return $task.Result
}

function global:Wait-WinRtAsyncAction {
    param($Action)
    $asTask = ([System.WindowsRuntimeSystemExtensions].GetMethods() | Where-Object {
        $_.Name -eq 'AsTask' -and (-not $_.IsGenericMethod) -and $_.GetParameters().Count -eq 1 -and $_.GetParameters()[0].ParameterType.Name -eq 'IAsyncAction'
    }) | Select-Object -First 1
    if (-not $asTask) { throw "WinRT AsTask action helper unavailable." }
    $task = $asTask.Invoke($null, @($Action))
    $task.Wait()
}

function global:Get-WinOcrInfo {
    if (-not (Initialize-WinOcrTypes)) {
        return @{ available = $false; languages = @(); activeLanguage = ""; error = "Windows OCR is unavailable on this OS build." }
    }
    try {
        $langs = @([Windows.Media.Ocr.OcrEngine]::AvailableRecognizerLanguages | ForEach-Object { [string]$_.LanguageTag })
        $eng = [Windows.Media.Ocr.OcrEngine]::TryCreateFromUserProfileLanguages()
        if (-not $eng -and $langs.Count -gt 0) {
            $eng = [Windows.Media.Ocr.OcrEngine]::TryCreateFromLanguage([Windows.Globalization.Language]::new($langs[0]))
        }
        $active = if ($eng -and $eng.RecognizerLanguage) { [string]$eng.RecognizerLanguage.LanguageTag } else { "" }
        return @{ available = ($null -ne $eng); languages = [object[]]@($langs); activeLanguage = $active; error = $(if ($eng) { "" } else { "No Windows OCR language pack installed. Install one in Windows Settings -> Time & Language." }) }
    } catch {
        return @{ available = $false; languages = @(); activeLanguage = ""; error = $_.Exception.Message }
    }
}

function global:Invoke-WinOcrOnWinRtStream {
    param($RandomAccessStream, $Engine)
    $decoder = Wait-WinRtAsyncOp -Operation ([Windows.Graphics.Imaging.BitmapDecoder]::CreateAsync($RandomAccessStream)) -ResultType ([Windows.Graphics.Imaging.BitmapDecoder])
    $bitmap = Wait-WinRtAsyncOp -Operation ($decoder.GetSoftwareBitmapAsync()) -ResultType ([Windows.Graphics.Imaging.SoftwareBitmap])
    $workBmp = $bitmap
    if ($bitmap.BitmapPixelFormat -ne [Windows.Graphics.Imaging.BitmapPixelFormat]::Bgra8 -or $bitmap.BitmapAlphaMode -ne [Windows.Graphics.Imaging.BitmapAlphaMode]::Premultiplied) {
        $workBmp = [Windows.Graphics.Imaging.SoftwareBitmap]::Convert($bitmap, [Windows.Graphics.Imaging.BitmapPixelFormat]::Bgra8, [Windows.Graphics.Imaging.BitmapAlphaMode]::Premultiplied)
    }
    try {
        $ocrRes = Wait-WinRtAsyncOp -Operation ($Engine.RecognizeAsync($workBmp)) -ResultType ([Windows.Media.Ocr.OcrResult])
        $lines = New-Object System.Collections.ArrayList
        foreach ($ln in $ocrRes.Lines) {
            $t = ([string]$ln.Text).Trim()
            if ($t) { [void]$lines.Add($t) }
        }
        return ($lines -join "`n").Trim()
    } finally {
        if ($workBmp -and $workBmp -ne $bitmap) { try { $workBmp.Dispose() } catch {} }
        if ($bitmap) { try { $bitmap.Dispose() } catch {} }
    }
}

function global:Invoke-WinOcrImageBytes {
    param([byte[]]$Bytes)
    if (-not $Bytes -or $Bytes.Length -eq 0) { return @{ ok = $false; text = ""; pages = 0; chars = 0; lang = ""; error = "Empty image." } }
    if ($Bytes.Length -gt 20971520) { return @{ ok = $false; text = ""; pages = 0; chars = 0; lang = ""; error = "Image exceeds 20 MB limit." } }
    if (-not (Initialize-WinOcrTypes)) { return @{ ok = $false; text = ""; pages = 0; chars = 0; lang = ""; error = "Windows OCR is unavailable on this PC." } }
    $ms = $null; $ras = $null
    try {
        $eng = [Windows.Media.Ocr.OcrEngine]::TryCreateFromUserProfileLanguages()
        if (-not $eng) {
            $langs = @([Windows.Media.Ocr.OcrEngine]::AvailableRecognizerLanguages)
            if ($langs.Count -gt 0) { $eng = [Windows.Media.Ocr.OcrEngine]::TryCreateFromLanguage($langs[0]) }
        }
        if (-not $eng) { return @{ ok = $false; text = ""; pages = 0; chars = 0; lang = ""; error = "No Windows OCR language pack installed." } }
        $ms = [System.IO.MemoryStream]::new($Bytes)
        $ras = [System.IO.WindowsRuntimeStreamExtensions]::AsRandomAccessStream($ms)
        $txt = Invoke-WinOcrOnWinRtStream -RandomAccessStream $ras -Engine $eng
        return @{ ok = $true; text = $txt; pages = 1; chars = $txt.Length; lang = [string]$eng.RecognizerLanguage.LanguageTag; error = "" }
    } catch {
        return @{ ok = $false; text = ""; pages = 0; chars = 0; lang = ""; error = "OCR failed: $($_.Exception.Message)" }
    } finally {
        if ($ras) { try { $ras.Dispose() } catch {} }
        if ($ms) { try { $ms.Dispose() } catch {} }
    }
}

function global:Invoke-WinOcrPdfBytes {
    param([byte[]]$Bytes, [int]$MaxPages = 20)
    if (-not $Bytes -or $Bytes.Length -eq 0) { return @{ ok = $false; text = ""; pages = 0; chars = 0; lang = ""; error = "Empty PDF." } }
    if ($Bytes.Length -gt 20971520) { return @{ ok = $false; text = ""; pages = 0; chars = 0; lang = ""; error = "PDF exceeds 20 MB OCR limit." } }
    if (-not (Initialize-WinOcrTypes)) { return @{ ok = $false; text = ""; pages = 0; chars = 0; lang = ""; error = "Windows OCR is unavailable on this PC." } }
    $ms = $null; $ras = $null
    try {
        $eng = [Windows.Media.Ocr.OcrEngine]::TryCreateFromUserProfileLanguages()
        if (-not $eng) {
            $langs = @([Windows.Media.Ocr.OcrEngine]::AvailableRecognizerLanguages)
            if ($langs.Count -gt 0) { $eng = [Windows.Media.Ocr.OcrEngine]::TryCreateFromLanguage($langs[0]) }
        }
        if (-not $eng) { return @{ ok = $false; text = ""; pages = 0; chars = 0; lang = ""; error = "No Windows OCR language pack installed." } }
        $ms = [System.IO.MemoryStream]::new($Bytes)
        $ras = [System.IO.WindowsRuntimeStreamExtensions]::AsRandomAccessStream($ms)
        $pdfDoc = Wait-WinRtAsyncOp -Operation ([Windows.Data.Pdf.PdfDocument]::LoadFromStreamAsync($ras)) -ResultType ([Windows.Data.Pdf.PdfDocument])
        $pageCount = [int]$pdfDoc.PageCount
        $limit = [Math]::Min([Math]::Max(1, $MaxPages), $pageCount)
        $sb = New-Object System.Text.StringBuilder
        for ($i = 0; $i -lt $limit; $i++) {
            $pg = $pdfDoc.GetPage([uint32]$i)
            $pRas = $null
            try {
                $pRas = [Windows.Storage.Streams.InMemoryRandomAccessStream]::new()
                $opts = [Windows.Data.Pdf.PdfPageRenderOptions]::new()
                $opts.DestinationWidth = [uint32]1600
                Wait-WinRtAsyncAction -Action ($pg.RenderToStreamAsync($pRas, $opts))
                $pRas.Seek([uint64]0)
                $pgTxt = Invoke-WinOcrOnWinRtStream -RandomAccessStream $pRas -Engine $eng
                if ($pgTxt) {
                    [void]$sb.AppendLine("--- Page $($i + 1) ---")
                    [void]$sb.AppendLine($pgTxt)
                    [void]$sb.AppendLine()
                }
            } finally {
                if ($pRas) { try { $pRas.Dispose() } catch {} }
                if ($pg) { try { $pg.Dispose() } catch {} }
            }
        }
        $out = $sb.ToString().Trim()
        if ($pageCount -gt $limit) { $out += "`n`n...[OCR stopped at $limit of $pageCount pages]..." }
        return @{ ok = $true; text = $out; pages = $limit; totalPages = $pageCount; chars = $out.Length; lang = [string]$eng.RecognizerLanguage.LanguageTag; error = "" }
    } catch {
        return @{ ok = $false; text = ""; pages = 0; chars = 0; lang = ""; error = "PDF OCR failed: $($_.Exception.Message)" }
    } finally {
        if ($ras) { try { $ras.Dispose() } catch {} }
        if ($ms) { try { $ms.Dispose() } catch {} }
    }
}

# ==============================================================================
# 2. ADD WEB PAGE URL -> WORKSPACE (SSRF-HARDENED)
# ==============================================================================
function global:ConvertFrom-HtmlToWorkspaceText {
    param([string]$Html)
    if (-not $Html) { return @{ title = ""; text = "" } }
    $title = ""
    if ($Html -match '(?is)<title[^>]*>(.*?)</title>') {
        $title = ([System.Net.WebUtility]::HtmlDecode(($Matches[1] -replace '<[^>]+>', ' ')) -replace '\s+', ' ').Trim()
    }
    $s = $Html
    $s = [regex]::Replace($s, '(?is)<!--.*?-->', ' ')
    $s = [regex]::Replace($s, '(?is)<(script|style|noscript|svg|iframe|object|embed|head|nav|footer|aside)\b[^>]*>.*?</\1>', ' ')
    $s = [regex]::Replace($s, '(?i)<br\s*/?>', "`n")
    $s = [regex]::Replace($s, '(?i)</?(p|div|li|tr|h[1-6]|section|article|blockquote|pre)\b[^>]*>', "`n")
    $s = [regex]::Replace($s, '(?s)<[^>]+>', ' ')
    $s = [System.Net.WebUtility]::HtmlDecode($s)
    $lines = New-Object System.Collections.ArrayList
    foreach ($rawLn in ($s -split "`r?`n")) {
        $ln = ($rawLn -replace '[ \t\u00A0]+', ' ').Trim()
        if ($ln.Length -ge 2) { [void]$lines.Add($ln) }
    }
    $text = ($lines -join "`n").Trim()
    if ($text.Length -gt 250000) { $text = $text.Substring(0, 250000) + "`n...[Truncated at 250K chars]..." }
    return @{ title = $title; text = $text }
}

function global:Invoke-FetchUrlForWorkspace {
    param([string]$Url)
    $cleanUrl = ([string]$Url).Trim()
    if ([string]::IsNullOrWhiteSpace($cleanUrl) -or ($cleanUrl -notmatch '^https?://')) {
        return @{ ok = $false; error = "Invalid URL: must start with http:// or https://" }
    }
    $currentUrl = $cleanUrl
    for ($hop = 0; $hop -le 5; $hop++) {
        $chk = Test-SafePublicUrl -Url $currentUrl
        if (-not $chk.Safe) {
            return @{ ok = $false; error = "$(if ($hop -gt 0) { 'Redirect blocked: ' } else { 'URL blocked: ' })$($chk.Reason)" }
        }
        $resp = $null
        try {
            $req = [System.Net.HttpWebRequest]::Create($chk.Uri)
            $req.Method = "GET"
            $req.UserAgent = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36"
            $req.Accept = "text/html,text/plain,text/markdown,application/xhtml+xml;q=0.9,*/*;q=0.1"
            $req.AllowAutoRedirect = $false
            $req.Timeout = 15000
            $req.ReadWriteTimeout = 15000
            $resp = $req.GetResponse()
            $code = [int]$resp.StatusCode
            if ($code -in @(301, 302, 303, 307, 308)) {
                $loc = [string]$resp.Headers["Location"]
                $resp.Close()
                if (-not $loc) { return @{ ok = $false; error = "Redirect missing Location header." } }
                $currentUrl = ([uri]::new($chk.Uri, $loc)).AbsoluteUri
                continue
            }
            $ct = [string]$resp.ContentType
            if ($ct -and ($ct -match '(?i)^(?:image|audio|video|application/octet-stream|application/pdf|application/zip|font)/')) {
                $resp.Close()
                return @{ ok = $false; error = "Unsupported content type ($ct). Upload documents directly instead." }
            }
            $rs = $resp.GetResponseStream()
            $ms = [System.IO.MemoryStream]::new()
            $buf = New-Object byte[] 16384
            while ($ms.Length -lt 1572864) {
                $n = $rs.Read($buf, 0, $buf.Length)
                if ($n -le 0) { break }
                $ms.Write($buf, 0, $n)
            }
            $rawBytes = $ms.ToArray()
            $ms.Dispose()
            $resp.Close()
            $rawText = [System.Text.Encoding]::UTF8.GetString($rawBytes)
            $isHtml = ($ct -match '(?i)html' -or $rawText -match '(?i)<html|<body|<p\b|<div\b')
            if ($isHtml) {
                $parsed = ConvertFrom-HtmlToWorkspaceText -Html $rawText
                $finalText = $parsed.text
                $pageTitle = $parsed.title
            } else {
                $finalText = $rawText.Trim()
                $pageTitle = ""
            }
            if ([string]::IsNullOrWhiteSpace($finalText)) {
                return @{ ok = $false; error = "Page returned no readable text (it may require JavaScript or login)." }
            }
            $uriHost = $chk.Uri.Host
            $labelBase = if ($pageTitle) { $pageTitle } else { ($uriHost + $chk.Uri.AbsolutePath) }
            $safeLabel = ($labelBase -replace '[\\/:*?"<>|\r\n]+', ' ').Trim()
            if ($safeLabel.Length -gt 70) { $safeLabel = $safeLabel.Substring(0, 70).Trim() }
            if (-not $safeLabel) { $safeLabel = $uriHost }
            $docFileName = "$safeLabel.md"
            $header = "# $(if ($pageTitle) { $pageTitle } else { $uriHost })`nSource: $currentUrl`n`n"
            return @{ ok = $true; title = $safeLabel; fileName = $docFileName; url = $currentUrl; text = ($header + $finalText) }
        } catch [System.Net.WebException] {
            if ($_.Exception.Response) {
                $rErr = [System.Net.HttpWebResponse]$_.Exception.Response
                $cErr = [int]$rErr.StatusCode
                if ($cErr -in @(301, 302, 303, 307, 308)) {
                    $loc = [string]$rErr.Headers["Location"]
                    $rErr.Close()
                    if (-not $loc) { return @{ ok = $false; error = "Redirect missing Location header." } }
                    $currentUrl = ([uri]::new($chk.Uri, $loc)).AbsoluteUri
                    continue
                }
                $rErr.Close()
                return @{ ok = $false; error = "HTTP $cErr fetching URL." }
            }
            return @{ ok = $false; error = "Failed to fetch URL: $($_.Exception.Message)" }
        } catch {
            return @{ ok = $false; error = "Failed to fetch URL: $($_.Exception.Message)" }
        } finally {
            if ($resp) { try { $resp.Close() } catch {} }
        }
    }
    return @{ ok = $false; error = "Too many redirects." }
}

function global:Add-WorkspaceUrl {
    param($State, [string]$WorkspaceId, [string]$Url, [bool]$Force = $false)
    $fetched = Invoke-FetchUrlForWorkspace -Url $Url
    if (-not $fetched.ok) { return $fetched }
    $bytes = [System.Text.Encoding]::UTF8.GetBytes([string]$fetched.text)
    $res = Add-WorkspaceDocument -State $State -WorkspaceId $WorkspaceId -FileName ([string]$fetched.fileName) -Bytes $bytes -Force $Force -SourceUrl ([string]$fetched.url)
    if ($res.ok -and $res.doc) { $res.doc.url = [string]$fetched.url }
    return $res
}

# ==============================================================================
# 3. 1-CLICK BACKUP & RESTORE (.zip)
# ==============================================================================
function global:Protect-OnyxFileIfPossible {
    param([string]$FilePath)
    if (-not $FilePath -or -not (Test-Path -LiteralPath $FilePath)) { return }
    if (Get-Command Protect-PrivateFileAcl -ErrorAction SilentlyContinue) {
        Protect-PrivateFileAcl $FilePath
    } else {
        try {
            $acl = New-Object System.Security.AccessControl.FileSecurity
            $acl.SetAccessRuleProtection($true, $false)
            $me = [System.Security.Principal.WindowsIdentity]::GetCurrent().User
            $sysSid = New-Object System.Security.Principal.SecurityIdentifier([System.Security.Principal.WellKnownSidType]::LocalSystemSid, $null)
            $acl.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule($me, "FullControl", "Allow")))
            $acl.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule($sysSid, "FullControl", "Allow")))
            [System.IO.File]::SetAccessControl($FilePath, $acl)
        } catch {}
    }
}

function global:Add-ZipEntryBytes {
    param($Zip, [string]$EntryPath, [byte[]]$Bytes)
    if (-not $Bytes) { return }
    $norm = ($EntryPath -replace '\\', '/').TrimStart('/')
    $entry = $Zip.CreateEntry($norm, [System.IO.Compression.CompressionLevel]::Optimal)
    $es = $entry.Open()
    try { $es.Write($Bytes, 0, $Bytes.Length) } finally { $es.Dispose() }
}

function global:New-OnyxBackupZipBytes {
    param($State, [bool]$IncludeSecrets = $false)
    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    $dataDir = $State.DataDir
    $ms = [System.IO.MemoryStream]::new()
    $counts = @{ chats = 0; workspaces = 0; prompts = 0; providers = 0; notes = 0 }
    $zip = $null
    try {
        $zip = New-Object System.IO.Compression.ZipArchive($ms, [System.IO.Compression.ZipArchiveMode]::Create, $true)
        # Non-secret top-level configs
        foreach ($fn in @("settings.json", "prompts.json", "chats.json", "memories.json", "arena.json", "llama_server.json")) {
            $fp = Join-Path $dataDir $fn
            if (Test-Path -LiteralPath $fp) {
                $b = [System.IO.File]::ReadAllBytes($fp)
                Add-ZipEntryBytes -Zip $zip -EntryPath $fn -Bytes $b
                if ($fn -eq "prompts.json") {
                    try { $pl = ConvertFrom-JsonLarge -JsonText ($utf8NoBom.GetString($b) -replace "^\uFEFF", ""); $counts.prompts = @($pl).Count } catch {}
                }
            }
        }
        # Providers (strip apiKey & custom headers unless IncludeSecrets=$true)
        if ($State.ProvidersFile -and (Test-Path -LiteralPath $State.ProvidersFile)) {
            $prRaw = ([System.IO.File]::ReadAllText($State.ProvidersFile, [System.Text.Encoding]::UTF8) -replace "^\uFEFF", "").Trim()
            if ($prRaw) {
                if ($IncludeSecrets) {
                    Add-ZipEntryBytes -Zip $zip -EntryPath "providers.json" -Bytes ($utf8NoBom.GetBytes($prRaw))
                    try { $counts.providers = @(ConvertFrom-JsonLarge -JsonText $prRaw).Count } catch {}
                } else {
                    try {
                        $prList = @(Get-ProvidersConfig -State $State -MaskSecrets $false)
                        $safeList = New-Object System.Collections.ArrayList
                        foreach ($p in $prList) {
                            $safeHdrs = @{}
                            if ($p.headers -is [System.Collections.IDictionary]) {
                                foreach ($hk in $p.headers.Keys) { $safeHdrs[[string]$hk] = "" }
                            }
                            [void]$safeList.Add(@{
                                id = $p.id; name = $p.name; kind = $p.kind; baseUrl = $p.baseUrl
                                enabled = [bool]$p.enabled; timeoutSec = $p.timeoutSec
                                apiKey = ""; headers = $safeHdrs; models = [object[]]@($p.models)
                            })
                        }
                        $counts.providers = $safeList.Count
                        $safeJson = if ($safeList.Count -eq 0) { "[]" } else { ConvertTo-JsonLarge -InputObject ([object[]]@($safeList.ToArray())) }
                        Add-ZipEntryBytes -Zip $zip -EntryPath "providers.json" -Bytes ($utf8NoBom.GetBytes($safeJson))
                    } catch {}
                }
            }
        }
        # Image generation config (strip apiKey unless IncludeSecrets=$true)
        if ($State.ImageGenFile -and (Test-Path -LiteralPath $State.ImageGenFile)) {
            try {
                $ig = Get-ImageGenConfig -State $State -MaskSecrets $false
                if (-not $IncludeSecrets) { $ig.apiKey = "" }
                Add-ZipEntryBytes -Zip $zip -EntryPath "image_gen.json" -Bytes ($utf8NoBom.GetBytes((ConvertTo-JsonLarge -InputObject $ig)))
            } catch {}
        }
        # Secret configs (only if explicitly opted in)
        if ($IncludeSecrets) {
            foreach ($sfn in @("mcp_servers.json", "users.json", "guest_config.json", "admin_pin.txt")) {
                $sfp = Join-Path $dataDir $sfn
                if (Test-Path -LiteralPath $sfp) {
                    Add-ZipEntryBytes -Zip $zip -EntryPath $sfn -Bytes ([System.IO.File]::ReadAllBytes($sfp))
                }
            }
        }
        # Chats folder
        if ($State.ChatsDir -and (Test-Path -LiteralPath $State.ChatsDir)) {
            foreach ($cf in @(Get-ChildItem -LiteralPath $State.ChatsDir -Filter "*.json" -File -ErrorAction SilentlyContinue)) {
                Add-ZipEntryBytes -Zip $zip -EntryPath "chats/$($cf.Name)" -Bytes ([System.IO.File]::ReadAllBytes($cf.FullName))
                $counts.chats++
            }
        }
        # Workspaces folder (metadata + indexes)
        if ($State.WorkspacesDir -and (Test-Path -LiteralPath $State.WorkspacesDir)) {
            $wRootFull = [System.IO.Path]::GetFullPath($State.WorkspacesDir).TrimEnd('\')
            foreach ($wf in @(Get-ChildItem -LiteralPath $wRootFull -Recurse -File -ErrorAction SilentlyContinue)) {
                $rel = $wf.FullName.Substring($wRootFull.Length).TrimStart('\') -replace '\\', '/'
                if ($rel -match '\.tmp\.') { continue }
                Add-ZipEntryBytes -Zip $zip -EntryPath "workspaces/$rel" -Bytes ([System.IO.File]::ReadAllBytes($wf.FullName))
                if ($rel -eq "workspaces.json") {
                    try { $counts.workspaces = @(ConvertFrom-JsonLarge -JsonText ([System.IO.File]::ReadAllText($wf.FullName, [System.Text.Encoding]::UTF8) -replace "^\uFEFF", "")).Count } catch {}
                }
            }
        }
        # Agent notes
        if ($State.AgentNotesDir -and (Test-Path -LiteralPath $State.AgentNotesDir)) {
            foreach ($nf in @(Get-ChildItem -LiteralPath $State.AgentNotesDir -Filter "*.md" -File -ErrorAction SilentlyContinue)) {
                Add-ZipEntryBytes -Zip $zip -EntryPath "agent_notes/$($nf.Name)" -Bytes ([System.IO.File]::ReadAllBytes($nf.FullName))
                $counts.notes++
            }
        }
        # Manifest
        $manifest = @{
            app = "onyx"
            version = [string]$State.AppVersion
            createdUtc = [DateTime]::UtcNow.ToString("o")
            includeSecrets = $IncludeSecrets
            counts = $counts
        }
        Add-ZipEntryBytes -Zip $zip -EntryPath "manifest.json" -Bytes ($utf8NoBom.GetBytes((ConvertTo-JsonLarge -InputObject $manifest)))
        $zip.Dispose()
        $zip = $null
        return @{ ok = $true; bytes = $ms.ToArray(); manifest = $manifest; fileName = "onyx-backup-$((Get-Date).ToString('yyyyMMdd-HHmm')).zip" }
    } catch {
        return @{ ok = $false; bytes = $null; error = "Backup export failed: $($_.Exception.Message)" }
    } finally {
        if ($zip) { try { $zip.Dispose() } catch {} }
        $ms.Dispose()
    }
}

function global:Restore-OnyxBackupZipBytes {
    param($State, [byte[]]$Bytes)
    if (-not $Bytes -or $Bytes.Length -eq 0) { return @{ ok = $false; error = "Empty backup archive." } }
    if ($Bytes.Length -gt 52428800) { return @{ ok = $false; error = "Backup exceeds 50 MB limit." } }
    $dataFull = [System.IO.Path]::GetFullPath($State.DataDir).TrimEnd('\') + '\'
    $ms = [System.IO.MemoryStream]::new($Bytes)
    $zip = $null
    try {
        $zip = New-Object System.IO.Compression.ZipArchive($ms, [System.IO.Compression.ZipArchiveMode]::Read)
        $manEntry = $zip.GetEntry("manifest.json")
        if (-not $manEntry) { return @{ ok = $false; error = "Invalid Onyx backup (missing manifest.json)." } }
        $sr = New-Object System.IO.StreamReader($manEntry.Open(), [System.Text.Encoding]::UTF8)
        $man = ConvertFrom-JsonLarge -JsonText $sr.ReadToEnd(); $sr.Close()
        if (-not $man -or [string]$man["app"] -ne "onyx") {
            return @{ ok = $false; error = "Archive is not a valid Onyx backup." }
        }

        # Pre-restore safety backup of top-level data files
        $preDir = Join-Path $State.DataDir ("backup\pre_restore_" + (Get-Date).ToString("yyyyMMdd_HHmmss"))
        New-Item -ItemType Directory -Path $preDir -Force | Out-Null
        foreach ($bf in @("settings.json","prompts.json","chats.json","memories.json","arena.json","llama_server.json","providers.json","image_gen.json","users.json","guest_config.json","mcp_servers.json","admin_pin.txt")) {
            $bp = Join-Path $State.DataDir $bf
            if (Test-Path -LiteralPath $bp) { Copy-Item -LiteralPath $bp -Destination (Join-Path $preDir $bf) -Force }
        }

        $allowedTop = @("settings.json","prompts.json","chats.json","memories.json","arena.json","llama_server.json","providers.json","image_gen.json","mcp_servers.json","users.json","guest_config.json","admin_pin.txt")
        $secretFiles = @("providers.json","image_gen.json","mcp_servers.json","users.json","guest_config.json","admin_pin.txt")
        $restoredCount = 0
        $skippedCount = 0
        $hasChatsDir = $false

        foreach ($entry in $zip.Entries) {
            if ([string]::IsNullOrEmpty($entry.Name)) { continue }
            $rel = ($entry.FullName -replace '\\', '/').TrimStart('/')
            if ($rel -eq "manifest.json") { continue }
            if ($rel -match '\.\.|:' -or $entry.Length -gt 26214400) { $skippedCount++; continue }
            $allowed = ($rel -in $allowedTop) -or
                       ($rel -match '^chats/[a-zA-Z0-9._-]+\.json$') -or
                       ($rel -match '^workspaces/(workspaces\.json|[a-zA-Z0-9_-]+/[a-zA-Z0-9._-]+\.json)$') -or
                       ($rel -match '^agent_notes/[a-zA-Z0-9._-]+\.md$')
            if (-not $allowed) { $skippedCount++; continue }

            $dest = [System.IO.Path]::GetFullPath((Join-Path $State.DataDir ($rel -replace '/', '\')))
            if (-not $dest.StartsWith($dataFull, [System.StringComparison]::OrdinalIgnoreCase)) { $skippedCount++; continue }
            $parent = Split-Path -Parent $dest
            if (-not (Test-Path -LiteralPath $parent)) { New-Item -ItemType Directory -Path $parent -Force | Out-Null }
            $tmp = "$dest.tmp.$([guid]::NewGuid().ToString('N').Substring(0,6))"
            $inS = $entry.Open()
            try {
                $outS = [System.IO.File]::Create($tmp)
                try { $inS.CopyTo($outS) } finally { $outS.Dispose() }
            } finally { $inS.Dispose() }
            Move-Item -LiteralPath $tmp -Destination $dest -Force
            if ($rel -in $secretFiles) { Protect-OnyxFileIfPossible -FilePath $dest }
            if ($rel -like "chats/*") { $hasChatsDir = $true }
            $restoredCount++
        }

        # Refresh in-memory caches so restored values take effect immediately
        $State.CachedAdminPin = ""
        $State.CachedGuestPin = ""
        if ($State.ProviderModelsCache) { $State.ProviderModelsCache.Clear() }
        if ($State.RepoMapCache) { $State.RepoMapCache.Clear() }
        if ($State.ContainsKey("ModelShowCache") -and $State.ModelShowCache) { $State.ModelShowCache.Clear() }

        return @{ ok = $true; restored = $restoredCount; skipped = $skippedCount; backupVersion = [string]$man["version"]; hasChats = $hasChatsDir }
    } catch {
        return @{ ok = $false; error = "Backup restore failed: $($_.Exception.Message)" }
    } finally {
        if ($zip) { try { $zip.Dispose() } catch {} }
        $ms.Dispose()
    }
}

# ==============================================================================
# 4. IMAGE GENERATION (OpenAI-compatible / Saved Provider / A1111 / ComfyUI)
# ==============================================================================
function global:Get-DefaultImageGenConfig {
    return @{
        enabled = $false
        mode = "openai"
        providerId = ""
        baseUrl = "https://api.openai.com/v1"
        apiKey = ""
        hasKey = $false
        model = "gpt-image-1"
        size = "1024x1024"
    }
}

function global:Get-ImageGenConfig {
    param($State, [bool]$MaskSecrets = $true)
    $def = Get-DefaultImageGenConfig
    if (-not $State -or -not $State.ImageGenFile -or -not (Test-Path -LiteralPath $State.ImageGenFile)) { return $def }
    $lk = if ($State.ImageGenLock) { $State.ImageGenLock } else { $State.SettingsLock }
    [System.Threading.Monitor]::Enter($lk)
    try {
        $raw = ([System.IO.File]::ReadAllText($State.ImageGenFile, [System.Text.Encoding]::UTF8) -replace "^\uFEFF", "").Trim()
        if (-not $raw) { return $def }
        $p = ConvertFrom-JsonLarge -JsonText $raw
        if (-not ($p -is [System.Collections.IDictionary])) { return $def }
        $mode = if ($p["mode"] -in @("provider","openai","a1111","comfyui")) { [string]$p["mode"] } else { "openai" }
        $rawKey = if ($p.ContainsKey("apiKey") -and $p["apiKey"]) { [string]$p["apiKey"] } else { "" }
        $sz = if ($p["size"] -in @("512x512","768x768","1024x1024","1024x1792","1792x1024")) { [string]$p["size"] } else { "1024x1024" }
        return @{
            enabled = if ($p.ContainsKey("enabled")) { [bool]$p["enabled"] } else { $false }
            mode = $mode
            providerId = if ($p["providerId"]) { ([string]$p["providerId"]).Trim() } else { "" }
            baseUrl = if ($p["baseUrl"]) { ([string]$p["baseUrl"]).Trim().TrimEnd('/') } else { "https://api.openai.com/v1" }
            model = if ($p.ContainsKey("model") -and $null -ne $p["model"]) { ([string]$p["model"]).Trim() } elseif ($mode -in @("provider","openai")) { "gpt-image-1" } else { "" }
            size = $sz
            hasKey = ($rawKey.Length -gt 0)
            apiKey = if ($MaskSecrets) { if ($rawKey.Length -gt 0) { "••••••" } else { "" } } else { $rawKey }
        }
    } catch { return $def } finally { [System.Threading.Monitor]::Exit($lk) }
}

function global:Test-ImageGenEndpointUrl {
    param([string]$Url)
    if ([string]::IsNullOrWhiteSpace($Url)) { return $false }
    $u = $Url.Trim()
    if ($u -notmatch '^https?://' -or $u -match '\s') { return $false }
    try {
        $uri = [uri]$u
        $h = $uri.DnsSafeHost.ToLowerInvariant()
        # Allow localhost/LAN for local A1111/ComfyUI, always block cloud metadata endpoints
        if ($h -eq "169.254.169.254" -or $h -eq "metadata.google.internal") { return $false }
        return ($uri.Scheme -in @("http", "https") -and -not [string]::IsNullOrWhiteSpace($h))
    } catch { return $false }
}

function global:Save-ImageGenConfig {
    param($State, $Cfg)
    if (-not $State -or -not $State.ImageGenFile) { return @{ ok = $false; error = "Image generation storage unavailable." } }
    $mode = if ($Cfg -and $Cfg["mode"] -in @("provider","openai","a1111","comfyui")) { [string]$Cfg["mode"] } else { "openai" }
    $defUrl = switch ($mode) { "a1111" { "http://127.0.0.1:7860" } "comfyui" { "http://127.0.0.1:8188" } default { "https://api.openai.com/v1" } }
    $baseUrl = if ($Cfg -and $Cfg["baseUrl"]) { ([string]$Cfg["baseUrl"]).Trim().TrimEnd('/') } else { $defUrl }
    if ($mode -ne "provider" -and -not (Test-ImageGenEndpointUrl -Url $baseUrl)) {
        return @{ ok = $false; error = "Invalid Image Generation base URL (http:// or https:// required; metadata IPs blocked)." }
    }
    $sz = if ($Cfg -and $Cfg["size"] -in @("512x512","768x768","1024x1024","1024x1792","1792x1024")) { [string]$Cfg["size"] } else { "1024x1024" }
    $existing = Get-ImageGenConfig -State $State -MaskSecrets $false
    $inKey = if ($Cfg -and $Cfg.ContainsKey("apiKey") -and $null -ne $Cfg["apiKey"]) { ([string]$Cfg["apiKey"]).Trim() } else { "" }
    $finalKey = if ($inKey -eq "••••••" -or ($inKey -eq "" -and $existing.hasKey -and (-not ($Cfg.ContainsKey("clearKey") -and $Cfg["clearKey"])))) {
        [string]$existing.apiKey
    } else { $inKey }

    $rec = @{
        enabled = if ($Cfg -and $Cfg.ContainsKey("enabled")) { [bool]$Cfg["enabled"] } else { $false }
        mode = $mode
        providerId = if ($Cfg -and $Cfg["providerId"]) { ([string]$Cfg["providerId"]).Trim() } else { "" }
        baseUrl = $baseUrl
        apiKey = $finalKey
        model = if ($Cfg -and $Cfg["model"]) { ([string]$Cfg["model"]).Trim() } else { $(if ($mode -in @("provider","openai")) { "gpt-image-1" } else { "" }) }
        size = $sz
    }
    $lk = if ($State.ImageGenLock) { $State.ImageGenLock } else { $State.SettingsLock }
    [System.Threading.Monitor]::Enter($lk)
    try {
        $tmp = "$($State.ImageGenFile).tmp.$([System.Threading.Thread]::CurrentThread.ManagedThreadId)"
        [System.IO.File]::WriteAllText($tmp, (ConvertTo-JsonLarge -InputObject $rec), (New-Object System.Text.UTF8Encoding($false)))
        Move-Item -LiteralPath $tmp -Destination $State.ImageGenFile -Force
        Protect-OnyxFileIfPossible -FilePath $State.ImageGenFile
    } finally { [System.Threading.Monitor]::Exit($lk) }
    return @{ ok = $true; config = (Get-ImageGenConfig -State $State -MaskSecrets $true) }
}

function global:Resolve-EffectiveImageGenTarget {
    param($State, $Cfg)
    if ($Cfg.mode -eq "provider" -and $Cfg.providerId -and (Get-Command Get-ProviderById -ErrorAction SilentlyContinue)) {
        $prov = Get-ProviderById -State $State -ProviderId $Cfg.providerId -MaskSecrets $false
        if (-not $prov) { return @{ ok = $false; error = "Selected provider '$($Cfg.providerId)' was not found." } }
        return @{ ok = $true; kind = "openai"; baseUrl = ([string]$prov.baseUrl).TrimEnd('/'); apiKey = [string]$prov.apiKey; model = $Cfg.model; size = $Cfg.size; headers = $prov.headers }
    }
    return @{ ok = $true; kind = $Cfg.mode; baseUrl = ([string]$Cfg.baseUrl).TrimEnd('/'); apiKey = [string]$Cfg.apiKey; model = $Cfg.model; size = $Cfg.size; headers = @{} }
}

function global:Test-ImageGenConnection {
    param($State, $OverrideCfg = $null)
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $cfg = if ($OverrideCfg) {
        $saved = Get-ImageGenConfig -State $State -MaskSecrets $false
        $kIn = if ($OverrideCfg.ContainsKey("apiKey") -and $OverrideCfg["apiKey"]) { ([string]$OverrideCfg["apiKey"]).Trim() } else { "" }
        if ($kIn -eq "••••••" -or ($kIn -eq "" -and $saved.hasKey)) { $kIn = $saved.apiKey }
        @{
            enabled = $true
            mode = if ($OverrideCfg["mode"] -in @("provider","openai","a1111","comfyui")) { [string]$OverrideCfg["mode"] } else { $saved.mode }
            providerId = if ($OverrideCfg["providerId"]) { [string]$OverrideCfg["providerId"] } else { $saved.providerId }
            baseUrl = if ($OverrideCfg["baseUrl"]) { ([string]$OverrideCfg["baseUrl"]).Trim().TrimEnd('/') } else { $saved.baseUrl }
            apiKey = $kIn
            model = if ($OverrideCfg["model"]) { [string]$OverrideCfg["model"] } else { $saved.model }
            size = if ($OverrideCfg["size"]) { [string]$OverrideCfg["size"] } else { $saved.size }
        }
    } else {
        Get-ImageGenConfig -State $State -MaskSecrets $false
    }
    $tgt = Resolve-EffectiveImageGenTarget -State $State -Cfg $cfg
    if (-not $tgt.ok) { return @{ ok = $false; ms = 0; error = $tgt.error } }
    if (-not (Test-ImageGenEndpointUrl -Url $tgt.baseUrl)) { return @{ ok = $false; ms = 0; error = "Invalid base URL." } }

    $testUrl = switch ($tgt.kind) {
        "a1111"   { "$($tgt.baseUrl)/sdapi/v1/sd-models" }
        "comfyui" { "$($tgt.baseUrl)/system_stats" }
        default   { "$($tgt.baseUrl)/models" }
    }
    $resp = $null
    try {
        $req = [System.Net.HttpWebRequest]::Create($testUrl)
        $req.Method = "GET"; $req.Timeout = 8000; $req.ReadWriteTimeout = 8000
        if ($tgt.kind -eq "openai" -and $tgt.apiKey) { $req.Headers.Add("Authorization", "Bearer $($tgt.apiKey)") }
        $resp = $req.GetResponse()
        $sr = New-Object System.IO.StreamReader($resp.GetResponseStream(), [System.Text.Encoding]::UTF8)
        $raw = $sr.ReadToEnd(); $sr.Close(); $resp.Close()
        $sw.Stop()
        $detail = switch ($tgt.kind) {
            "a1111"   { try { "A1111/Forge ready ($(@(ConvertFrom-JsonLarge -JsonText $raw).Count) checkpoints)" } catch { "A1111/Forge reachable" } }
            "comfyui" { "ComfyUI ready" }
            default   { "OpenAI-compatible endpoint reachable" }
        }
        return @{ ok = $true; ms = [int]$sw.ElapsedMilliseconds; message = $detail; error = "" }
    } catch [System.Net.WebException] {
        $sw.Stop()
        $sc = 0; $eb = ""
        if ($_.Exception.Response) {
            $sc = [int]$_.Exception.Response.StatusCode
            try { $sr = New-Object System.IO.StreamReader($_.Exception.Response.GetResponseStream(), [System.Text.Encoding]::UTF8); $eb = $sr.ReadToEnd(); $sr.Close() } catch {}
            $_.Exception.Response.Close()
        }
        $msg = if (Get-Command Format-ProviderHttpError -ErrorAction SilentlyContinue) { Format-ProviderHttpError -StatusCode $sc -Body $eb -Fallback $_.Exception.Message } else { "HTTP ${sc}: $($_.Exception.Message)" }
        return @{ ok = $false; ms = [int]$sw.ElapsedMilliseconds; error = $msg }
    } catch {
        $sw.Stop()
        return @{ ok = $false; ms = [int]$sw.ElapsedMilliseconds; error = $_.Exception.Message }
    } finally { if ($resp) { try { $resp.Close() } catch {} } }
}

function global:Invoke-ImageGeneration {
    param($State, [string]$Prompt, [string]$SizeOverride = "")
    $cleanPrompt = ([string]$Prompt).Trim()
    if (-not $cleanPrompt) { return @{ ok = $false; error = "Image prompt is empty." } }
    if ($cleanPrompt.Length -gt 2000) { $cleanPrompt = $cleanPrompt.Substring(0, 2000) }
    $cfg = Get-ImageGenConfig -State $State -MaskSecrets $false
    if (-not $cfg.enabled) { return @{ ok = $false; error = "Image generation is disabled. Enable it in Settings -> Providers -> Image Generation." } }
    $tgt = Resolve-EffectiveImageGenTarget -State $State -Cfg $cfg
    if (-not $tgt.ok) { return @{ ok = $false; error = $tgt.error } }
    if (-not (Test-ImageGenEndpointUrl -Url $tgt.baseUrl)) { return @{ ok = $false; error = "Invalid Image Generation base URL." } }
    $sz = if ($SizeOverride -in @("512x512","768x768","1024x1024","1024x1792","1792x1024")) { $SizeOverride } else { $cfg.size }
    $parts = $sz -split 'x'
    $w = [int]$parts[0]; $h = [int]$parts[1]
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $imgBytes = $null; $ext = "png"

    try {
        if ($tgt.kind -eq "a1111") {
            $bodyObj = @{ prompt = $cleanPrompt; width = $w; height = $h; steps = 24; cfg_scale = 7 }
            $req = [System.Net.HttpWebRequest]::Create("$($tgt.baseUrl)/sdapi/v1/txt2img")
            $req.Method = "POST"; $req.ContentType = "application/json"; $req.Timeout = 120000; $req.ReadWriteTimeout = 120000
            $jb = [System.Text.Encoding]::UTF8.GetBytes((ConvertTo-JsonLarge -InputObject $bodyObj))
            $req.ContentLength = $jb.Length
            $rs = $req.GetRequestStream(); $rs.Write($jb, 0, $jb.Length); $rs.Close()
            $resp = $req.GetResponse()
            $sr = New-Object System.IO.StreamReader($resp.GetResponseStream(), [System.Text.Encoding]::UTF8)
            $data = ConvertFrom-JsonLarge -JsonText $sr.ReadToEnd(); $sr.Close(); $resp.Close()
            if (-not $data -or -not $data["images"] -or @($data["images"]).Count -eq 0) { return @{ ok = $false; error = "A1111/Forge returned no image." } }
            $b64 = ([string]@($data["images"])[0]) -replace '^data:image/[^;]+;base64,', ''
            $imgBytes = [Convert]::FromBase64String($b64)
        } elseif ($tgt.kind -eq "comfyui") {
            $ckpt = $tgt.model
            if (-not $ckpt) {
                $oiReq = [System.Net.HttpWebRequest]::Create("$($tgt.baseUrl)/object_info/CheckpointLoaderSimple")
                $oiReq.Timeout = 8000
                $oiResp = $oiReq.GetResponse()
                $srO = New-Object System.IO.StreamReader($oiResp.GetResponseStream(), [System.Text.Encoding]::UTF8)
                $oi = ConvertFrom-JsonLarge -JsonText $srO.ReadToEnd(); $srO.Close(); $oiResp.Close()
                try { $ckpt = [string]$oi["CheckpointLoaderSimple"]["input"]["required"]["ckpt_name"][0][0] } catch {}
                if (-not $ckpt) { return @{ ok = $false; error = "No checkpoint found in ComfyUI. Specify a checkpoint name in Image Generation settings." } }
            }
            $seed = [int](Get-Random -Minimum 1 -Maximum 2147483000)
            $wf = @{
                prompt = @{
                    "3" = @{ class_type = "KSampler"; inputs = @{ seed = $seed; steps = 20; cfg = 7.0; sampler_name = "euler"; scheduler = "normal"; denoise = 1.0; model = @("4", 0); positive = @("6", 0); negative = @("7", 0); latent_image = @("5", 0) } }
                    "4" = @{ class_type = "CheckpointLoaderSimple"; inputs = @{ ckpt_name = $ckpt } }
                    "5" = @{ class_type = "EmptyLatentImage"; inputs = @{ width = $w; height = $h; batch_size = 1 } }
                    "6" = @{ class_type = "CLIPTextEncode"; inputs = @{ text = $cleanPrompt; clip = @("4", 1) } }
                    "7" = @{ class_type = "CLIPTextEncode"; inputs = @{ text = "blurry, low quality, watermark"; clip = @("4", 1) } }
                    "8" = @{ class_type = "VAEDecode"; inputs = @{ samples = @("3", 0); vae = @("4", 2) } }
                    "9" = @{ class_type = "SaveImage"; inputs = @{ filename_prefix = "onyx"; images = @("8", 0) } }
                }
            }
            $req = [System.Net.HttpWebRequest]::Create("$($tgt.baseUrl)/prompt")
            $req.Method = "POST"; $req.ContentType = "application/json"; $req.Timeout = 15000
            $jb = [System.Text.Encoding]::UTF8.GetBytes((ConvertTo-JsonLarge -InputObject $wf))
            $req.ContentLength = $jb.Length
            $rs = $req.GetRequestStream(); $rs.Write($jb, 0, $jb.Length); $rs.Close()
            $resp = $req.GetResponse()
            $sr = New-Object System.IO.StreamReader($resp.GetResponseStream(), [System.Text.Encoding]::UTF8)
            $queued = ConvertFrom-JsonLarge -JsonText $sr.ReadToEnd(); $sr.Close(); $resp.Close()
            $pidC = [string]$queued["prompt_id"]
            if (-not $pidC) { return @{ ok = $false; error = "ComfyUI did not return a prompt_id." } }

            $imgMeta = $null
            $deadline = [DateTime]::UtcNow.AddSeconds(90)
            while ([DateTime]::UtcNow -lt $deadline) {
                Start-Sleep -Milliseconds 600
                $hReq = [System.Net.HttpWebRequest]::Create("$($tgt.baseUrl)/history/$pidC")
                $hReq.Timeout = 8000
                $hResp = $hReq.GetResponse()
                $srH = New-Object System.IO.StreamReader($hResp.GetResponseStream(), [System.Text.Encoding]::UTF8)
                $hj = ConvertFrom-JsonLarge -JsonText $srH.ReadToEnd(); $srH.Close(); $hResp.Close()
                if ($hj -is [System.Collections.IDictionary] -and $hj.ContainsKey($pidC)) {
                    $outs = $hj[$pidC]["outputs"]
                    if ($outs -is [System.Collections.IDictionary]) {
                        foreach ($nk in $outs.Keys) {
                            $imgs = $outs[$nk]["images"]
                            if ($imgs -and @($imgs).Count -gt 0) { $imgMeta = @($imgs)[0]; break }
                        }
                    }
                    if ($imgMeta) { break }
                }
            }
            if (-not $imgMeta) { return @{ ok = $false; error = "ComfyUI timed out waiting for rendered image." } }
            $fnQ = [uri]::EscapeDataString([string]$imgMeta["filename"])
            $sfQ = [uri]::EscapeDataString([string]$imgMeta["subfolder"])
            $tyQ = [uri]::EscapeDataString($(if ($imgMeta["type"]) { [string]$imgMeta["type"] } else { "output" }))
            $vReq = [System.Net.HttpWebRequest]::Create("$($tgt.baseUrl)/view?filename=$fnQ&subfolder=$sfQ&type=$tyQ")
            $vReq.Timeout = 20000
            $vResp = $vReq.GetResponse()
            $vms = [System.IO.MemoryStream]::new()
            $vResp.GetResponseStream().CopyTo($vms); $vResp.Close()
            $imgBytes = $vms.ToArray(); $vms.Dispose()
            $tgt.model = $ckpt
        } else {
            # OpenAI / OpenAI-compatible Images API
            $modelUse = if ($tgt.model) { $tgt.model } else { "gpt-image-1" }
            $bodyObj = @{ model = $modelUse; prompt = $cleanPrompt; n = 1; size = $sz }
            if ($modelUse -match 'dall-e') { $bodyObj.response_format = "b64_json" }
            $req = [System.Net.HttpWebRequest]::Create("$($tgt.baseUrl)/images/generations")
            $req.Method = "POST"; $req.ContentType = "application/json"; $req.Timeout = 120000; $req.ReadWriteTimeout = 120000
            if ($tgt.apiKey) { $req.Headers.Add("Authorization", "Bearer $($tgt.apiKey)") }
            if ($tgt.headers -is [System.Collections.IDictionary]) {
                foreach ($hk in $tgt.headers.Keys) {
                    $hks = ([string]$hk).Trim(); $hv = ([string]$tgt.headers[$hk]).Trim()
                    if ($hks -and $hv -and $hks -notin @("Host","Content-Length","Content-Type","Accept","Connection")) {
                        try { $req.Headers.Add($hks, $hv) } catch {}
                    }
                }
            }
            $jb = [System.Text.Encoding]::UTF8.GetBytes((ConvertTo-JsonLarge -InputObject $bodyObj))
            $req.ContentLength = $jb.Length
            $rs = $req.GetRequestStream(); $rs.Write($jb, 0, $jb.Length); $rs.Close()
            $resp = $req.GetResponse()
            $sr = New-Object System.IO.StreamReader($resp.GetResponseStream(), [System.Text.Encoding]::UTF8)
            $data = ConvertFrom-JsonLarge -JsonText $sr.ReadToEnd(); $sr.Close(); $resp.Close()
            $first = if ($data -and $data["data"]) { @($data["data"])[0] } else { $null }
            if (-not $first) { return @{ ok = $false; error = "Image API returned empty data array." } }
            if ($first["b64_json"]) {
                $imgBytes = [Convert]::FromBase64String([string]$first["b64_json"])
            } elseif ($first["url"]) {
                $dlUrl = [string]$first["url"]
                $dlChk = Test-SafePublicUrl -Url $dlUrl
                if (-not $dlChk.Safe) { return @{ ok = $false; error = "Returned image URL blocked (SSRF guard): $($dlChk.Reason)" } }
                $dReq = [System.Net.HttpWebRequest]::Create($dlChk.Uri)
                $dReq.Timeout = 30000
                $dResp = $dReq.GetResponse()
                $dms = [System.IO.MemoryStream]::new()
                $dResp.GetResponseStream().CopyTo($dms); $dResp.Close()
                $imgBytes = $dms.ToArray(); $dms.Dispose()
            } else {
                return @{ ok = $false; error = "Image API returned neither b64_json nor url." }
            }
            $tgt.model = $modelUse
        }

        if (-not $imgBytes -or $imgBytes.Length -lt 64) { return @{ ok = $false; error = "Generated image payload was empty or invalid." } }
        # Detect real image extension from magic bytes
        if ($imgBytes[0] -eq 0xFF -and $imgBytes[1] -eq 0xD8) { $ext = "jpg" }
        elseif ($imgBytes[0] -eq 0x52 -and $imgBytes[1] -eq 0x49 -and $imgBytes[2] -eq 0x46 -and $imgBytes[3] -eq 0x46) { $ext = "webp" }
        else { $ext = "png" }

        $saved = Save-BlobImage -State $State -Bytes $imgBytes -Ext $ext
        if (-not $saved -or -not $saved.url) { return @{ ok = $false; error = "Failed to save generated image blob." } }
        $sw.Stop()
        return @{ ok = $true; url = [string]$saved.url; prompt = $cleanPrompt; mode = $tgt.kind; model = [string]$tgt.model; size = $sz; ms = [int]$sw.ElapsedMilliseconds }
    } catch [System.Net.WebException] {
        $sw.Stop()
        $sc = 0; $eb = ""
        if ($_.Exception.Response) {
            $sc = [int]$_.Exception.Response.StatusCode
            try { $sr = New-Object System.IO.StreamReader($_.Exception.Response.GetResponseStream(), [System.Text.Encoding]::UTF8); $eb = $sr.ReadToEnd(); $sr.Close() } catch {}
            $_.Exception.Response.Close()
        }
        $msg = if (Get-Command Format-ProviderHttpError -ErrorAction SilentlyContinue) { Format-ProviderHttpError -StatusCode $sc -Body $eb -Fallback $_.Exception.Message } else { "HTTP ${sc}: $($_.Exception.Message)" }
        return @{ ok = $false; error = $msg }
    } catch {
        $sw.Stop()
        return @{ ok = $false; error = "Image generation failed: $($_.Exception.Message)" }
    }
}
