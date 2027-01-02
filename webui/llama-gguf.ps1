# Onyx — GGUF Header KV-Cache Parser, Smart Quant/Vision Pairing & Optional Native llama-server Manager
# Pure Windows PowerShell 5.1 + .NET Framework 4.8 (zero Docker, zero Python, zero external deps)

$global:GgufHeaderBytes = 262144
$global:LlamaReleasesApiUrl = "https://api.github.com/repos/ggml-org/llama.cpp/releases?per_page=10"
$global:LlamaDownloadPrefix = "https://github.com/ggml-org/llama.cpp/releases/download/"

$global:GgufKvTypeBytes = @{
    "f32"     = 4.0
    "f16"     = 2.0
    "bf16"    = 2.0
    "q8_0"    = (34.0 / 32.0)
    "fp8"     = 1.0
    "f8_e4m3" = 1.0
    "q5_0"    = (22.0 / 32.0)
    "q5_1"    = (24.0 / 32.0)
    "q4_0"    = (18.0 / 32.0)
    "q4_1"    = (20.0 / 32.0)
    "iq4_nl"  = (18.0 / 32.0)
}

function global:Get-GgufKvTypeWidth {
    param([string]$CacheType = "f16")
    $k = if ($CacheType) { $CacheType.Trim().ToLowerInvariant() } else { "f16" }
    if ($global:GgufKvTypeBytes.ContainsKey($k)) { return [double]$global:GgufKvTypeBytes[$k] }
    return 2.0
}

function global:Get-GgufKvBytesPerToken {
    param(
        $Layout = $null,
        [double]$ActiveParamsB = 0.0,
        [string]$CacheType = "f16"
    )
    $width = Get-GgufKvTypeWidth -CacheType $CacheType
    $vals = 0
    if ($Layout -is [System.Collections.IDictionary] -and $Layout.ContainsKey("kvValuesPerToken")) {
        try { $vals = [int]$Layout["kvValuesPerToken"] } catch { $vals = 0 }
    } elseif ($Layout -and $Layout.kvValuesPerToken) {
        try { $vals = [int]$Layout.kvValuesPerToken } catch { $vals = 0 }
    }
    if ($vals -gt 0) {
        return ([double]$vals * $width)
    }
    return ([Math]::Max(0.0, $ActiveParamsB) * 16384.0 * $width / 2.0)
}

function global:Skip-GgufMetadataValue {
    param([System.IO.BinaryReader]$Br, [uint32]$Kind, [int]$Depth = 0)
    if ($Depth -gt 4) { throw "GGUF nesting too deep" }
    $bs = $Br.BaseStream
    switch ($Kind) {
        0 { if ($bs.Position + 1 -gt $bs.Length) { throw "EOF" }; [void]$bs.Seek(1, [System.IO.SeekOrigin]::Current); return $null }
        1 { if ($bs.Position + 1 -gt $bs.Length) { throw "EOF" }; [void]$bs.Seek(1, [System.IO.SeekOrigin]::Current); return $null }
        2 { if ($bs.Position + 2 -gt $bs.Length) { throw "EOF" }; [void]$bs.Seek(2, [System.IO.SeekOrigin]::Current); return $null }
        3 { if ($bs.Position + 2 -gt $bs.Length) { throw "EOF" }; [void]$bs.Seek(2, [System.IO.SeekOrigin]::Current); return $null }
        4 { if ($bs.Position + 4 -gt $bs.Length) { throw "EOF" }; return $Br.ReadUInt32() }
        5 { if ($bs.Position + 4 -gt $bs.Length) { throw "EOF" }; return $Br.ReadInt32() }
        6 { if ($bs.Position + 4 -gt $bs.Length) { throw "EOF" }; return $Br.ReadSingle() }
        7 { if ($bs.Position + 1 -gt $bs.Length) { throw "EOF" }; return $Br.ReadBoolean() }
        8 {
            if ($bs.Position + 8 -gt $bs.Length) { throw "EOF" }
            $sLen = $Br.ReadUInt64()
            if ($sLen -gt 262144 -or ($bs.Position + [int64]$sLen) -gt $bs.Length) { throw "EOF" }
            $sBytes = $Br.ReadBytes([int]$sLen)
            return [System.Text.Encoding]::UTF8.GetString($sBytes)
        }
        9 {
            if ($bs.Position + 12 -gt $bs.Length) { throw "EOF" }
            $elKind = $Br.ReadUInt32()
            $count = $Br.ReadUInt64()
            if ($count -gt 2000000) { throw "EOF" }
            $fixedSizes = @{ 0 = 1; 1 = 1; 2 = 2; 3 = 2; 4 = 4; 5 = 4; 6 = 4; 7 = 1; 10 = 8; 11 = 8; 12 = 8 }
            if ($fixedSizes.ContainsKey([int]$elKind)) {
                $skipBytes = [int64]$count * [int64]$fixedSizes[[int]$elKind]
                if ($skipBytes -lt 0 -or ($bs.Position + $skipBytes) -gt $bs.Length) { throw "EOF" }
                [void]$bs.Seek($skipBytes, [System.IO.SeekOrigin]::Current)
                return $null
            }
            for ($ai = [uint64]0; $ai -lt $count; $ai++) {
                [void](Skip-GgufMetadataValue -Br $Br -Kind $elKind -Depth ($Depth + 1))
            }
            return $null
        }
        10 { if ($bs.Position + 8 -gt $bs.Length) { throw "EOF" }; return $Br.ReadUInt64() }
        11 { if ($bs.Position + 8 -gt $bs.Length) { throw "EOF" }; return $Br.ReadInt64() }
        12 { if ($bs.Position + 8 -gt $bs.Length) { throw "EOF" }; return $Br.ReadDouble() }
        default { throw "Unknown GGUF type $Kind" }
    }
}

function global:Read-GgufHeaderLayoutFromBytes {
    param([byte[]]$HeaderBytes)
    if (-not $HeaderBytes -or $HeaderBytes.Length -lt 24) { return @{} }
    $ms = New-Object System.IO.MemoryStream (,$HeaderBytes)
    $br = New-Object System.IO.BinaryReader($ms, [System.Text.Encoding]::UTF8)
    $found = @{}
    try {
        $magic = [System.Text.Encoding]::ASCII.GetString($br.ReadBytes(4))
        if ($magic -ne "GGUF") { return @{} }
        $version = $br.ReadUInt32()
        if ($version -lt 2 -or $version -gt 5) { return @{} }
        [void]$br.ReadUInt64() # tensor_count
        $kvCount = $br.ReadUInt64()
        $limit = [Math]::Min([uint64]512, $kvCount)
        $wantedSuffix = '\.(context_length|block_count|embedding_length|attention\.head_count|attention\.head_count_kv|attention\.key_length|attention\.value_length|attention\.kv_lora_rank|attention\.key_length_mla)$'

        for ($i = [uint64]0; $i -lt $limit; $i++) {
            if ($ms.Position + 8 -gt $ms.Length) { break }
            $kLen = $br.ReadUInt64()
            if ($kLen -gt 2048 -or ($ms.Position + [int64]$kLen + 4) -gt $ms.Length) { break }
            $key = [System.Text.Encoding]::UTF8.GetString($br.ReadBytes([int]$kLen))
            $kind = $br.ReadUInt32()
            $isScalarInt = ($kind -in @([uint32]4, [uint32]5, [uint32]10, [uint32]11))
            $isArch = ($key -eq "general.architecture" -and $kind -eq [uint32]8)
            $isName = ($key -eq "general.name" -and $kind -eq [uint32]8)
            $isWanted = ($key -match $wantedSuffix) -and $isScalarInt
            if ($isArch -or $isName -or $isWanted) {
                $val = Skip-GgufMetadataValue -Br $br -Kind $kind
                if ($null -ne $val) { $found[$key] = $val }
            } else {
                [void](Skip-GgufMetadataValue -Br $br -Kind $kind)
            }
        }
    } catch {
        # Truncated at 256 KB boundary is expected once large tokenizer arrays start; keep everything collected so far.
    } finally {
        try { $br.Dispose() } catch {}
        try { $ms.Dispose() } catch {}
    }

    if ($found.Count -eq 0) { return @{} }
    $arch = if ($found.ContainsKey("general.architecture")) { [string]$found["general.architecture"] } else { "" }
    $prefix = if ($arch) { "${arch}." } else { "" }

    $pickInt = {
        param([string]$Suffix)
        if ($prefix -and $found.ContainsKey("${prefix}${Suffix}")) {
            try { $v = [int64]$found["${prefix}${Suffix}"]; if ($v -gt 0) { return [int][Math]::Min([int64][int]::MaxValue, $v) } } catch {}
        }
        foreach ($fk in $found.Keys) {
            if ($fk.EndsWith(".${Suffix}")) {
                try { $v = [int64]$found[$fk]; if ($v -gt 0) { return [int][Math]::Min([int64][int]::MaxValue, $v) } } catch {}
            }
        }
        return 0
    }

    $ctxLen = & $pickInt "context_length"
    $layers = & $pickInt "block_count"
    $heads = & $pickInt "attention.head_count"
    $kvHeads = & $pickInt "attention.head_count_kv"
    if ($kvHeads -le 0) { $kvHeads = $heads }
    $embLen = & $pickInt "embedding_length"
    $keyLen = & $pickInt "attention.key_length"
    $valLen = & $pickInt "attention.value_length"
    $kvLora = & $pickInt "attention.kv_lora_rank"
    $qkRope = & $pickInt "attention.key_length_mla"

    $layout = @{
        architecture = $arch
        name         = if ($found.ContainsKey("general.name")) { [string]$found["general.name"] } else { "" }
    }
    if ($ctxLen -gt 0)  { $layout.contextLength = $ctxLen }
    if ($layers -gt 0)  { $layout.blockCount = $layers }
    if ($heads -gt 0)   { $layout.headCount = $heads }
    if ($kvHeads -gt 0) { $layout.kvHeadCount = $kvHeads }
    if ($embLen -gt 0)  { $layout.embeddingLength = $embLen }
    if ($kvLora -gt 0) {
        $layout.kvLoraRank = $kvLora
        $perLayer = $kvLora + [Math]::Max(0, $qkRope)
        if ($layers -gt 0 -and $perLayer -gt 0) {
            $layout.kvValuesPerToken = $layers * $perLayer
        }
    } elseif ($layers -gt 0 -and $kvHeads -gt 0) {
        $hdK = if ($keyLen -gt 0) { $keyLen } elseif ($heads -gt 0 -and $embLen -gt 0) { [int]($embLen / $heads) } else { 0 }
        $hdV = if ($valLen -gt 0) { $valLen } else { $hdK }
        if ($hdK -gt 0) {
            $layout.headDim = $hdK
            $layout.kvValuesPerToken = $layers * $kvHeads * ($hdK + $hdV)
        }
    }
    return $layout
}

function global:Get-GgufKvLayoutFromFile {
    param([string]$FilePath, $State = $null)
    if ([string]::IsNullOrWhiteSpace($FilePath) -or -not (Test-Path -LiteralPath $FilePath -PathType Leaf)) { return @{} }
    $fi = Get-Item -LiteralPath $FilePath -ErrorAction SilentlyContinue
    if (-not $fi -or $fi.Length -lt 24) { return @{} }
    $ck = "file|$($fi.FullName)|$($fi.Length)|$($fi.LastWriteTimeUtc.Ticks)"
    if ($State -and $State.GgufHeaderCache -and $State.GgufHeaderCache.ContainsKey($ck)) {
        return $State.GgufHeaderCache[$ck]
    }
    $fs = $null
    try {
        $readLen = [int][Math]::Min([int64]$global:GgufHeaderBytes, $fi.Length)
        $buf = New-Object byte[] $readLen
        $fs = [System.IO.File]::Open($fi.FullName, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
        $got = 0
        while ($got -lt $readLen) {
            $n = $fs.Read($buf, $got, $readLen - $got)
            if ($n -le 0) { break }
            $got += $n
        }
        if ($got -lt $buf.Length) {
            $trim = New-Object byte[] $got
            [Array]::Copy($buf, $trim, $got)
            $buf = $trim
        }
        $layout = Read-GgufHeaderLayoutFromBytes -HeaderBytes $buf
        if ($State -and $State.GgufHeaderCache) {
            if ($State.GgufHeaderCache.Count -gt 256) { $State.GgufHeaderCache.Clear() }
            $State.GgufHeaderCache[$ck] = $layout
        }
        return $layout
    } catch {
        return @{}
    } finally {
        if ($fs) { try { $fs.Dispose() } catch {} }
    }
}

function global:Get-GgufKvLayoutFromRemoteUrl {
    param([string]$Url, $State = $null, [int]$TimeoutMs = 3000)
    if ([string]::IsNullOrWhiteSpace($Url)) { return @{} }
    if ($Url -notmatch '^https://huggingface\.co/[a-zA-Z0-9._-]+/[a-zA-Z0-9._-]+/resolve/') { return @{} }
    $ck = "url|$Url"
    if ($State -and $State.GgufHeaderCache -and $State.GgufHeaderCache.ContainsKey($ck)) {
        return $State.GgufHeaderCache[$ck]
    }
    $resp = $null; $rs = $null; $ms = $null
    try {
        $req = [System.Net.HttpWebRequest]::Create($Url)
        $req.Method = "GET"
        $req.AllowAutoRedirect = $true
        $req.Timeout = $TimeoutMs
        $req.ReadWriteTimeout = $TimeoutMs
        $req.UserAgent = "Onyx-Local-AI-Studio/1.7.4"
        $req.AddRange(0, $global:GgufHeaderBytes - 1)
        $resp = $req.GetResponse()
        $rs = $resp.GetResponseStream()
        $ms = New-Object System.IO.MemoryStream
        $tmp = New-Object byte[] 16384
        while ($ms.Length -lt $global:GgufHeaderBytes) {
            $want = [int][Math]::Min([int64]$tmp.Length, [int64]($global:GgufHeaderBytes - $ms.Length))
            $n = $rs.Read($tmp, 0, $want)
            if ($n -le 0) { break }
            $ms.Write($tmp, 0, $n)
        }
        $layout = Read-GgufHeaderLayoutFromBytes -HeaderBytes ($ms.ToArray())
        if ($State -and $State.GgufHeaderCache) {
            if ($State.GgufHeaderCache.Count -gt 256) { $State.GgufHeaderCache.Clear() }
            $State.GgufHeaderCache[$ck] = $layout
        }
        return $layout
    } catch {
        return @{}
    } finally {
        if ($ms) { try { $ms.Dispose() } catch {} }
        if ($rs) { try { $rs.Dispose() } catch {} }
        if ($resp) { try { $resp.Close() } catch {} }
    }
}

function global:Get-OllamaModelGgufLayout {
    param([string]$ModelName, $State = $null)
    if ([string]::IsNullOrWhiteSpace($ModelName)) { return @{} }
    if (Get-Command Get-OllamaBaseUrl -ErrorAction SilentlyContinue) {
        $olBase = Get-OllamaBaseUrl -State $State
        if ((Get-Command Test-IsLocalOllamaUrl -ErrorAction SilentlyContinue) -and (-not (Test-IsLocalOllamaUrl -BaseUrl $olBase))) {
            return @{}
        }
    }
    $modelsRoot = if ($env:OLLAMA_MODELS -and (Test-Path -LiteralPath $env:OLLAMA_MODELS)) {
        $env:OLLAMA_MODELS
    } else {
        Join-Path $env:USERPROFILE ".ollama\models"
    }
    if (-not (Test-Path -LiteralPath $modelsRoot)) { return @{} }
    $parts = $ModelName.Trim().Split(':', 2)
    $repo = $parts[0]
    $tag = if ($parts.Count -gt 1 -and $parts[1]) { $parts[1] } else { "latest" }
    $manifestPath = ""
    if ($repo -match '^hf\.co/([^/]+)/([^/]+)$') {
        $manifestPath = Join-Path $modelsRoot "manifests\hf.co\$($Matches[1])\$($Matches[2])\$tag"
    } elseif ($repo -match '^([^/]+)/([^/]+)$') {
        $manifestPath = Join-Path $modelsRoot "manifests\registry.ollama.ai\$($Matches[1])\$($Matches[2])\$tag"
    } else {
        $manifestPath = Join-Path $modelsRoot "manifests\registry.ollama.ai\library\$repo\$tag"
    }
    if (-not $manifestPath -or -not (Test-Path -LiteralPath $manifestPath -PathType Leaf)) { return @{} }
    try {
        $mRaw = [System.IO.File]::ReadAllText($manifestPath, [System.Text.Encoding]::UTF8)
        $mObj = $mRaw | ConvertFrom-Json
        if (-not $mObj -or -not $mObj.layers) { return @{} }
        $bestDigest = ""
        $bestSize = [int64]0
        foreach ($ly in @($mObj.layers)) {
            if ($ly.mediaType -eq "application/vnd.ollama.image.model" -and $ly.digest) {
                $bestDigest = [string]$ly.digest
                $bestSize = [int64]$ly.size
                break
            }
            if ($ly.digest -and [int64]$ly.size -gt $bestSize) {
                $bestDigest = [string]$ly.digest
                $bestSize = [int64]$ly.size
            }
        }
        if (-not $bestDigest) { return @{} }
        $blobName = $bestDigest -replace ':', '-'
        $blobPath = Join-Path $modelsRoot "blobs\$blobName"
        return Get-GgufKvLayoutFromFile -FilePath $blobPath -State $State
    } catch {
        return @{}
    }
}

# ==============================================================================
# Smart GGUF Quant Identification, Helper Filtering & Vision mmproj Auto-Pairing
# ==============================================================================

$global:GgufQuantRegex = '(?:UD-)?(?:I?Q\d+(?:_[A-Z0-9]+)*|TQ\d(?:_\d)?|(?:MX|NV)FP4(?:_MOE)?|BF16|FP?16|FP?32)'
$global:GgufSizeRank = @("K_M", "K_XL", "K_L", "K_S", "K")

function global:Get-GgufQuantFromName {
    param([string]$RelPath)
    if ([string]::IsNullOrWhiteSpace($RelPath) -or $RelPath -notmatch '(?i)\.gguf$') { return "" }
    $noExt = $RelPath.Substring(0, $RelPath.Length - 5) -replace '-\d{5}-of-\d{5}$', ''
    $slashIdx = $noExt.LastIndexOf('/')
    $folderPart = if ($slashIdx -ge 0) { $noExt.Substring(0, $slashIdx) } else { "" }
    $filePart = if ($slashIdx -ge 0) { $noExt.Substring($slashIdx + 1) } else { $noExt }
    $pat = "(?i)(?:^|[-_. ])($global:GgufQuantRegex)(?=[-. ]|$)"
    $ms = [regex]::Matches($filePart, $pat)
    if ($ms.Count -gt 0) { return $ms[$ms.Count - 1].Groups[1].Value.ToUpperInvariant() }
    if ($folderPart) {
        $fLeaf = ($folderPart -split '/')[-1]
        $fms = [regex]::Matches($fLeaf, $pat)
        if ($fms.Count -gt 0) { return $fms[$fms.Count - 1].Groups[1].Value.ToUpperInvariant() }
    }
    return ""
}

function global:Test-GgufHelperFile {
    param([string]$RelPath)
    if ([string]::IsNullOrWhiteSpace($RelPath)) { return $true }
    return ($RelPath -match '(?i)(?:^|[-_./])mmproj|imatrix|lora|(?:^|/)(?:mtp|dflash|eagle\d?|draft)[-_/]')
}

function global:Test-GgufSafeRelPath {
    param([string]$RelPath)
    if ([string]::IsNullOrWhiteSpace($RelPath)) { return $false }
    if ($RelPath -match '\.\.') { return $false }
    return ($RelPath -match '^[A-Za-z0-9_.][A-Za-z0-9_.+=/-]*\.gguf$')
}

function global:Select-BestMmprojFile {
    param([array]$Files, [bool]$LocalMode = $false)
    $cands = New-Object System.Collections.ArrayList
    foreach ($f in @($Files)) {
        $p = if ($f -is [System.Collections.IDictionary]) { [string]$f["rfilename"] } else { [string]$f }
        $pathOk = if ($LocalMode) { ($p -match '(?i)\.gguf$' -and $p -notmatch '\.\.') } else { (Test-GgufSafeRelPath -RelPath $p) }
        if ($pathOk -and ($p -match '(?i)(?:^|[-_./\s])mmproj')) {
            [void]$cands.Add($f)
        }
    }
    if ($cands.Count -eq 0) { return $null }
    $pref = @("F16", "BF16", "Q8_0")
    $sorted = @($cands.ToArray() | Sort-Object -Property @{ Expression = {
        $p = if ($_ -is [System.Collections.IDictionary]) { [string]$_["rfilename"] } else { [string]$_ }
        $q = Get-GgufQuantFromName -RelPath $p
        $idx = [Array]::IndexOf($pref, $q)
        if ($idx -ge 0) { $idx } else { 99 }
    }}, @{ Expression = {
        if ($_ -is [System.Collections.IDictionary]) { [string]$_["rfilename"] } else { [string]$_ }
    }})
    return $sorted[0]
}

function global:Find-ClosestGgufQuant {
    param([string]$WantedQuant, [string[]]$AvailableQuants)
    $avail = @($AvailableQuants | Where-Object { $_ -ne $null } | Sort-Object -Unique)
    if ($avail.Count -eq 0) { return $null }
    if ($avail.Count -eq 1 -and $avail[0] -eq "") { return "" }
    $plain = ($WantedQuant.ToUpperInvariant() -replace '^UD-', '')
    $bits = if ($plain -match '(?:Q|INT|FP|W)(\d+)') { $Matches[1] } else { "" }
    if (-not $bits) { return $null }
    $sameBits = @($avail | Where-Object { $_ -match "(?:Q|INT|FP|W)$bits(?:\b|_)" })
    if ($sameBits.Count -eq 0) { return $null }
    $ranked = @($sameBits | Sort-Object -Property @{ Expression = {
        if (($_ -replace '^UD-', '') -eq $plain) { 0 } else { 1 }
    }}, @{ Expression = {
        if ($_ -match 'IQ') { 1 } else { 0 }
    }}, @{ Expression = {
        $sz = ""
        if ($_ -match "Q${bits}_(.+)$") { $sz = $Matches[1] }
        $ri = [Array]::IndexOf($global:GgufSizeRank, $sz)
        if ($ri -ge 0) { $ri } else { 99 }
    }}, @{ Expression = { $_ } })
    return [string]$ranked[0]
}

function global:Select-HfGgufBundle {
    param([array]$Siblings, [string]$WantedQuant = "")
    $byQuant = @{}
    $mmFiles = New-Object System.Collections.ArrayList
    foreach ($s in @($Siblings)) {
        if (-not ($s -is [System.Collections.IDictionary])) { continue }
        $fn = [string]$s["rfilename"]
        $sz = if ($null -ne $s["size"]) { [int64]$s["size"] } else { [int64]0 }
        if (-not (Test-GgufSafeRelPath -RelPath $fn)) { continue }
        if ($fn -match '(?i)(?:^|[-_./])mmproj') { [void]$mmFiles.Add($s); continue }
        if (Test-GgufHelperFile -RelPath $fn) { continue }
        $q = Get-GgufQuantFromName -RelPath $fn
        if (-not $q) { $q = [System.IO.Path]::GetFileNameWithoutExtension($fn).ToUpperInvariant() }
        if (-not $byQuant.ContainsKey($q)) { $byQuant[$q] = New-Object System.Collections.ArrayList }
        [void]$byQuant[$q].Add(@{ rfilename = $fn; size = $sz })
    }
    if ($byQuant.Count -eq 0) {
        return @{ ok = $false; error = "No usable GGUF model files found in repository." }
    }
    $targetQ = if ($WantedQuant) { $WantedQuant.Trim().ToUpperInvariant() } else { "" }
    $note = ""
    if (-not $targetQ -or -not $byQuant.ContainsKey($targetQ)) {
        if ($targetQ) {
            $closest = Find-ClosestGgufQuant -WantedQuant $targetQ -AvailableQuants @($byQuant.Keys)
            if ($closest -and $byQuant.ContainsKey($closest)) {
                $note = "Requested $targetQ not found; using closest match $closest."
                $targetQ = $closest
            } else {
                $pref = @("Q4_K_M", "UD-Q4_K_XL", "Q4_K_S", "IQ4_XS", "Q5_K_M", "Q6_K", "Q8_0")
                $picked = @($pref | Where-Object { $byQuant.ContainsKey($_) }) | Select-Object -First 1
                if (-not $picked) { $picked = @($byQuant.Keys | Sort-Object) | Select-Object -First 1 }
                $note = "Requested $targetQ not found; selected $picked."
                $targetQ = [string]$picked
            }
        } else {
            $pref = @("Q4_K_M", "UD-Q4_K_XL", "Q4_K_S", "IQ4_XS", "Q5_K_M", "Q6_K", "Q8_0")
            $picked = @($pref | Where-Object { $byQuant.ContainsKey($_) }) | Select-Object -First 1
            if (-not $picked) { $picked = @($byQuant.Keys | Sort-Object) | Select-Object -First 1 }
            $targetQ = [string]$picked
        }
    }
    # If multiple independent model variants share the same quant label, keep the smallest complete shard group.
    $groups = @{}
    foreach ($it in @($byQuant[$targetQ])) {
        $bk = ($it.rfilename -replace '-\d{5}-of-\d{5}\.gguf$', '.gguf').ToLowerInvariant()
        if (-not $groups.ContainsKey($bk)) { $groups[$bk] = New-Object System.Collections.ArrayList }
        [void]$groups[$bk].Add($it)
    }
    $bestGrpKey = @($groups.Keys | Sort-Object -Property @{ Expression = {
        $sum = [int64]0; foreach ($x in $groups[$_]) { $sum += [int64]$x.size }; $sum
    }}) | Select-Object -First 1
    $modelFiles = @($groups[$bestGrpKey] | Sort-Object -Property @{ Expression = { $_.rfilename } })
    $mmSel = Select-BestMmprojFile -Files @($mmFiles.ToArray())
    $totalSize = [int64]0
    foreach ($mf in $modelFiles) { $totalSize += [int64]$mf.size }
    $mmSize = if ($mmSel) { [int64]$mmSel["size"] } else { [int64]0 }
    return @{
        ok            = $true
        quant         = $targetQ
        note          = $note
        modelFiles    = $modelFiles
        modelSizeGb   = [Math]::Round($totalSize / 1GB, 2)
        mmprojFile      = if ($mmSel) { [string]$mmSel["rfilename"] } else { "" }
        mmprojSizeGb    = if ($mmSize -gt 0) { [Math]::Round($mmSize / 1GB, 2) } else { 0 }
        mmprojSizeBytes = $mmSize
    }
}

# ==============================================================================
# Optional Native llama-server.exe Backend Manager
# ==============================================================================

function global:Get-LlamaServerConfig {
    param($State)
    $defBinDir = if ($State -and $State.DataDir) { [string](Join-Path $State.DataDir "llama_bin") } else { "" }
    $defModDir = if ($State -and $State.DataDir) { [string](Join-Path $State.DataDir "gguf_models") } else { "" }
    $cfg = @{
        customExePath = ""
        modelsDir     = $defModDir
        port          = 8085
        gpuLayers     = -1
        ctxSize       = 8192
        flashAttn     = $true
        kvCacheType   = "q8_0"
        autoRegister  = $true
        lastModelPath = ""
        binDir        = $defBinDir
    }
    $fp = if ($State -and $State.LlamaConfigFile) { $State.LlamaConfigFile } else { "" }
    if (-not $fp -or -not (Test-Path -LiteralPath $fp -PathType Leaf)) { return $cfg }
    try {
        $raw = ([System.IO.File]::ReadAllText($fp, [System.Text.Encoding]::UTF8) -replace "^\uFEFF", "").Trim()
        if (-not $raw) { return $cfg }
        $p = $raw | ConvertFrom-Json
        if ($p.customExePath) { $cfg.customExePath = ([string]$p.customExePath).Trim() }
        if ($p.modelsDir) { $cfg.modelsDir = ([string]$p.modelsDir).Trim() }
        if ($p.port -and [int]$p.port -ge 1024 -and [int]$p.port -le 65530) { $cfg.port = [int]$p.port }
        if ($null -ne $p.gpuLayers) { $cfg.gpuLayers = [Math]::Max(-1, [Math]::Min(200, [int]$p.gpuLayers)) }
        if ($p.ctxSize -and [int]$p.ctxSize -ge 2048) { $cfg.ctxSize = [Math]::Min(131072, [int]$p.ctxSize) }
        if ($null -ne $p.flashAttn) { $cfg.flashAttn = [bool]$p.flashAttn }
        if ($p.kvCacheType -in @("f16", "q8_0", "q4_0")) { $cfg.kvCacheType = [string]$p.kvCacheType }
        if ($null -ne $p.autoRegister) { $cfg.autoRegister = [bool]$p.autoRegister }
        if ($p.lastModelPath) { $cfg.lastModelPath = [string]$p.lastModelPath }
    } catch {}
    return $cfg
}

function global:Save-LlamaServerConfig {
    param($State, $Updates)
    $cur = Get-LlamaServerConfig -State $State
    if ($Updates -is [System.Collections.IDictionary]) {
        if ($Updates.ContainsKey("customExePath")) { $cur.customExePath = ([string]$Updates["customExePath"]).Trim() }
        if ($Updates.ContainsKey("modelsDir") -and ([string]$Updates["modelsDir"]).Trim()) { $cur.modelsDir = ([string]$Updates["modelsDir"]).Trim() }
        if ($Updates.ContainsKey("port")) { $pv = 0; if ([int]::TryParse([string]$Updates["port"], [ref]$pv) -and $pv -ge 1024 -and $pv -le 65530) { $cur.port = $pv } }
        if ($Updates.ContainsKey("gpuLayers")) { $gv = -1; if ([int]::TryParse([string]$Updates["gpuLayers"], [ref]$gv)) { $cur.gpuLayers = [Math]::Max(-1, [Math]::Min(200, $gv)) } }
        if ($Updates.ContainsKey("ctxSize")) { $cv = 8192; if ([int]::TryParse([string]$Updates["ctxSize"], [ref]$cv)) { $cur.ctxSize = [Math]::Max(2048, [Math]::Min(131072, $cv)) } }
        if ($Updates.ContainsKey("flashAttn")) { $cur.flashAttn = [bool]$Updates["flashAttn"] }
        if ($Updates.ContainsKey("kvCacheType") -and $Updates["kvCacheType"] -in @("f16", "q8_0", "q4_0")) { $cur.kvCacheType = [string]$Updates["kvCacheType"] }
        if ($Updates.ContainsKey("autoRegister")) { $cur.autoRegister = [bool]$Updates["autoRegister"] }
        if ($Updates.ContainsKey("lastModelPath")) { $cur.lastModelPath = [string]$Updates["lastModelPath"] }
    }
    $fp = $State.LlamaConfigFile
    $lk = if ($State.LlamaLock) { $State.LlamaLock } else { $State.SettingsLock }
    [System.Threading.Monitor]::Enter($lk)
    try {
        $dir = Split-Path -Parent $fp
        if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
        $tmp = "$fp.tmp"
        $saveObj = @{
            customExePath = $cur.customExePath
            modelsDir     = $cur.modelsDir
            port          = $cur.port
            gpuLayers     = $cur.gpuLayers
            ctxSize       = $cur.ctxSize
            flashAttn     = $cur.flashAttn
            kvCacheType   = $cur.kvCacheType
            autoRegister  = $cur.autoRegister
            lastModelPath = $cur.lastModelPath
        }
        [System.IO.File]::WriteAllText($tmp, (ConvertTo-JsonLarge -InputObject $saveObj), (New-Object System.Text.UTF8Encoding($false)))
        Move-Item -LiteralPath $tmp -Destination $fp -Force
    } finally {
        [System.Threading.Monitor]::Exit($lk)
    }
    return $cur
}

function global:Find-LlamaServerExe {
    param($State)
    $cfg = Get-LlamaServerConfig -State $State
    if ($cfg.customExePath -and (Test-Path -LiteralPath $cfg.customExePath -PathType Leaf)) {
        return [string]$cfg.customExePath
    }
    if ($cfg.binDir -and (Test-Path -LiteralPath $cfg.binDir -PathType Container)) {
        $hit = Get-ChildItem -LiteralPath $cfg.binDir -Filter "llama-server.exe" -Recurse -File -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($hit) { return [string]$hit.FullName }
    }
    $cmd = Get-Command llama-server -ErrorAction SilentlyContinue
    if ($cmd -and $cmd.Source -and (Test-Path -LiteralPath $cmd.Source)) { return [string]$cmd.Source }
    return ""
}

function global:Get-LlamaRecommendedVariants {
    $hasNvidia = $false
    try {
        $nv = Get-Command nvidia-smi -ErrorAction SilentlyContinue
        if ($nv) {
            $out = (& $nv.Source -L 2>$null) -join "`n"
            if ($out -match 'GPU\s+\d+') { $hasNvidia = $true }
        }
    } catch {}
    $hasVulkan = Test-Path -LiteralPath (Join-Path $env:SystemRoot "System32\vulkan-1.dll")
    if ($hasNvidia) { return @("cuda", "vulkan", "cpu") }
    if ($hasVulkan) { return @("vulkan", "cpu") }
    return @("cpu")
}

function global:Get-LlamaServerReleases {
    param([string]$Variant = "")
    $req = [System.Net.HttpWebRequest]::Create($global:LlamaReleasesApiUrl)
    $req.Method = "GET"; $req.Timeout = 10000; $req.ReadWriteTimeout = 10000
    $req.UserAgent = "Onyx-Local-AI-Studio/1.7.4"
    $resp = $null; $sr = $null
    try {
        $resp = $req.GetResponse()
        $sr = New-Object System.IO.StreamReader($resp.GetResponseStream(), [System.Text.Encoding]::UTF8)
        $releases = ConvertFrom-JsonLarge -JsonText ($sr.ReadToEnd())
        $arch = if ([Environment]::Is64BitOperatingSystem) { "x64" } else { "x64" }
        if ($env:PROCESSOR_ARCHITECTURE -eq "ARM64") { $arch = "arm64" }
        $variantsToTry = if ($Variant -in @("cuda", "vulkan", "cpu")) { @($Variant) } else { Get-LlamaRecommendedVariants }
        $options = New-Object System.Collections.ArrayList
        foreach ($v in $variantsToTry) {
            $midPats = switch ($v) {
                "cuda"   { @("cuda-12[.\d]*", "cuda-[.\d]+") }
                "vulkan" { @("vulkan") }
                default  { @("") }
            }
            $pickedAssets = @()
            $pickedTag = ""
            foreach ($mp in $midPats) {
                $mid = if ($mp) { "-$mp" } else { "" }
                $rx = "^llama-b\d+-bin-win${mid}-${arch}\.zip$"
                foreach ($rel in @($releases)) {
                    if (-not ($rel -is [System.Collections.IDictionary])) { continue }
                    $aMap = @{}
                    foreach ($as in @($rel["assets"])) {
                        if ($as -is [System.Collections.IDictionary] -and $as["name"]) {
                            $aMap[[string]$as["name"]] = $as
                        }
                    }
                    $matchKey = @($aMap.Keys | Sort-Object | Where-Object { $_ -match $rx }) | Select-Object -First 1
                    if (-not $matchKey) { continue }
                    $mainAsset = $aMap[$matchKey]
                    if ($v -eq "cuda") {
                        $rtAlt = $matchKey -replace '^llama-b\d+-', 'cudart-llama-'
                        $rtName = "cudart-$matchKey"
                        $rtAsset = if ($aMap.ContainsKey($rtAlt)) { $aMap[$rtAlt] } elseif ($aMap.ContainsKey($rtName)) { $aMap[$rtName] } else { $null }
                        if ($rtAsset) {
                            $pickedAssets = @($mainAsset, $rtAsset)
                            $pickedTag = [string]$rel["tag_name"]
                            break
                        }
                    } else {
                        $pickedAssets = @($mainAsset)
                        $pickedTag = [string]$rel["tag_name"]
                        break
                    }
                }
                if ($pickedAssets.Count -gt 0) { break }
            }
            if ($pickedAssets.Count -gt 0) {
                $totalMb = 0
                $cleanList = New-Object System.Collections.ArrayList
                $allTrusted = $true
                foreach ($pa in $pickedAssets) {
                    $u = [string]$pa["browser_download_url"]
                    $dg = if ($pa.ContainsKey("digest") -and $pa["digest"]) { [string]$pa["digest"] } else { "" }
                    if (-not $u.StartsWith($global:LlamaDownloadPrefix) -or -not $dg.StartsWith("sha256:")) { $allTrusted = $false }
                    $sz = [int64]$pa["size"]
                    $totalMb += [int][Math]::Round($sz / 1MB)
                    [void]$cleanList.Add(@{ name = [string]$pa["name"]; url = $u; size = $sz; digest = $dg })
                }
                if ($allTrusted) {
                    [void]$options.Add(@{
                        variant     = $v
                        tag         = $pickedTag
                        totalSizeMb = $totalMb
                        assets      = [object[]]@($cleanList.ToArray())
                    })
                }
            }
        }
        return @{ ok = $true; recommended = ($variantsToTry | Select-Object -First 1); arch = $arch; options = [object[]]@($options.ToArray()) }
    } catch {
        return @{ ok = $false; error = "Could not query official llama.cpp releases: $($_.Exception.Message)" }
    } finally {
        if ($sr) { try { $sr.Close() } catch {} }
        if ($resp) { try { $resp.Close() } catch {} }
    }
}

function global:Start-LlamaServerInstall {
    param($State, [string]$Variant = "")
    $lk = if ($State.LlamaLock) { $State.LlamaLock } else { $State.SettingsLock }
    [System.Threading.Monitor]::Enter($lk)
    try {
        if ($State.LlamaInstallState -and $State.LlamaInstallState.active) {
            return @{ ok = $false; error = "An installation is already running." }
        }
        $State.LlamaInstallState = @{ active = $true; phase = "checking"; message = "Checking official ggml-org/llama.cpp releases..."; pct = 5; error = ""; variant = $Variant; tag = ""; done = $false }
    } finally {
        [System.Threading.Monitor]::Exit($lk)
    }

    $stRef = $State
    $varRef = $Variant
    $ps = [powershell]::Create()
    $ps.RunspacePool = $State.AgentPool
    [void]$ps.AddScript({
        param($State, $ReqVariant)
        try {
            Add-Type -AssemblyName System.Web.Extensions -ErrorAction SilentlyContinue
            if (-not (Get-Command ConvertFrom-JsonLarge -ErrorAction SilentlyContinue)) { . $State.LibPath }
            if (-not (Get-Command Get-LlamaServerReleases -ErrorAction SilentlyContinue) -and $State.LlamaGgufLibPath -and (Test-Path -LiteralPath $State.LlamaGgufLibPath)) { . $State.LlamaGgufLibPath }
            $relInfo = Get-LlamaServerReleases -Variant $ReqVariant
            if (-not $relInfo.ok -or @($relInfo.options).Count -eq 0) {
                throw $(if ($relInfo.error) { $relInfo.error } else { "No compatible Windows prebuilt release found with verified SHA-256 digest." })
            }
            $opt = $relInfo.options[0]
            $State.LlamaInstallState.variant = [string]$opt.variant
            $State.LlamaInstallState.tag = [string]$opt.tag

            $cfg = Get-LlamaServerConfig -State $State
            $binDir = $cfg.binDir
            $tmpDir = Join-Path $State.DataDir ("llama_dl_" + [Guid]::NewGuid().ToString("N").Substring(0, 8))
            New-Item -ItemType Directory -Path $tmpDir -Force | Out-Null
            try {
                $totalBytes = [int64]0
                foreach ($a in $opt.assets) { $totalBytes += [int64]$a.size }
                $dlSoFar = [int64]0
                $zipPaths = New-Object System.Collections.ArrayList
                foreach ($a in $opt.assets) {
                    $State.LlamaInstallState.phase = "downloading"
                    $State.LlamaInstallState.message = "Downloading $($a.name)..."
                    $destZip = Join-Path $tmpDir ([System.IO.Path]::GetFileName([string]$a.name))
                    $req = [System.Net.HttpWebRequest]::Create([string]$a.url)
                    $req.Method = "GET"; $req.AllowAutoRedirect = $true; $req.Timeout = 60000; $req.ReadWriteTimeout = 60000
                    $req.UserAgent = "Onyx-Local-AI-Studio/1.7.4"
                    $resp = $req.GetResponse()
                    $rs = $resp.GetResponseStream()
                    $fs = [System.IO.File]::Create($destZip)
                    $sha = [System.Security.Cryptography.SHA256]::Create()
                    $buf = New-Object byte[] 65536
                    try {
                        while ($true) {
                            $n = $rs.Read($buf, 0, $buf.Length)
                            if ($n -le 0) { break }
                            $fs.Write($buf, 0, $n)
                            [void]$sha.TransformBlock($buf, 0, $n, $null, 0)
                            $dlSoFar += $n
                            if ($totalBytes -gt 0) {
                                $p = [int][Math]::Min(85, [Math]::Max(8, [Math]::Round(($dlSoFar * 75.0 / $totalBytes) + 8.0)))
                                $State.LlamaInstallState.pct = $p
                            }
                        }
                        [void]$sha.TransformFinalBlock([byte[]]@(), 0, 0)
                    } finally {
                        $fs.Dispose(); $rs.Dispose(); $resp.Close()
                    }
                    $actualHex = "sha256:" + (($sha.Hash | ForEach-Object { $_.ToString("x2") }) -join "")
                    $sha.Dispose()
                    if ($actualHex.ToLowerInvariant() -ne ([string]$a.digest).ToLowerInvariant()) {
                        throw "SHA-256 verification failed for $($a.name). Download aborted."
                    }
                    [void]$zipPaths.Add($destZip)
                }

                $State.LlamaInstallState.phase = "extracting"
                $State.LlamaInstallState.pct = 88
                $State.LlamaInstallState.message = "Extracting verified llama-server files..."
                $stageDir = Join-Path $tmpDir "stage"
                New-Item -ItemType Directory -Path $stageDir -Force | Out-Null
                Add-Type -AssemblyName System.IO.Compression.FileSystem -ErrorAction SilentlyContinue
                $stagePrefix = ([System.IO.Path]::GetFullPath($stageDir)).TrimEnd('\') + '\'
                foreach ($zp in $zipPaths) {
                    $za = [System.IO.Compression.ZipFile]::OpenRead($zp)
                    try {
                        foreach ($ent in $za.Entries) {
                            if (-not $ent.Name) { continue }
                            $target = [System.IO.Path]::GetFullPath((Join-Path $stageDir $ent.FullName))
                            if (-not $target.StartsWith($stagePrefix, [StringComparison]::OrdinalIgnoreCase)) {
                                throw "Refusing unsafe zip entry path: $($ent.FullName)"
                            }
                            $tDir = Split-Path -Parent $target
                            if (-not (Test-Path -LiteralPath $tDir)) { New-Item -ItemType Directory -Path $tDir -Force | Out-Null }
                            [System.IO.Compression.ZipFileExtensions]::ExtractToFile($ent, $target, $true)
                        }
                    } finally {
                        $za.Dispose()
                    }
                }
                $exeFound = Get-ChildItem -LiteralPath $stageDir -Filter "llama-server.exe" -Recurse -File | Select-Object -First 1
                if (-not $exeFound) { throw "Extracted archive did not contain llama-server.exe." }

                Stop-LlamaServerProcess -State $State | Out-Null
                if (Test-Path -LiteralPath $binDir) { Remove-Item -LiteralPath $binDir -Recurse -Force -ErrorAction SilentlyContinue }
                New-Item -ItemType Directory -Path $binDir -Force | Out-Null
                Copy-Item -Path (Join-Path $exeFound.DirectoryName "*") -Destination $binDir -Recurse -Force
                Get-ChildItem -LiteralPath $stageDir -Filter "*.dll" -Recurse -File -ErrorAction SilentlyContinue | ForEach-Object {
                    $dstDll = Join-Path $binDir $_.Name
                    if (-not (Test-Path -LiteralPath $dstDll)) {
                        Copy-Item -LiteralPath $_.FullName -Destination $dstDll -Force
                    }
                }

                $finalExe = Join-Path $binDir "llama-server.exe"
                $State.LlamaInstallState.phase = "verifying"
                $State.LlamaInstallState.pct = 95
                $State.LlamaInstallState.message = "Checking llama-server --version..."
                $verOut = ""
                try { $verOut = (& $finalExe --version 2>&1 | Out-String).Trim() } catch {}
                if (-not $verOut) { throw "llama-server.exe did not start cleanly on this PC." }
                $State.LlamaInstallState = @{
                    active  = $false
                    phase   = "done"
                    pct     = 100
                    message = "Installed llama-server ($($opt.variant), $($opt.tag))"
                    variant = [string]$opt.variant
                    tag     = [string]$opt.tag
                    exePath = $finalExe
                    error   = ""
                    done    = $true
                }
            } finally {
                if (Test-Path -LiteralPath $tmpDir) { Remove-Item -LiteralPath $tmpDir -Recurse -Force -ErrorAction SilentlyContinue }
            }
        } catch {
            $State.LlamaInstallState = @{
                active  = $false
                phase   = "error"
                pct     = 0
                message = ""
                error   = [string]$_.Exception.Message
                variant = [string]$ReqVariant
                tag     = ""
                done    = $false
            }
        }
    }).AddArgument($stRef).AddArgument($varRef)
    $handle = $ps.BeginInvoke()
    if ($State.ActiveAgentWorkers) {
        if ($State.AgentRunsLock) {
            [System.Threading.Monitor]::Enter($State.AgentRunsLock)
            try { [void]$State.ActiveAgentWorkers.Add(@{ PS = $ps; Handle = $handle }) } finally { [System.Threading.Monitor]::Exit($State.AgentRunsLock) }
        } else {
            [void]$State.ActiveAgentWorkers.Add(@{ PS = $ps; Handle = $handle })
        }
    }
    return @{ ok = $true; started = $true }
}

function global:Get-LocalGgufModels {
    param($State)
    $cfg = Get-LlamaServerConfig -State $State
    $dir = $cfg.modelsDir
    if (-not $dir -or -not (Test-Path -LiteralPath $dir -PathType Container)) { return @() }
    $allFiles = @(Get-ChildItem -LiteralPath $dir -Filter "*.gguf" -Recurse -File -ErrorAction SilentlyContinue)
    $mmprojByDir = @{}
    $groups = @{}
    foreach ($f in $allFiles) {
        $rel = $f.FullName.Substring($dir.Length).TrimStart('\', '/') -replace '\\', '/'
        if ($rel -match '(?i)(?:^|[-_./])mmproj') {
            $dn = $f.DirectoryName.ToLowerInvariant()
            if (-not $mmprojByDir.ContainsKey($dn)) { $mmprojByDir[$dn] = New-Object System.Collections.ArrayList }
            [void]$mmprojByDir[$dn].Add($f.FullName)
            continue
        }
        if (Test-GgufHelperFile -RelPath $rel) { continue }
        $bk = ($f.FullName -replace '-\d{5}-of-\d{5}\.gguf$', '.gguf').ToLowerInvariant()
        if (-not $groups.ContainsKey($bk)) { $groups[$bk] = New-Object System.Collections.ArrayList }
        [void]$groups[$bk].Add($f)
    }

    $out = New-Object System.Collections.ArrayList
    foreach ($gk in ($groups.Keys | Sort-Object)) {
        $parts = @($groups[$gk] | Sort-Object -Property FullName)
        $first = $parts[0]
        $totalBytes = [int64]0
        foreach ($pt in $parts) { $totalBytes += [int64]$pt.Length }
        $relName = $first.FullName.Substring($dir.Length).TrimStart('\', '/') -replace '\\', '/'
        $quant = Get-GgufQuantFromName -RelPath $relName
        $dn = $first.DirectoryName.ToLowerInvariant()
        $mmPath = ""
        if ($mmprojByDir.ContainsKey($dn)) {
            $bestMm = Select-BestMmprojFile -Files @($mmprojByDir[$dn].ToArray() | ForEach-Object { ([System.IO.Path]::GetFileName($_)) }) -LocalMode $true
            if ($bestMm) {
                $mmPath = @($mmprojByDir[$dn].ToArray() | Where-Object { ([System.IO.Path]::GetFileName($_)) -eq [string]$bestMm }) | Select-Object -First 1
            }
        }
        $layout = Get-GgufKvLayoutFromFile -FilePath $first.FullName -State $State
        $kvPerTokQ8 = [Math]::Round((Get-GgufKvBytesPerToken -Layout $layout -CacheType "q8_0") / 1KB, 1)
        $kvPerTokF16 = [Math]::Round((Get-GgufKvBytesPerToken -Layout $layout -CacheType "f16") / 1KB, 1)
        [void]$out.Add(@{
            name         = [string]([System.IO.Path]::GetFileNameWithoutExtension($first.Name -replace '-\d{5}-of-\d{5}\.gguf$', '.gguf'))
            relPath      = [string]$relName
            path         = [string]$first.FullName
            parts        = [int]$parts.Count
            quant        = [string]$quant
            sizeGb       = [Math]::Round($totalBytes / 1GB, 2)
            mmprojPath   = [string]$mmPath
            hasVision    = [bool]($mmPath.Length -gt 0)
            layout       = $layout
            kvKbPerTokQ8 = $kvPerTokQ8
            kvKbPerTokF16 = $kvPerTokF16
        })
    }
    return [object[]]@($out.ToArray())
}

function global:Start-HfGgufDownload {
    param($State, [string]$RepoId, [string]$Quant = "")
    if ($RepoId -notmatch '^[a-zA-Z0-9._-]+/[a-zA-Z0-9._-]+$') {
        return @{ ok = $false; error = "Invalid Hugging Face repo id." }
    }
    $lk = if ($State.LlamaLock) { $State.LlamaLock } else { $State.SettingsLock }
    [System.Threading.Monitor]::Enter($lk)
    try {
        if ($State.LlamaDownloadState -and $State.LlamaDownloadState.active) {
            return @{ ok = $false; error = "A GGUF download is already in progress." }
        }
        $State.LlamaDownloadCancel = $false
        $State.LlamaDownloadState = @{ active = $true; repo = $RepoId; quant = $Quant; file = ""; pct = 2; bytesDone = 0; bytesTotal = 0; note = ""; error = ""; done = $false }
    } finally {
        [System.Threading.Monitor]::Exit($lk)
    }

    $ps = [powershell]::Create()
    $ps.RunspacePool = $State.AgentPool
    [void]$ps.AddScript({
        param($State, $RepoId, $WantedQuant)
        $activePartPath = ""
        try {
            Add-Type -AssemblyName System.Web.Extensions -ErrorAction SilentlyContinue
            if (-not (Get-Command ConvertFrom-JsonLarge -ErrorAction SilentlyContinue)) { . $State.LibPath }
            if (-not (Get-Command Select-HfGgufBundle -ErrorAction SilentlyContinue) -and $State.LlamaGgufLibPath -and (Test-Path -LiteralPath $State.LlamaGgufLibPath)) { . $State.LlamaGgufLibPath }
            $apiUrl = "https://huggingface.co/api/models/$RepoId`?blobs=true"
            $req = [System.Net.HttpWebRequest]::Create($apiUrl)
            $req.Method = "GET"; $req.Timeout = 15000; $req.ReadWriteTimeout = 15000
            $req.UserAgent = "Onyx-Local-AI-Studio/1.7.4"
            $resp = $req.GetResponse()
            $sr = New-Object System.IO.StreamReader($resp.GetResponseStream(), [System.Text.Encoding]::UTF8)
            $data = ConvertFrom-JsonLarge -JsonText ($sr.ReadToEnd())
            $sr.Close(); $resp.Close()

            $bundle = Select-HfGgufBundle -Siblings @($data["siblings"]) -WantedQuant $WantedQuant
            if (-not $bundle.ok) { throw $bundle.error }
            $State.LlamaDownloadState.quant = [string]$bundle.quant
            $State.LlamaDownloadState.note = [string]$bundle.note

            $cfg = Get-LlamaServerConfig -State $State
            $safeFolder = ($RepoId -replace '[^a-zA-Z0-9._-]', '__')
            $destDir = Join-Path $cfg.modelsDir $safeFolder
            New-Item -ItemType Directory -Path $destDir -Force | Out-Null

            $queue = New-Object System.Collections.ArrayList
            foreach ($mf in $bundle.modelFiles) { [void]$queue.Add(@{ rfilename = [string]$mf.rfilename; size = [int64]$mf.size }) }
            if ($bundle.mmprojFile) {
                $mmSz = if ($bundle.ContainsKey("mmprojSizeBytes")) { [int64]$bundle.mmprojSizeBytes } else { [int64]([Math]::Round($bundle.mmprojSizeGb * 1GB)) }
                [void]$queue.Add(@{ rfilename = [string]$bundle.mmprojFile; size = $mmSz })
            }
            $grandTotal = [int64]0
            foreach ($q in $queue) { $grandTotal += [int64]$q.size }
            $State.LlamaDownloadState.bytesTotal = $grandTotal
            $soFar = [int64]0

            foreach ($qf in $queue) {
                if ($State.LlamaDownloadCancel) { throw "Download cancelled." }
                $rf = [string]$qf.rfilename
                $leaf = [System.IO.Path]::GetFileName($rf)
                $targetPath = Join-Path $destDir $leaf
                $partPath = "$targetPath.part"
                $State.LlamaDownloadState.file = $leaf
                if ((Test-Path -LiteralPath $targetPath -PathType Leaf) -and $qf.size -gt 0 -and (Get-Item -LiteralPath $targetPath).Length -eq $qf.size) {
                    $soFar += $qf.size
                    $State.LlamaDownloadState.bytesDone = $soFar
                    continue
                }
                $activePartPath = $partPath
                $encRf = (($rf -split '/') | ForEach-Object { [uri]::EscapeDataString($_) }) -join '/'
                $dlUrl = "https://huggingface.co/$RepoId/resolve/main/$encRf"
                $dReq = [System.Net.HttpWebRequest]::Create($dlUrl)
                $dReq.Method = "GET"; $dReq.AllowAutoRedirect = $true; $dReq.Timeout = 60000; $dReq.ReadWriteTimeout = 60000
                $dReq.UserAgent = "Onyx-Local-AI-Studio/1.7.4"
                $dResp = $dReq.GetResponse()
                $rs = $dResp.GetResponseStream()
                $fs = [System.IO.File]::Create($partPath)
                $buf = New-Object byte[] 131072
                try {
                    while ($true) {
                        if ($State.LlamaDownloadCancel) { throw "Download cancelled." }
                        $n = $rs.Read($buf, 0, $buf.Length)
                        if ($n -le 0) { break }
                        $fs.Write($buf, 0, $n)
                        $soFar += $n
                        $State.LlamaDownloadState.bytesDone = $soFar
                        if ($grandTotal -gt 0) {
                            $State.LlamaDownloadState.pct = [int][Math]::Min(99, [Math]::Round($soFar * 100.0 / $grandTotal))
                        }
                    }
                } finally {
                    $fs.Dispose(); $rs.Dispose(); $dResp.Close()
                }
                Move-Item -LiteralPath $partPath -Destination $targetPath -Force
                $activePartPath = ""
            }
            $State.LlamaDownloadState = @{
                active     = $false
                repo       = $RepoId
                quant      = [string]$bundle.quant
                file       = ""
                pct        = 100
                bytesDone  = $soFar
                bytesTotal = $grandTotal
                note       = [string]$bundle.note
                mmproj     = [string]$bundle.mmprojFile
                error      = ""
                done       = $true
            }
        } catch {
            if ($activePartPath -and (Test-Path -LiteralPath $activePartPath -PathType Leaf)) {
                Remove-Item -LiteralPath $activePartPath -Force -ErrorAction SilentlyContinue
            }
            $State.LlamaDownloadState = @{
                active     = $false
                repo       = $RepoId
                quant      = $WantedQuant
                file       = ""
                pct        = 0
                bytesDone  = 0
                bytesTotal = 0
                note       = ""
                error      = [string]$_.Exception.Message
                done       = $false
            }
        }
    }).AddArgument($State).AddArgument($RepoId).AddArgument($Quant)
    $handle = $ps.BeginInvoke()
    if ($State.ActiveAgentWorkers) {
        if ($State.AgentRunsLock) {
            [System.Threading.Monitor]::Enter($State.AgentRunsLock)
            try { [void]$State.ActiveAgentWorkers.Add(@{ PS = $ps; Handle = $handle }) } finally { [System.Threading.Monitor]::Exit($State.AgentRunsLock) }
        } else {
            [void]$State.ActiveAgentWorkers.Add(@{ PS = $ps; Handle = $handle })
        }
    }
    return @{ ok = $true; started = $true }
}

function global:Stop-HfGgufDownload {
    param($State)
    $State.LlamaDownloadCancel = $true
    return @{ ok = $true }
}

function global:Sync-LlamaServerProvider {
    param($State, [int]$Port, [string]$ModelAlias = "", [bool]$Enable = $true)
    if (-not (Get-Command Get-ProvidersConfig -ErrorAction SilentlyContinue)) { return }
    try {
        $list = @(Get-ProvidersConfig -State $State -MaskSecrets $false)
        $out = New-Object System.Collections.ArrayList
        $found = $false
        $baseUrl = "http://127.0.0.1:$Port/v1"
        foreach ($p in $list) {
            if ([string]$p.id -eq "local-llama-server") {
                $found = $true
                $mods = if ($ModelAlias) { @($ModelAlias) } else { @($p.models) }
                [void]$out.Add(@{
                    id = "local-llama-server"; name = "llama-server (Local)"; kind = "openai"
                    baseUrl = $baseUrl; enabled = $Enable; timeoutSec = 180; apiKey = ""; headers = @{}; models = [object[]]@($mods)
                })
            } else {
                [void]$out.Add($p)
            }
        }
        if (-not $found -and $Enable) {
            $mods = if ($ModelAlias) { @($ModelAlias) } else { @() }
            [void]$out.Add(@{
                id = "local-llama-server"; name = "llama-server (Local)"; kind = "openai"
                baseUrl = $baseUrl; enabled = $true; timeoutSec = 180; apiKey = ""; headers = @{}; models = [object[]]@($mods)
            })
        }
        [void](Save-ProvidersConfig -State $State -ProvidersList ([object[]]@($out.ToArray())))
    } catch {}
}

function global:Stop-LlamaServerProcess {
    param($State)
    $lk = if ($State.LlamaLock) { $State.LlamaLock } else { $State.SettingsLock }
    [System.Threading.Monitor]::Enter($lk)
    try {
        $stopped = $false
        if ($State.LlamaJob) {
            try { $State.LlamaJob.TerminateAndDispose() } catch {}
            $State.LlamaJob = $null
            $stopped = $true
        }
        if ($State.LlamaProc) {
            try {
                if (-not $State.LlamaProc.HasExited) {
                    $State.LlamaProc.Kill()
                    $stopped = $true
                }
            } catch {}
            try { $State.LlamaProc.Dispose() } catch {}
            $State.LlamaProc = $null
        }
        $State.LlamaActiveModel = ""
        $State.LlamaActiveModelPath = ""
        $State.LlamaActivePort = 0
    } finally {
        [System.Threading.Monitor]::Exit($lk)
    }
    if ($stopped) {
        try {
            $cfgStop = Get-LlamaServerConfig -State $State
            if ($cfgStop.autoRegister) {
                Sync-LlamaServerProvider -State $State -Port ([int]$cfgStop.port) -Enable $false
            }
        } catch {}
    }
    return @{ ok = $true; stopped = $stopped }
}

function global:Start-LlamaServerProcess {
    param($State, [string]$ModelPath, [string]$MmprojPath = "", [int]$CtxSize = 0, [int]$GpuLayers = -99, [string]$KvCacheType = "", [int]$FlashAttn = -1, [int]$Port = 0)
    $exe = Find-LlamaServerExe -State $State
    if (-not $exe) { return @{ ok = $false; error = "llama-server.exe not found. Install the prebuilt binary or set a custom executable path." } }
    if (-not $ModelPath -or -not (Test-Path -LiteralPath $ModelPath -PathType Leaf)) { return @{ ok = $false; error = "GGUF model file not found." } }
    if (-not ($ModelPath -match '(?i)\.gguf$')) { return @{ ok = $false; error = "Selected file is not a .gguf model." } }

    $cfg = Get-LlamaServerConfig -State $State
    $useCtx = if ($CtxSize -ge 2048) { [Math]::Min(131072, $CtxSize) } else { [int]$cfg.ctxSize }
    $useNgl = if ($GpuLayers -ge -1) { [Math]::Min(200, $GpuLayers) } else { [int]$cfg.gpuLayers }
    $useKv = if ($KvCacheType -in @("f16", "q8_0", "q4_0")) { $KvCacheType } else { [string]$cfg.kvCacheType }
    $useFa = if ($FlashAttn -eq 0) { $false } elseif ($FlashAttn -eq 1) { $true } else { [bool]$cfg.flashAttn }
    $usePort = if ($Port -ge 1024 -and $Port -le 65530) { $Port } else { [int]$cfg.port }

    # Auto-pair sibling mmproj if not explicitly provided
    $useMm = $MmprojPath
    if (-not $useMm -or -not (Test-Path -LiteralPath $useMm -PathType Leaf)) {
        $useMm = ""
        $parent = Split-Path -Parent $ModelPath
        $sibMms = @(Get-ChildItem -LiteralPath $parent -Filter "*mmproj*.gguf" -File -ErrorAction SilentlyContinue)
        if ($sibMms.Count -gt 0) {
            $bestMm = Select-BestMmprojFile -Files @($sibMms | ForEach-Object { $_.Name }) -LocalMode $true
            if ($bestMm) { $useMm = Join-Path $parent ([string]$bestMm) }
        }
    }

    Stop-LlamaServerProcess -State $State | Out-Null

    $alias = [System.IO.Path]::GetFileNameWithoutExtension($ModelPath -replace '-\d{5}-of-\d{5}\.gguf$', '.gguf')
    $argsList = New-Object System.Collections.ArrayList
    [void]$argsList.Add("-m"); [void]$argsList.Add("`"$ModelPath`"")
    if ($useMm) { [void]$argsList.Add("--mmproj"); [void]$argsList.Add("`"$useMm`"") }
    [void]$argsList.Add("-c"); [void]$argsList.Add("$useCtx")
    if ($useNgl -ge 0) { [void]$argsList.Add("-ngl"); [void]$argsList.Add("$useNgl") } else { [void]$argsList.Add("-ngl"); [void]$argsList.Add("99") }
    [void]$argsList.Add("-fa"); [void]$argsList.Add($(if ($useFa) { "on" } else { "off" }))
    [void]$argsList.Add("-ctk"); [void]$argsList.Add($useKv)
    [void]$argsList.Add("-ctv"); [void]$argsList.Add($useKv)
    [void]$argsList.Add("--alias"); [void]$argsList.Add("`"$alias`"")
    [void]$argsList.Add("--host"); [void]$argsList.Add("127.0.0.1")
    [void]$argsList.Add("--port"); [void]$argsList.Add("$usePort")
    [void]$argsList.Add("--jinja")

    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $exe
    $psi.Arguments = ($argsList.ToArray() -join " ")
    $psi.WorkingDirectory = Split-Path -Parent $exe
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true

    $lk = if ($State.LlamaLock) { $State.LlamaLock } else { $State.SettingsLock }
    [System.Threading.Monitor]::Enter($lk)
    try {
        $proc = [System.Diagnostics.Process]::Start($psi)
        try { $proc.BeginOutputReadLine(); $proc.BeginErrorReadLine() } catch {}
        if ('OnyxWinJobObject' -as [type]) {
            $job = New-Object OnyxWinJobObject ([uint64]0)
            if ($job.IsValid) {
                [void]$job.AssignProcess($proc)
                $State.LlamaJob = $job
            }
        }
        $State.LlamaProc = $proc
        $State.LlamaActiveModel = $alias
        $State.LlamaActiveModelPath = $ModelPath
        $State.LlamaActivePort = $usePort
    } finally {
        [System.Threading.Monitor]::Exit($lk)
    }

    # Wait briefly for /health (or early crash)
    $healthy = $false
    for ($i = 0; $i -lt 30; $i++) {
        Start-Sleep -Milliseconds 300
        if ($State.LlamaProc -and $State.LlamaProc.HasExited) {
            return @{ ok = $false; error = "llama-server exited early (code $($State.LlamaProc.ExitCode)). Check GPU driver or VRAM fit." }
        }
        try {
            $hr = Invoke-RestMethod -Uri "http://127.0.0.1:$usePort/health" -TimeoutSec 1 -ErrorAction Stop
            if ($hr -and ($hr.status -eq "ok" -or $hr.status -eq "loading model")) {
                if ($hr.status -eq "ok") { $healthy = $true; break }
            }
        } catch {}
    }

    [void](Save-LlamaServerConfig -State $State -Updates @{
        port = $usePort; ctxSize = $useCtx; gpuLayers = $useNgl; kvCacheType = $useKv; flashAttn = $useFa; lastModelPath = $ModelPath
    })
    if ($cfg.autoRegister) {
        Sync-LlamaServerProvider -State $State -Port $usePort -ModelAlias $alias -Enable $true
    }
    return @{ ok = $true; running = $true; healthy = $healthy; port = $usePort; model = $alias; mmproj = $useMm; baseUrl = "http://127.0.0.1:$usePort/v1" }
}

function global:Get-LlamaServerStatus {
    param($State)
    $cfg = Get-LlamaServerConfig -State $State
    $exe = Find-LlamaServerExe -State $State
    $running = $false
    $pidVal = 0
    $healthy = $false
    if ($State.LlamaProc) {
        try {
            if (-not $State.LlamaProc.HasExited) {
                $running = $true
                $pidVal = $State.LlamaProc.Id
            }
        } catch {}
    }
    $activePort = if ($running -and $State.LlamaActivePort -gt 0) { [int]$State.LlamaActivePort } else { [int]$cfg.port }
    if ($running) {
        try {
            $hr = Invoke-RestMethod -Uri "http://127.0.0.1:$activePort/health" -TimeoutSec 1 -ErrorAction Stop
            $healthy = ($hr -and $hr.status -eq "ok")
        } catch {}
    }
    return @{
        ok            = $true
        installed     = ($exe.Length -gt 0)
        exePath       = $exe
        recommended     = [string](Get-LlamaRecommendedVariants | Select-Object -First 1)
        variants        = [object[]]@(Get-LlamaRecommendedVariants)
        running       = $running
        healthy       = $healthy
        pid           = $pidVal
        port          = $activePort
        activeModel   = [string]$State.LlamaActiveModel
        activeModelPath = [string]$State.LlamaActiveModelPath
        config        = $cfg
        installState  = if ($State.LlamaInstallState) { $State.LlamaInstallState } else { @{ active = $false } }
        downloadState = if ($State.LlamaDownloadState) { $State.LlamaDownloadState } else { @{ active = $false } }
        models        = @(Get-LocalGgufModels -State $State)
    }
}
