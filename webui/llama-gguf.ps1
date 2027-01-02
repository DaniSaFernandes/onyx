# Onyx — GGUF Header KV-Cache Parser, Smart Quant/Vision Pairing & Native llama-server Manager
# Pure Windows PowerShell 5.1 + .NET Framework 4.8 (zero Docker, zero Python, zero external deps)

if (-not ([System.Management.Automation.PSTypeName]'OnyxWinJobObject').Type) {
    Add-Type -TypeDefinition @"
using System;
using System.Diagnostics;
using System.Runtime.InteropServices;
public sealed class OnyxWinJobObject : IDisposable {
    private IntPtr _handle = IntPtr.Zero;
    [StructLayout(LayoutKind.Sequential)]
    struct JOBOBJECT_BASIC_LIMIT_INFORMATION {
        public long PerProcessUserTimeLimit;
        public long PerJobUserTimeLimit;
        public uint LimitFlags;
        public UIntPtr MinimumWorkingSetSize;
        public UIntPtr MaximumWorkingSetSize;
        public uint ActiveProcessLimit;
        public UIntPtr Affinity;
        public uint PriorityClass;
        public uint SchedulingClass;
    }
    [StructLayout(LayoutKind.Sequential)]
    struct IO_COUNTERS {
        public ulong ReadOperationCount;
        public ulong WriteOperationCount;
        public ulong OtherOperationCount;
        public ulong ReadTransferCount;
        public ulong WriteTransferCount;
        public ulong OtherTransferCount;
    }
    [StructLayout(LayoutKind.Sequential)]
    struct JOBOBJECT_EXTENDED_LIMIT_INFORMATION {
        public JOBOBJECT_BASIC_LIMIT_INFORMATION BasicLimitInformation;
        public IO_COUNTERS IoInfo;
        public UIntPtr ProcessMemoryLimit;
        public UIntPtr JobMemoryLimit;
        public UIntPtr PeakProcessMemoryUsed;
        public UIntPtr PeakJobMemoryUsed;
    }
    const uint JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE = 0x2000;
    const uint JOB_OBJECT_LIMIT_JOB_MEMORY = 0x0200;
    const int JobObjectExtendedLimitInformation = 9;
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    static extern IntPtr CreateJobObject(IntPtr lpJobAttributes, string lpName);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool SetInformationJobObject(IntPtr hJob, int infoClass, ref JOBOBJECT_EXTENDED_LIMIT_INFORMATION info, uint length);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool AssignProcessToJobObject(IntPtr hJob, IntPtr hProcess);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool TerminateJobObject(IntPtr hJob, uint uExitCode);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool CloseHandle(IntPtr hObject);
    public bool IsValid { get { return _handle != IntPtr.Zero; } }
    public bool KillOnCloseConfigured { get; private set; }
    public bool MemoryLimitApplied { get; private set; }
    public int LastWin32Error { get; private set; }
    public OnyxWinJobObject(ulong jobMemoryLimitBytes) {
        _handle = CreateJobObject(IntPtr.Zero, null);
        if (_handle == IntPtr.Zero) {
            LastWin32Error = Marshal.GetLastWin32Error();
            return;
        }
        var info = new JOBOBJECT_EXTENDED_LIMIT_INFORMATION();
        info.BasicLimitInformation.LimitFlags = JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE;
        if (jobMemoryLimitBytes > 0) {
            info.BasicLimitInformation.LimitFlags |= JOB_OBJECT_LIMIT_JOB_MEMORY;
            info.JobMemoryLimit = new UIntPtr(jobMemoryLimitBytes);
            MemoryLimitApplied = true;
        }
        uint len = (uint)Marshal.SizeOf(typeof(JOBOBJECT_EXTENDED_LIMIT_INFORMATION));
        if (!SetInformationJobObject(_handle, JobObjectExtendedLimitInformation, ref info, len)) {
            LastWin32Error = Marshal.GetLastWin32Error();
            if (MemoryLimitApplied) {
                info = new JOBOBJECT_EXTENDED_LIMIT_INFORMATION();
                info.BasicLimitInformation.LimitFlags = JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE;
                MemoryLimitApplied = false;
                if (SetInformationJobObject(_handle, JobObjectExtendedLimitInformation, ref info, len)) {
                    KillOnCloseConfigured = true;
                    LastWin32Error = 0;
                } else {
                    LastWin32Error = Marshal.GetLastWin32Error();
                }
            }
        } else {
            KillOnCloseConfigured = true;
            LastWin32Error = 0;
        }
    }
    public bool AssignProcess(Process proc) {
        if (_handle == IntPtr.Zero || proc == null) { LastWin32Error = 6; return false; }
        try {
            if (proc.HasExited) { LastWin32Error = 87; return false; }
            bool ok = AssignProcessToJobObject(_handle, proc.Handle);
            LastWin32Error = ok ? 0 : Marshal.GetLastWin32Error();
            return ok;
        } catch (Exception) {
            LastWin32Error = Marshal.GetLastWin32Error();
            return false;
        }
    }
    public void Terminate(uint exitCode) {
        if (_handle != IntPtr.Zero) { try { TerminateJobObject(_handle, exitCode); } catch {} }
    }
    public void TerminateAndDispose() {
        Terminate(1);
        Dispose();
    }
    public void Dispose() {
        if (_handle != IntPtr.Zero) {
            try { CloseHandle(_handle); } catch {}
            _handle = IntPtr.Zero;
        }
    }
}
"@ -ErrorAction SilentlyContinue
}

if (-not ([System.Management.Automation.PSTypeName]'OnyxProcessLogCapture').Type) {
    Add-Type -TypeDefinition @"
using System;
using System.Collections.Generic;
using System.Diagnostics;

public sealed class OnyxProcessLogCapture {
    private readonly object _lock = new object();
    private readonly Queue<string> _lines = new Queue<string>();
    private readonly int _maxLines;

    public OnyxProcessLogCapture(int maxLines) {
        _maxLines = maxLines > 10 ? maxLines : 120;
    }

    public void AddLine(string line) {
        if (string.IsNullOrWhiteSpace(line)) return;
        string clean = line.Replace("\r", " ").Replace("\n", " ").Replace("\0", " ").Trim();
        if (clean.Length == 0) return;
        if (clean.Length > 600) clean = clean.Substring(0, 600) + "...";
        string stamped = "[" + DateTime.Now.ToString("HH:mm:ss") + "] " + clean;
        lock (_lock) {
            _lines.Enqueue(stamped);
            while (_lines.Count > _maxLines) _lines.Dequeue();
        }
    }

    private void OnData(object sender, DataReceivedEventArgs e) {
        if (e != null && !string.IsNullOrWhiteSpace(e.Data)) {
            AddLine(e.Data);
        }
    }

    public void Attach(Process proc) {
        if (proc == null) return;
        proc.OutputDataReceived += OnData;
        proc.ErrorDataReceived += OnData;
    }

    public string[] GetTail(int count) {
        lock (_lock) {
            string[] arr = _lines.ToArray();
            if (count > 0 && arr.Length > count) {
                string[] sub = new string[count];
                Array.Copy(arr, arr.Length - count, sub, 0, count);
                return sub;
            }
            return arr;
        }
    }
}
"@ -ErrorAction SilentlyContinue
}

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
        $req.UserAgent = "Onyx-Local-AI-Studio/1.8.1"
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
# Native llama-server.exe Backend Manager (with Power-User Transparency & Job Object)
# ==============================================================================

function global:Get-LlamaServerPidFilePath {
    param($State)
    if ($State -and $State.DataDir) { return (Join-Path $State.DataDir "llama_server.pid") }
    return ""
}

function global:Clear-StaleLlamaServerPid {
    param($State)
    $pidFile = Get-LlamaServerPidFilePath -State $State
    if (-not $pidFile -or -not (Test-Path -LiteralPath $pidFile -PathType Leaf)) { return $false }
    $cleaned = $false
    try {
        $raw = ([System.IO.File]::ReadAllText($pidFile, [System.Text.Encoding]::UTF8) -replace "^\uFEFF", "").Trim()
        if ($raw) {
            $info = $raw | ConvertFrom-Json
            $stalePid = 0
            if ($info -and $info.pid) { [void][int]::TryParse([string]$info.pid, [ref]$stalePid) }
            if ($stalePid -gt 0) {
                $p = Get-Process -Id $stalePid -ErrorAction SilentlyContinue
                if ($p) {
                    $pName = ([string]$p.ProcessName).ToLowerInvariant()
                    $pPath = ""
                    try { $pPath = ([string]$p.Path).ToLowerInvariant() } catch {}
                    $recordedExe = if ($info.exe) { ([string]$info.exe).ToLowerInvariant() } else { "" }
                    $isLlama = ($pName -match 'llama-server|ik_llama') -or ($recordedExe -and $pPath -and ($pPath -eq $recordedExe))
                    if ($isLlama) {
                        Stop-Process -Id $stalePid -Force -ErrorAction SilentlyContinue
                        $cleaned = $true
                    }
                }
            }
        }
    } catch {}
    try { Remove-Item -LiteralPath $pidFile -Force -ErrorAction SilentlyContinue } catch {}
    return $cleaned
}

function global:Split-CliArgsString {
    param([string]$RawArgs = "")
    if ([string]::IsNullOrWhiteSpace($RawArgs)) { return @() }
    # Strip CR, LF, and NUL bytes so arguments stay strictly single-line
    $s = ($RawArgs -replace '[\r\n\0]', ' ').Trim()
    if (-not $s) { return @() }
    $tokens = New-Object System.Collections.ArrayList
    $sb = New-Object System.Text.StringBuilder
    $inDouble = $false
    $inSingle = $false
    $hasToken = $false
    $len = $s.Length
    for ($i = 0; $i -lt $len; $i++) {
        $ch = $s[$i]
        if ($inDouble) {
            if ($ch -eq '\') {
                $bsCount = 0
                while ($i -lt $len -and $s[$i] -eq '\') { $bsCount++; $i++ }
                if ($i -lt $len -and $s[$i] -eq '"') {
                    $half = [int][Math]::Floor($bsCount / 2)
                    if ($half -gt 0) { [void]$sb.Append(('\' * $half)) }
                    if (($bsCount % 2) -eq 1) {
                        [void]$sb.Append('"')
                    } else {
                        $inDouble = $false
                    }
                } else {
                    [void]$sb.Append(('\' * $bsCount))
                    $i--
                }
            } elseif ($ch -eq '"') {
                $inDouble = $false
            } else {
                [void]$sb.Append($ch)
            }
            $hasToken = $true
        } elseif ($inSingle) {
            if ($ch -eq "'") {
                $inSingle = $false
            } else {
                [void]$sb.Append($ch)
            }
            $hasToken = $true
        } else {
            if ([char]::IsWhiteSpace($ch)) {
                if ($hasToken) {
                    [void]$tokens.Add($sb.ToString())
                    [void]$sb.Clear()
                    $hasToken = $false
                }
            } elseif ($ch -eq '"') {
                $inDouble = $true
                $hasToken = $true
            } elseif ($ch -eq "'") {
                $inSingle = $true
                $hasToken = $true
            } else {
                [void]$sb.Append($ch)
                $hasToken = $true
            }
        }
    }
    if ($hasToken) {
        [void]$tokens.Add($sb.ToString())
    }
    return [string[]]@($tokens.ToArray())
}

function global:Format-CliArgToken {
    param([string]$Token)
    if ($null -eq $Token) { return '""' }
    if ($Token.Length -eq 0) { return '""' }
    if ($Token -notmatch '[\s"]') { return $Token }
    # Windows CommandLineToArgvW safe quoting
    $escaped = [regex]::Replace($Token, '(\\*)"', '$1$1\"')
    $escaped = [regex]::Replace($escaped, '(\\+)$', '$1$1')
    return "`"$escaped`""
}

function global:Get-LlamaNormalizedModelKey {
    param([string]$ModelPath)
    if ([string]::IsNullOrWhiteSpace($ModelPath)) { return "" }
    try { return [System.IO.Path]::GetFullPath($ModelPath.Trim()).ToLowerInvariant() } catch { return $ModelPath.Trim().ToLowerInvariant() }
}

function global:Get-LlamaModelExtraArgs {
    param($Config, [string]$ModelPath)
    if (-not $Config -or -not $Config.modelExtraArgs -or [string]::IsNullOrWhiteSpace($ModelPath)) { return "" }
    $map = $Config.modelExtraArgs
    $norm = Get-LlamaNormalizedModelKey -ModelPath $ModelPath
    if ($norm -and ($map -is [System.Collections.IDictionary]) -and $map.ContainsKey($norm)) {
        return ([string]$map[$norm]).Trim()
    }
    $leaf = ""
    try { $leaf = [System.IO.Path]::GetFileName($ModelPath).ToLowerInvariant() } catch {}
    if ($leaf -and ($map -is [System.Collections.IDictionary]) -and $map.ContainsKey($leaf)) {
        return ([string]$map[$leaf]).Trim()
    }
    return ""
}

function global:Get-LlamaServerConfig {
    param($State)
    $defBinDir = if ($State -and $State.DataDir) { [string](Join-Path $State.DataDir "llama_bin") } else { "" }
    $defModDir = if ($State -and $State.DataDir) { [string](Join-Path $State.DataDir "gguf_models") } else { "" }
    $cfg = @{
        customExePath  = ""
        modelsDir      = $defModDir
        extraModelDirs = @()
        modelExtraArgs = @{}
        port           = 8085
        gpuLayers      = -1
        threads        = 0
        ctxSize        = 8192
        flashAttn      = $true
        kvCacheType    = "q8_0"
        autoRegister   = $true
        autoStart      = $false
        lastModelPath  = ""
        binDir         = $defBinDir
    }
    $fp = if ($State -and $State.LlamaConfigFile) { $State.LlamaConfigFile } else { "" }
    if (-not $fp) { return $cfg }
    $lk = if ($State.LlamaLock) { $State.LlamaLock } else { $State.SettingsLock }
    $acquired = $false
    try {
        if ($lk) { [System.Threading.Monitor]::Enter($lk); $acquired = $true }
        if (-not (Test-Path -LiteralPath $fp -PathType Leaf)) { return $cfg }
        $raw = ""
        for ($try = 0; $try -lt 3; $try++) {
            try {
                $raw = ([System.IO.File]::ReadAllText($fp, [System.Text.Encoding]::UTF8) -replace "^\uFEFF", "").Trim()
                break
            } catch [System.IO.IOException] {
                Start-Sleep -Milliseconds 25
            }
        }
        if (-not $raw) { return $cfg }
        $p = $raw | ConvertFrom-Json
        if ($p.customExePath) { $cfg.customExePath = ([string]$p.customExePath).Trim() }
        if ($p.modelsDir) { $cfg.modelsDir = ([string]$p.modelsDir).Trim() }
        if ($p.extraModelDirs) {
            $edList = New-Object System.Collections.ArrayList
            $seenEd = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
            foreach ($ed in @($p.extraModelDirs)) {
                $eds = ([string]$ed).Trim()
                if ($eds -and $seenEd.Add($eds)) { [void]$edList.Add($eds) }
            }
            $cfg.extraModelDirs = [string[]]@($edList.ToArray())
        }
        if ($p.modelExtraArgs) {
            $mea = @{}
            if ($p.modelExtraArgs -is [System.Collections.IDictionary]) {
                foreach ($mk in $p.modelExtraArgs.Keys) {
                    $mv = ([string]$p.modelExtraArgs[$mk] -replace '[\r\n\0]', ' ').Trim()
                    if ($mk -and $mv) { $mea[(Get-LlamaNormalizedModelKey -ModelPath ([string]$mk))] = $mv }
                }
            } elseif ($p.modelExtraArgs.PSObject) {
                foreach ($mp in $p.modelExtraArgs.PSObject.Properties) {
                    $mv = ([string]$mp.Value -replace '[\r\n\0]', ' ').Trim()
                    if ($mp.Name -and $mv) { $mea[(Get-LlamaNormalizedModelKey -ModelPath ([string]$mp.Name))] = $mv }
                }
            }
            $cfg.modelExtraArgs = $mea
        }
        if ($p.port -and [int]$p.port -ge 1024 -and [int]$p.port -le 65530) { $cfg.port = [int]$p.port }
        if ($null -ne $p.gpuLayers) { $cfg.gpuLayers = [Math]::Max(-1, [Math]::Min(999, [int]$p.gpuLayers)) }
        if ($null -ne $p.threads) { $cfg.threads = [Math]::Max(0, [Math]::Min(256, [int]$p.threads)) }
        if ($p.ctxSize -and [int]$p.ctxSize -ge 2048) { $cfg.ctxSize = [Math]::Min(131072, [int]$p.ctxSize) }
        if ($null -ne $p.flashAttn) { $cfg.flashAttn = [bool]$p.flashAttn }
        if ($p.kvCacheType -in @("f16", "q8_0", "q4_0")) { $cfg.kvCacheType = [string]$p.kvCacheType }
        if ($null -ne $p.autoRegister) { $cfg.autoRegister = [bool]$p.autoRegister }
        if ($null -ne $p.autoStart) { $cfg.autoStart = [bool]$p.autoStart }
        if ($p.lastModelPath) { $cfg.lastModelPath = [string]$p.lastModelPath }
    } catch {} finally {
        if ($acquired -and $lk) { [System.Threading.Monitor]::Exit($lk) }
    }
    return $cfg
}

function global:Save-LlamaServerConfig {
    param($State, $Updates)
    $cur = Get-LlamaServerConfig -State $State
    $getU = {
        param([string]$K)
        if ($Updates -is [System.Collections.IDictionary]) {
            if ($Updates.ContainsKey($K)) { return @{ Has = $true; Val = $Updates[$K] } }
        } elseif ($Updates -and $Updates.PSObject -and $Updates.PSObject.Properties[$K]) {
            return @{ Has = $true; Val = $Updates.PSObject.Properties[$K].Value }
        }
        return @{ Has = $false; Val = $null }
    }
    if ($Updates) {
        $u = & $getU "customExePath"; if ($u.Has) { $cur.customExePath = ([string]$u.Val).Trim().Trim('"') }
        $u = & $getU "modelsDir"; if ($u.Has -and ([string]$u.Val).Trim()) { $cur.modelsDir = ([string]$u.Val).Trim() }
        $u = & $getU "extraModelDirs"
        if ($u.Has) {
            $edClean = New-Object System.Collections.ArrayList
            $seenEd = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
            foreach ($ed in @($u.Val)) {
                $eds = ([string]$ed).Trim().Trim('"')
                if ($eds -and $seenEd.Add($eds)) { [void]$edClean.Add($eds) }
            }
            $cur.extraModelDirs = [string[]]@($edClean.ToArray())
        }
        $u = & $getU "modelExtraArgs"
        if ($u.Has) {
            $mea = @{}
            if ($u.Val -is [System.Collections.IDictionary]) {
                foreach ($mk in $u.Val.Keys) {
                    $mv = ([string]$u.Val[$mk] -replace '[\r\n\0]', ' ').Trim()
                    if ($mk -and $mv) { $mea[(Get-LlamaNormalizedModelKey -ModelPath ([string]$mk))] = $mv }
                }
            } elseif ($u.Val -and $u.Val.PSObject) {
                foreach ($mp in $u.Val.PSObject.Properties) {
                    $mv = ([string]$mp.Value -replace '[\r\n\0]', ' ').Trim()
                    if ($mp.Name -and $mv) { $mea[(Get-LlamaNormalizedModelKey -ModelPath ([string]$mp.Name))] = $mv }
                }
            }
            $cur.modelExtraArgs = $mea
        }
        # Convenience patch: set/clear extraArgs for a single model path without clobbering others
        $uPath = & $getU "modelPath"; $uExtra = & $getU "extraArgs"
        if ($uPath.Has -and $uExtra.Has -and ([string]$uPath.Val).Trim()) {
            $nk = Get-LlamaNormalizedModelKey -ModelPath ([string]$uPath.Val)
            $ev = ([string]$uExtra.Val -replace '[\r\n\0]', ' ').Trim()
            if (-not ($cur.modelExtraArgs -is [System.Collections.IDictionary])) { $cur.modelExtraArgs = @{} }
            if ($ev) { $cur.modelExtraArgs[$nk] = $ev }
            elseif ($cur.modelExtraArgs.ContainsKey($nk)) { $cur.modelExtraArgs.Remove($nk) }
        }
        $u = & $getU "port"; if ($u.Has) { $pv = 0; if ([int]::TryParse([string]$u.Val, [ref]$pv) -and $pv -ge 1024 -and $pv -le 65530) { $cur.port = $pv } }
        $u = & $getU "gpuLayers"; if ($u.Has) { $gv = -1; if ([int]::TryParse([string]$u.Val, [ref]$gv)) { $cur.gpuLayers = [Math]::Max(-1, [Math]::Min(999, $gv)) } }
        $u = & $getU "threads"; if ($u.Has) { $tv = 0; if ([int]::TryParse([string]$u.Val, [ref]$tv)) { $cur.threads = [Math]::Max(0, [Math]::Min(256, $tv)) } }
        $u = & $getU "ctxSize"; if ($u.Has) { $cv = 8192; if ([int]::TryParse([string]$u.Val, [ref]$cv)) { $cur.ctxSize = [Math]::Max(2048, [Math]::Min(131072, $cv)) } }
        $u = & $getU "flashAttn"; if ($u.Has) { $cur.flashAttn = [bool]$u.Val }
        $u = & $getU "kvCacheType"; if ($u.Has -and $u.Val -in @("f16", "q8_0", "q4_0")) { $cur.kvCacheType = [string]$u.Val }
        $u = & $getU "autoRegister"; if ($u.Has) { $cur.autoRegister = [bool]$u.Val }
        $u = & $getU "autoStart"; if ($u.Has) { $cur.autoStart = [bool]$u.Val }
        $u = & $getU "lastModelPath"; if ($u.Has) { $cur.lastModelPath = [string]$u.Val }
    }
    $fp = $State.LlamaConfigFile
    $lk = if ($State.LlamaLock) { $State.LlamaLock } else { $State.SettingsLock }
    [System.Threading.Monitor]::Enter($lk)
    try {
        $dir = Split-Path -Parent $fp
        if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
        $tmp = "$fp.tmp"
        $saveObj = @{
            customExePath  = $cur.customExePath
            modelsDir      = $cur.modelsDir
            extraModelDirs = [string[]]@($cur.extraModelDirs)
            modelExtraArgs = $cur.modelExtraArgs
            port           = $cur.port
            gpuLayers      = $cur.gpuLayers
            threads        = $cur.threads
            ctxSize        = $cur.ctxSize
            flashAttn      = $cur.flashAttn
            kvCacheType    = $cur.kvCacheType
            autoRegister   = $cur.autoRegister
            autoStart      = $cur.autoStart
            lastModelPath  = $cur.lastModelPath
        }
        [System.IO.File]::WriteAllText($tmp, (ConvertTo-JsonLarge -InputObject $saveObj), (New-Object System.Text.UTF8Encoding($false)))
        Move-Item -LiteralPath $tmp -Destination $fp -Force
    } finally {
        [System.Threading.Monitor]::Exit($lk)
    }
    return $cur
}

function global:Get-LlamaServerExeInfo {
    param($State, [string]$CustomExeOverride = "")
    $cfg = Get-LlamaServerConfig -State $State
    $customCand = if (-not [string]::IsNullOrWhiteSpace($CustomExeOverride)) { $CustomExeOverride.Trim().Trim('"') } else { $cfg.customExePath }
    if ($customCand -and ($customCand -match '(?i)\.exe$') -and (Test-Path -LiteralPath $customCand -PathType Leaf)) {
        return @{ path = [string]$customCand; source = "custom" }
    }
    if ($cfg.binDir -and (Test-Path -LiteralPath $cfg.binDir -PathType Container)) {
        $hit = Get-ChildItem -LiteralPath $cfg.binDir -Filter "llama-server.exe" -Recurse -File -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($hit) { return @{ path = [string]$hit.FullName; source = "managed" } }
    }
    $cmd = Get-Command llama-server -ErrorAction SilentlyContinue
    if ($cmd -and $cmd.Source -and (Test-Path -LiteralPath $cmd.Source)) {
        return @{ path = [string]$cmd.Source; source = "path" }
    }
    return @{ path = ""; source = "none" }
}

function global:Find-LlamaServerExe {
    param($State)
    return [string](Get-LlamaServerExeInfo -State $State).path
}

function global:Test-LlamaServerExe {
    param([string]$ExePath)
    $clean = ([string]$ExePath).Trim().Trim('"')
    if (-not $clean) { return @{ ok = $false; exePath = ""; version = ""; exitCode = -1; error = "Executable path is empty." } }
    if (-not ($clean -match '(?i)\.exe$')) { return @{ ok = $false; exePath = $clean; version = ""; exitCode = -1; error = "Path must point to a .exe file." } }
    if (-not (Test-Path -LiteralPath $clean -PathType Leaf)) { return @{ ok = $false; exePath = $clean; version = ""; exitCode = -1; error = "File not found: $clean" } }
    $proc = $null
    try {
        $psi = New-Object System.Diagnostics.ProcessStartInfo
        $psi.FileName = $clean
        $psi.Arguments = "--version"
        $psi.WorkingDirectory = Split-Path -Parent $clean
        $psi.UseShellExecute = $false
        $psi.CreateNoWindow = $true
        $psi.RedirectStandardOutput = $true
        $psi.RedirectStandardError = $true
        $proc = [System.Diagnostics.Process]::Start($psi)
        $outTask = $proc.StandardOutput.ReadToEndAsync()
        $errTask = $proc.StandardError.ReadToEndAsync()
        if (-not $proc.WaitForExit(5000)) {
            try { $proc.Kill() } catch {}
            return @{ ok = $false; exePath = $clean; version = ""; exitCode = -1; error = "Timed out running --version (5s)." }
        }
        $stdOut = try { $outTask.Result.Trim() } catch { "" }
        $stdErr = try { $errTask.Result.Trim() } catch { "" }
        $combined = if ($stdOut) { $stdOut } else { $stdErr }
        $firstLine = if ($combined) { (($combined -split "`r?`n") | Where-Object { $_.Trim() } | Select-Object -First 2) -join " | " } else { "" }
        return @{
            ok       = ($proc.ExitCode -eq 0 -or $firstLine.Length -gt 0)
            exePath  = $clean
            version  = $firstLine
            exitCode = [int]$proc.ExitCode
            error    = if ($proc.ExitCode -ne 0 -and -not $firstLine) { "Exited with code $($proc.ExitCode)." } else { "" }
        }
    } catch {
        return @{ ok = $false; exePath = $clean; version = ""; exitCode = -1; error = [string]$_.Exception.Message }
    } finally {
        if ($proc) { try { $proc.Dispose() } catch {} }
    }
}

function global:Build-LlamaServerCommandArgs {
    param(
        $State = $null,
        $Config = $null,
        [string]$ModelPath = "",
        [string]$MmprojPath = "",
        [int]$Port = 0,
        [int]$CtxSize = 0,
        [int]$GpuLayers = -99,
        [int]$Threads = -1,
        [int]$FlashAttn = -1,
        [string]$KvCacheType = "",
        [string]$ExtraArgs = "",
        [string]$ExePathOverride = "",
        [switch]$UseSavedExtraArgs
    )
    $cfg = if ($Config) { $Config } elseif ($State) { Get-LlamaServerConfig -State $State } else { @{
        customExePath = ""; modelsDir = ""; port = 8085; gpuLayers = -1; threads = 0; ctxSize = 8192; flashAttn = $true; kvCacheType = "q8_0"; modelExtraArgs = @{}
    }}
    $exeInfo = if ($ExePathOverride -and ($ExePathOverride -match '(?i)\.exe$')) {
        @{ path = $ExePathOverride.Trim().Trim('"'); source = "custom" }
    } elseif ($State) {
        Get-LlamaServerExeInfo -State $State
    } elseif ($cfg.customExePath) {
        @{ path = [string]$cfg.customExePath; source = "custom" }
    } else {
        @{ path = "llama-server.exe"; source = "none" }
    }
    $exePath = if ($exeInfo.path) { [string]$exeInfo.path } else { "llama-server.exe" }

    $useCtx = if ($CtxSize -ge 2048) { [Math]::Min(131072, $CtxSize) } else { [int]$cfg.ctxSize }
    $useNgl = if ($GpuLayers -ge -1) { [Math]::Min(999, $GpuLayers) } else { [int]$cfg.gpuLayers }
    $useThr = if ($Threads -ge 0) { [Math]::Min(256, $Threads) } else { [int]$cfg.threads }
    $useKv = if ($KvCacheType -in @("f16", "q8_0", "q4_0")) { $KvCacheType } else { [string]$cfg.kvCacheType }
    $useFa = if ($FlashAttn -eq 0) { $false } elseif ($FlashAttn -eq 1) { $true } else { [bool]$cfg.flashAttn }
    $usePort = if ($Port -ge 1024 -and $Port -le 65530) { $Port } else { [int]$cfg.port }

    $effExtra = if ($UseSavedExtraArgs -and -not $PSBoundParameters.ContainsKey("ExtraArgs") -and $ModelPath) {
        Get-LlamaModelExtraArgs -Config $cfg -ModelPath $ModelPath
    } else {
        ([string]$ExtraArgs -replace '[\r\n\0]', ' ').Trim()
    }

    $alias = if ($ModelPath) {
        [System.IO.Path]::GetFileNameWithoutExtension(($ModelPath -replace '-\d{5}-of-\d{5}\.gguf$', '.gguf'))
    } else { "model" }

    $tokens = New-Object System.Collections.ArrayList
    $modelDisplay = if ($ModelPath) { $ModelPath } else { "<model.gguf>" }
    [void]$tokens.Add("-m"); [void]$tokens.Add($modelDisplay)
    if ($MmprojPath) { [void]$tokens.Add("--mmproj"); [void]$tokens.Add($MmprojPath) }
    [void]$tokens.Add("-c"); [void]$tokens.Add("$useCtx")
    [void]$tokens.Add("-ngl"); [void]$tokens.Add($(if ($useNgl -ge 0) { "$useNgl" } else { "999" }))
    if ($useThr -gt 0) { [void]$tokens.Add("-t"); [void]$tokens.Add("$useThr") }
    [void]$tokens.Add("-fa"); [void]$tokens.Add($(if ($useFa) { "on" } else { "off" }))
    if ($useKv -ne "f16") {
        [void]$tokens.Add("-ctk"); [void]$tokens.Add($useKv)
        [void]$tokens.Add("-ctv"); [void]$tokens.Add($useKv)
    }
    [void]$tokens.Add("--alias"); [void]$tokens.Add($alias)
    [void]$tokens.Add("--host"); [void]$tokens.Add("127.0.0.1")
    [void]$tokens.Add("--port"); [void]$tokens.Add("$usePort")
    [void]$tokens.Add("--jinja")
    [void]$tokens.Add("--metrics")

    $warnings = New-Object System.Collections.ArrayList
    if ($effExtra) {
        foreach ($et in @(Split-CliArgsString -RawArgs $effExtra)) {
            $etStr = [string]$et
            if ($etStr -match '^--?(no-mmap|mlock|direct-io|defrag-thold|dt)$') {
                $wMsg = "Flag '$etStr' was removed or changed in newer llama.cpp builds and may cause startup to fail."
                if (-not ($warnings -contains $wMsg)) { [void]$warnings.Add($wMsg) }
            }
            [void]$tokens.Add($etStr)
        }
    }

    $argsArr = [string[]]@($tokens.ToArray())
    $argsStr = (@($argsArr | ForEach-Object { Format-CliArgToken -Token $_ }) -join " ")
    $fullCmd = (Format-CliArgToken -Token $exePath) + " " + $argsStr

    return @{
        exePath     = $exePath
        exeSource   = [string]$exeInfo.source
        alias       = $alias
        ctxSize     = $useCtx
        gpuLayers   = $useNgl
        threads     = $useThr
        flashAttn   = $useFa
        kvCacheType = $useKv
        port        = $usePort
        extraArgs   = $effExtra
        warnings    = [string[]]@($warnings.ToArray())
        tokens      = $argsArr
        argsString  = $argsStr
        fullCommand = $fullCmd
    }
}

function global:Get-LlamaServerProps {
    param([string]$HostName = "127.0.0.1", [int]$Port = 8085, [string]$ApiKey = "")
    if ($Port -le 0) { return @{ ok = $false; nCtx = 0; modelAlias = ""; hasVision = $false; supportsTools = $false } }
    try {
        $hdrs = @{}
        if ($ApiKey) { $hdrs["Authorization"] = "Bearer $ApiKey" }
        $pr = Invoke-RestMethod -Uri "http://${HostName}:${Port}/props" -Headers $hdrs -TimeoutSec 2 -ErrorAction Stop
        $nCtx = 0
        if ($pr -and $pr.default_generation_settings -and $pr.default_generation_settings.n_ctx) {
            $nCtx = [int]$pr.default_generation_settings.n_ctx
        }
        $mAlias = if ($pr -and $pr.model_alias) { [string]$pr.model_alias } elseif ($pr -and $pr.model_path) { [System.IO.Path]::GetFileNameWithoutExtension([string]$pr.model_path) } else { "" }
        $hasVis = $false
        if ($pr -and $pr.modalities -and $null -ne $pr.modalities.vision) { $hasVis = [bool]$pr.modalities.vision }
        $supTools = $true
        if ($pr -and $pr.chat_template_caps -and $null -ne $pr.chat_template_caps.supports_tool_calls) { $supTools = [bool]$pr.chat_template_caps.supports_tool_calls }
        return @{ ok = $true; nCtx = $nCtx; modelAlias = $mAlias; hasVision = $hasVis; supportsTools = $supTools }
    } catch {
        return @{ ok = $false; nCtx = 0; modelAlias = ""; hasVision = $false; supportsTools = $false }
    }
}

function global:Add-LlamaServerLogLine {
    param($State, [string]$Line)
    if (-not $State -or [string]::IsNullOrWhiteSpace($Line)) { return }
    $lk = if ($State.LlamaLock) { $State.LlamaLock } else { $State.SettingsLock }
    $acq = $false
    try {
        if ($lk) { [System.Threading.Monitor]::Enter($lk); $acq = $true }
        if (-not $State.LlamaRecentLogs) { $State.LlamaRecentLogs = New-Object 'System.Collections.Generic.List[string]' }
        $ts = [DateTime]::Now.ToString("HH:mm:ss")
        $clean = ($Line -replace '[\r\n\0]', ' ').Trim()
        if ($clean.Length -gt 600) { $clean = $clean.Substring(0, 600) + "..." }
        [void]$State.LlamaRecentLogs.Add("[$ts] $clean")
        while ($State.LlamaRecentLogs.Count -gt 120) {
            $State.LlamaRecentLogs.RemoveAt(0)
        }
    } catch {} finally {
        if ($acq -and $lk) { [System.Threading.Monitor]::Exit($lk) }
    }
}

function global:Get-LlamaServerRecentLogs {
    param($State, [int]$Tail = 80)
    if (-not $State) { return [string[]]@() }
    if ($State.LlamaLogCapture) {
        try { return [string[]]@($State.LlamaLogCapture.GetTail($Tail)) } catch {}
    }
    $lk = if ($State.LlamaLock) { $State.LlamaLock } else { $State.SettingsLock }
    $acq = $false
    try {
        if ($lk) { [System.Threading.Monitor]::Enter($lk); $acq = $true }
        if (-not $State.LlamaRecentLogs -or $State.LlamaRecentLogs.Count -eq 0) { return [string[]]@() }
        $arr = $State.LlamaRecentLogs.ToArray()
        if ($Tail -gt 0 -and $arr.Length -gt $Tail) {
            return [string[]]@($arr[($arr.Length - $Tail)..($arr.Length - 1)])
        }
        return [string[]]@($arr)
    } catch { return [string[]]@() } finally {
        if ($acq -and $lk) { [System.Threading.Monitor]::Exit($lk) }
    }
}

function global:Invoke-LlamaServerTokenize {
    param([string]$BaseRootUrl, [string]$ApiKey = "", [string]$Text = "")
    if (-not $BaseRootUrl -or [string]::IsNullOrEmpty($Text)) { return 0 }
    try {
        $root = $BaseRootUrl.TrimEnd('/') -replace '/v1$', ''
        $req = [System.Net.HttpWebRequest]::Create("$root/tokenize")
        $req.Method = "POST"; $req.ContentType = "application/json; charset=utf-8"
        $req.Timeout = 1500; $req.ReadWriteTimeout = 1500
        if ($ApiKey) { $req.Headers.Add("Authorization", "Bearer $ApiKey") }
        $body = ConvertTo-JsonLarge -InputObject @{ content = $Text }
        $bb = [System.Text.Encoding]::UTF8.GetBytes($body)
        $req.ContentLength = $bb.Length
        $rs = $req.GetRequestStream(); $rs.Write($bb, 0, $bb.Length); $rs.Close()
        $resp = $req.GetResponse()
        $sr = New-Object System.IO.StreamReader($resp.GetResponseStream(), [System.Text.Encoding]::UTF8)
        $raw = $sr.ReadToEnd(); $sr.Close(); $resp.Close()
        $parsed = ConvertFrom-JsonLarge -JsonText $raw
        if ($parsed -is [System.Collections.IDictionary] -and $parsed.ContainsKey("tokens")) {
            return @($parsed["tokens"]).Count
        }
        return -1
    } catch {
        return -1
    }
}

function global:Get-LlamaServerSlots {
    param([string]$BaseRootUrl, [string]$ApiKey = "")
    if (-not $BaseRootUrl) { return [object[]]@() }
    try {
        $root = $BaseRootUrl.TrimEnd('/') -replace '/v1$', ''
        $hdrs = @{}
        if ($ApiKey) { $hdrs["Authorization"] = "Bearer $ApiKey" }
        $slots = Invoke-RestMethod -Uri "$root/slots" -Headers $hdrs -TimeoutSec 1 -ErrorAction Stop
        $out = New-Object System.Collections.ArrayList
        foreach ($sl in @($slots)) {
            if (-not $sl) { continue }
            $cached = 0
            if ($null -ne $sl.cache_tokens) { $cached = [int]$sl.cache_tokens }
            elseif ($null -ne $sl.n_past) { $cached = [int]$sl.n_past }
            [void]$out.Add(@{
                id            = if ($null -ne $sl.id) { [int]$sl.id } else { 0 }
                nCtx          = if ($null -ne $sl.n_ctx) { [int]$sl.n_ctx } else { 0 }
                isProcessing  = [bool]$sl.is_processing
                cacheTokens   = $cached
                speculative   = [bool]$sl.speculative
            })
        }
        return [object[]]@($out.ToArray())
    } catch {
        return [object[]]@()
    }
}

function global:Get-LlamaServerRuntimeInfo {
    param($State)
    $running = $false
    $pidVal = 0
    $port = 0
    $modelAlias = ""
    $mmproj = ""
    $actualCtx = 0
    $hasVision = $false
    $cachedProps = $null
    if ($State) {
        if ($State.LlamaProc) {
            try {
                if (-not $State.LlamaProc.HasExited) {
                    $running = $true
                    $pidVal = [int]$State.LlamaProc.Id
                }
            } catch {}
        }
        $port = if ($running -and $State.LlamaActivePort -gt 0) { [int]$State.LlamaActivePort } else { 0 }
        $modelAlias = if ($running) { [string]$State.LlamaActiveModel } else { "" }
        $mmproj = if ($running) { [string]$State.LlamaActiveMmproj } else { "" }
        $actualCtx = if ($running -and $State.LlamaActiveCtx -ge 2048) { [int]$State.LlamaActiveCtx } else { 0 }
        $hasVision = ($running -and $mmproj.Length -gt 0)
        if ($running -and $port -gt 0) {
            $cacheAt = if ($State.LlamaPropsCacheAt) { [DateTime]$State.LlamaPropsCacheAt } else { [DateTime]::MinValue }
            $cachePort = if ($State.LlamaPropsCachePort) { [int]$State.LlamaPropsCachePort } else { 0 }
            if ($cachePort -eq $port -and ([DateTime]::UtcNow - $cacheAt).TotalSeconds -lt 10 -and $State.LlamaPropsCache) {
                $cachedProps = $State.LlamaPropsCache
            } else {
                $cachedProps = Get-LlamaServerProps -HostName "127.0.0.1" -Port $port
                try {
                    $State.LlamaPropsCache = $cachedProps
                    $State.LlamaPropsCachePort = $port
                    $State.LlamaPropsCacheAt = [DateTime]::UtcNow
                } catch {}
            }
            if ($cachedProps -and $cachedProps.ok) {
                if ($cachedProps.nCtx -ge 2048) { $actualCtx = [int]$cachedProps.nCtx }
                if ($cachedProps.hasVision) { $hasVision = $true }
            }
        }
    }
    return @{
        running       = $running
        pid           = $pidVal
        port          = $port
        activeModel   = $modelAlias
        mmprojPath    = $mmproj
        hasVision     = $hasVision
        actualCtxSize = $actualCtx
        baseUrl       = if ($port -gt 0) { "http://127.0.0.1:$port/v1" } else { "" }
    }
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
    $req.UserAgent = "Onyx-Local-AI-Studio/1.8.1"
    $resp = $null; $sr = $null
    try {
        $resp = $req.GetResponse()
        $sr = New-Object System.IO.StreamReader($resp.GetResponseStream(), [System.Text.Encoding]::UTF8)
        $releases = ConvertFrom-JsonLarge -JsonText ($sr.ReadToEnd())
        $arch = if ([Environment]::Is64BitOperatingSystem) { "x64" } else { "x64" }
        if ($env:PROCESSOR_ARCHITECTURE -eq "ARM64") { $arch = "arm64" }
        $variantsToTry = if ($Variant -in @("cuda", "cuda-12", "cuda-13", "vulkan", "cpu")) { @($Variant) } else { Get-LlamaRecommendedVariants }
        $options = New-Object System.Collections.ArrayList
        foreach ($v in $variantsToTry) {
            $isCuda = ($v -like "cuda*")
            $midPats = switch ($v) {
                "cuda-12" { @("cuda-12[.\d]*") }
                "cuda-13" { @("cuda-13[.\d]*") }
                "cuda"    { @("cuda-12[.\d]*", "cuda-13[.\d]*", "cuda-[.\d]+") }
                "vulkan"  { @("vulkan") }
                default   { @("") }
            }
            $pickedAssets = @()
            $pickedTag = ""
            $pickedCudaVer = ""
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
                    $matchKeys = @($aMap.Keys | Sort-Object | Where-Object { $_ -match $rx })
                    foreach ($matchKey in $matchKeys) {
                        $mainAsset = $aMap[$matchKey]
                        if ($isCuda) {
                            $cudaVer = ""
                            if ($matchKey -match '-(cuda-[\d.]+)-') { $cudaVer = $Matches[1] }
                            $rtAlt = $matchKey -replace '^llama-b\d+-', 'cudart-llama-'
                            $rtName = "cudart-$matchKey"
                            $rtAsset = if ($aMap.ContainsKey($rtAlt)) { $aMap[$rtAlt] } elseif ($aMap.ContainsKey($rtName)) { $aMap[$rtName] } else { $null }
                            if ($rtAsset -and $cudaVer -and ([string]$rtAsset["name"] -match ([regex]::Escape("-$cudaVer-")))) {
                                $pickedAssets = @($mainAsset, $rtAsset)
                                $pickedTag = [string]$rel["tag_name"]
                                $pickedCudaVer = $cudaVer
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
                    $optObj = @{
                        variant     = $v
                        tag         = $pickedTag
                        totalSizeMb = $totalMb
                        assets      = [object[]]@($cleanList.ToArray())
                    }
                    if ($pickedCudaVer) { $optObj.cudaVersion = $pickedCudaVer }
                    [void]$options.Add($optObj)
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
                    $req.UserAgent = "Onyx-Local-AI-Studio/1.8.1"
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
    $roots = New-Object System.Collections.ArrayList
    if ($cfg.modelsDir) {
        [void]$roots.Add(@{ dir = [string]$cfg.modelsDir; isExternal = $false })
    }
    foreach ($ed in @($cfg.extraModelDirs)) {
        $eds = ([string]$ed).Trim()
        if ($eds) { [void]$roots.Add(@{ dir = $eds; isExternal = $true }) }
    }

    $seenFiles = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
    $mmprojByDir = @{}
    $groups = @{}

    foreach ($rt in $roots) {
        $dirRaw = [string]$rt.dir
        $isExt = [bool]$rt.isExternal
        if (-not $dirRaw) { continue }
        $dir = ""
        try { $dir = [System.IO.Path]::GetFullPath($dirRaw.Trim()).TrimEnd('\') } catch { continue }
        if (-not $dir -or -not (Test-Path -LiteralPath $dir -PathType Container)) { continue }
        $allFiles = @(Get-ChildItem -LiteralPath $dir -Filter "*.gguf" -Recurse -File -ErrorAction SilentlyContinue)
        foreach ($f in $allFiles) {
            $fullNorm = Get-LlamaNormalizedModelKey -ModelPath $f.FullName
            if (-not $seenFiles.Add($fullNorm)) { continue }
            $fullItem = $f.FullName
            $rel = if ($fullItem.StartsWith($dir, [StringComparison]::OrdinalIgnoreCase)) {
                $fullItem.Substring($dir.Length).TrimStart('\', '/') -replace '\\', '/'
            } else {
                $f.Name
            }
            if ($rel -match '(?i)(?:^|[-_./\s])mmproj') {
                $dn = $f.DirectoryName.ToLowerInvariant()
                if (-not $mmprojByDir.ContainsKey($dn)) { $mmprojByDir[$dn] = New-Object System.Collections.ArrayList }
                [void]$mmprojByDir[$dn].Add($f.FullName)
                continue
            }
            if (Test-GgufHelperFile -RelPath $rel) { continue }
            $bk = ($f.FullName -replace '-\d{5}-of-\d{5}\.gguf$', '.gguf').ToLowerInvariant()
            if (-not $groups.ContainsKey($bk)) {
                $groups[$bk] = @{ parts = (New-Object System.Collections.ArrayList); sourceDir = $dir; isExternal = $isExt }
            }
            [void]$groups[$bk].parts.Add($f)
        }
    }

    $out = New-Object System.Collections.ArrayList
    foreach ($gk in ($groups.Keys | Sort-Object)) {
        $gEntry = $groups[$gk]
        $parts = @($gEntry.parts | Sort-Object -Property FullName)
        $first = $parts[0]
        $srcDir = [string]$gEntry.sourceDir
        $isExt = [bool]$gEntry.isExternal
        $totalBytes = [int64]0
        foreach ($pt in $parts) { $totalBytes += [int64]$pt.Length }
        $expectedParts = 1
        $incompleteShards = $false
        if ($first.Name -match '-(\d{5})-of-(\d{5})\.gguf$') {
            $expectedParts = [Math]::Max(1, [int]$Matches[2])
            if ($parts.Count -lt $expectedParts) { $incompleteShards = $true }
        }
        $relName = if ($first.FullName.StartsWith($srcDir, [StringComparison]::OrdinalIgnoreCase)) {
            $first.FullName.Substring($srcDir.Length).TrimStart('\', '/') -replace '\\', '/'
        } else {
            $first.Name
        }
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
        $extraArgs = Get-LlamaModelExtraArgs -Config $cfg -ModelPath $first.FullName
        [void]$out.Add(@{
            name             = [string]([System.IO.Path]::GetFileNameWithoutExtension(($first.Name -replace '-\d{5}-of-\d{5}\.gguf$', '.gguf')))
            relPath          = [string]$relName
            path             = [string]$first.FullName
            sourceDir        = $srcDir
            isExternal       = $isExt
            extraArgs        = $extraArgs
            parts            = [int]$parts.Count
            expectedParts    = [int]$expectedParts
            incompleteShards = [bool]$incompleteShards
            quant            = [string]$quant
            sizeBytes        = [int64]$totalBytes
            sizeGb           = [Math]::Round($totalBytes / 1GB, 2)
            mmprojPath       = [string]$mmPath
            hasVision        = [bool]($mmPath.Length -gt 0)
            layout           = $layout
            kvKbPerTokQ8     = $kvPerTokQ8
            kvKbPerTokF16    = $kvPerTokF16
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
            $req.UserAgent = "Onyx-Local-AI-Studio/1.8.1"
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
                $dReq.UserAgent = "Onyx-Local-AI-Studio/1.8.1"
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
        [void](Save-ProvidersConfig -State $State -Providers ([object[]]@($out.ToArray())))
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
        $State.LlamaActiveMmproj = ""
        $State.LlamaActiveCtx = 0
        $State.LlamaActivePort = 0
        $State.LlamaActiveCommand = ""
        $State.LlamaActiveExtraArgs = ""
        $State.LlamaActiveExe = ""
        $State.LlamaPropsCache = $null
        $State.LlamaPropsCachePort = 0
        $State.LlamaPropsCacheAt = [DateTime]::MinValue
        $State.LlamaJobAttached = $false
        $State.LlamaJobError = ""
        $pidFile = Get-LlamaServerPidFilePath -State $State
        if ($pidFile -and (Test-Path -LiteralPath $pidFile -PathType Leaf)) {
            try { Remove-Item -LiteralPath $pidFile -Force -ErrorAction SilentlyContinue } catch {}
        }
    } finally {
        [System.Threading.Monitor]::Exit($lk)
    }
    try {
        $cfgStop = Get-LlamaServerConfig -State $State
        if ($cfgStop.autoRegister) {
            Sync-LlamaServerProvider -State $State -Port ([int]$cfgStop.port) -Enable $false
        }
    } catch {}
    if ($State.GpuLock) {
        try {
            [System.Threading.Monitor]::Enter($State.GpuLock)
            $State.GpuCache = $null
            $State.LastGpuCheck = [DateTime]::MinValue
        } finally {
            [System.Threading.Monitor]::Exit($State.GpuLock)
        }
    }
    return @{ ok = $true; stopped = $stopped }
}

function global:Start-LlamaServerProcess {
    param(
        $State,
        [string]$ModelPath,
        [string]$MmprojPath = "",
        [int]$CtxSize = 0,
        [int]$GpuLayers = -99,
        [int]$Threads = -1,
        [string]$KvCacheType = "",
        [int]$FlashAttn = -1,
        [int]$Port = 0,
        [string]$ExtraArgs = $null,
        [string]$CustomExePath = ""
    )
    $exeInfo = Get-LlamaServerExeInfo -State $State -CustomExeOverride $CustomExePath
    $exe = [string]$exeInfo.path
    if (-not $exe) { return @{ ok = $false; error = "llama-server.exe not found. Install the prebuilt binary or set a custom executable path." } }
    if (-not $ModelPath -or -not (Test-Path -LiteralPath $ModelPath -PathType Leaf)) { return @{ ok = $false; error = "GGUF model file not found." } }
    if (-not ($ModelPath -match '(?i)\.gguf$')) { return @{ ok = $false; error = "Selected file is not a .gguf model." } }

    $cfg = Get-LlamaServerConfig -State $State
    $useCtx = if ($CtxSize -ge 2048) { [Math]::Min(131072, $CtxSize) } else { [int]$cfg.ctxSize }
    $useNgl = if ($GpuLayers -ge -1) { [Math]::Min(999, $GpuLayers) } else { [int]$cfg.gpuLayers }
    $useThr = if ($Threads -ge 0) { [Math]::Min(256, $Threads) } else { [int]$cfg.threads }
    $useKv = if ($KvCacheType -in @("f16", "q8_0", "q4_0")) { $KvCacheType } else { [string]$cfg.kvCacheType }
    $useFa = if ($FlashAttn -eq 0) { $false } elseif ($FlashAttn -eq 1) { $true } else { [bool]$cfg.flashAttn }
    $usePort = if ($Port -ge 1024 -and $Port -le 65530) { $Port } else { [int]$cfg.port }
    $hasExtraParam = $PSBoundParameters.ContainsKey("ExtraArgs")
    $useExtra = if ($hasExtraParam) { ([string]$ExtraArgs -replace '[\r\n\0]', ' ').Trim() } else { Get-LlamaModelExtraArgs -Config $cfg -ModelPath $ModelPath }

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

    # Guard against port collisions so /health never falsely matches another server
    $portBusy = $false
    $tcpChk = $null
    try {
        $tcpChk = New-Object System.Net.Sockets.TcpClient
        $ar = $tcpChk.BeginConnect("127.0.0.1", $usePort, $null, $null)
        if ($ar.AsyncWaitHandle.WaitOne(250, $false) -and $tcpChk.Connected) {
            $portBusy = $true
        }
    } catch {} finally {
        if ($tcpChk) { try { $tcpChk.Close() } catch {} }
    }
    if ($portBusy) {
        return @{ ok = $false; error = "Port $usePort is already in use by another process. Choose another port in Settings -> System -> Native llama-server." }
    }

    $cmd = Build-LlamaServerCommandArgs -State $State -Config $cfg -ModelPath $ModelPath -MmprojPath $useMm -Port $usePort -CtxSize $useCtx -GpuLayers $useNgl -Threads $useThr -FlashAttn $(if ($useFa) { 1 } else { 0 }) -KvCacheType $useKv -ExtraArgs $useExtra -ExePathOverride $exe
    $alias = [string]$cmd.alias

    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $exe
    $psi.Arguments = [string]$cmd.argsString
    $psi.WorkingDirectory = Split-Path -Parent $exe
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true

    $jobAttached = $false
    $jobError = ""
    $mySeq = 0
    $proc = $null
    $lk = if ($State.LlamaLock) { $State.LlamaLock } else { $State.SettingsLock }
    [System.Threading.Monitor]::Enter($lk)
    try {
        if (-not $State.LlamaStartSeq) { $State.LlamaStartSeq = 0 }
        $State.LlamaStartSeq = [int]$State.LlamaStartSeq + 1
        $mySeq = [int]$State.LlamaStartSeq
        $State.LlamaRecentLogs = New-Object 'System.Collections.Generic.List[string]'
        $proc = New-Object System.Diagnostics.Process
        $proc.StartInfo = $psi
        $logCap = $null
        if ([System.Management.Automation.PSTypeName]'OnyxProcessLogCapture' -and ('OnyxProcessLogCapture' -as [type])) {
            $logCap = New-Object OnyxProcessLogCapture (120)
            $logCap.Attach($proc)
        }
        $State.LlamaLogCapture = $logCap
        [void]$proc.Start()
        try { $proc.BeginOutputReadLine(); $proc.BeginErrorReadLine() } catch {}
        if ([System.Management.Automation.PSTypeName]'OnyxWinJobObject' -and ('OnyxWinJobObject' -as [type])) {
            $job = New-Object OnyxWinJobObject ([uint64]0)
            if ($job.IsValid -and $job.KillOnCloseConfigured) {
                $assigned = $job.AssignProcess($proc)
                if ($assigned) {
                    $State.LlamaJob = $job
                    $jobAttached = $true
                } else {
                    $jobError = "AssignProcessToJobObject failed (Win32 error $($job.LastWin32Error))"
                    try { $job.Dispose() } catch {}
                }
            } else {
                $jobError = "Job Object setup failed (Win32 error $($job.LastWin32Error))"
                try { $job.Dispose() } catch {}
            }
        } else {
            $jobError = "OnyxWinJobObject type unavailable"
        }
        $State.LlamaProc = $proc
        $State.LlamaJobAttached = $jobAttached
        $State.LlamaJobError = $jobError
        $State.LlamaActiveModel = $alias
        $State.LlamaActiveModelPath = $ModelPath
        $State.LlamaActiveMmproj = $useMm
        $State.LlamaActiveCtx = $useCtx
        $State.LlamaActivePort = $usePort
        $State.LlamaActiveCommand = [string]$cmd.fullCommand
        $State.LlamaActiveExtraArgs = $useExtra
        $State.LlamaActiveExe = $exe
        $State.LlamaPropsCache = $null
        $State.LlamaPropsCachePort = 0
        $State.LlamaPropsCacheAt = [DateTime]::MinValue
        $pidFile = Get-LlamaServerPidFilePath -State $State
        if ($pidFile) {
            try {
                $pObj = @{ pid = [int]$proc.Id; exe = $exe; model = $alias; startedUtc = [DateTime]::UtcNow.ToString("o") }
                [System.IO.File]::WriteAllText($pidFile, (ConvertTo-JsonLarge -InputObject $pObj), (New-Object System.Text.UTF8Encoding($false)))
            } catch {}
        }
    } finally {
        [System.Threading.Monitor]::Exit($lk)
    }

    # Wait briefly for /health (or early crash / superseded start)
    $healthy = $false
    for ($i = 0; $i -lt 30; $i++) {
        Start-Sleep -Milliseconds 300
        if ([int]$State.LlamaStartSeq -ne $mySeq -or $State.LlamaProc -ne $proc) {
            return @{ ok = $false; superseded = $true; error = "Superseded by a newer model start request." }
        }
        $exitedNow = $false
        $exitCode = -1
        try {
            if ($proc.HasExited) { $exitedNow = $true; $exitCode = [int]$proc.ExitCode }
        } catch { $exitedNow = $true }
        if ($exitedNow) {
            Start-Sleep -Milliseconds 120
            $tailErr = @(Get-LlamaServerRecentLogs -State $State -Tail 6)
            $errHint = if ($tailErr.Count -gt 0) { " | " + ($tailErr -join " ; ") } else { "" }
            Stop-LlamaServerProcess -State $State | Out-Null
            return @{ ok = $false; error = "llama-server exited early (code $exitCode). Check GPU driver, extra CLI args, or VRAM fit.$errHint"; command = [string]$cmd.fullCommand }
        }
        try {
            $hr = Invoke-RestMethod -Uri "http://127.0.0.1:$usePort/health" -TimeoutSec 1 -ErrorAction Stop
            if ($hr -and $hr.status -eq "ok") { $healthy = $true; break }
        } catch [System.Net.WebException] {
            if ($_.Exception.Response) {
                try {
                    if ([int]$_.Exception.Response.StatusCode -eq 503) { continue }
                } catch {}
            }
        } catch {}
    }
    if ([int]$State.LlamaStartSeq -ne $mySeq -or $State.LlamaProc -ne $proc) {
        return @{ ok = $false; superseded = $true; error = "Superseded by a newer model start request." }
    }

    $cfgUpdates = @{
        port = $usePort; ctxSize = $useCtx; gpuLayers = $useNgl; threads = $useThr; kvCacheType = $useKv; flashAttn = $useFa; lastModelPath = $ModelPath
    }
    if ($hasExtraParam) {
        $cfgUpdates.modelPath = $ModelPath
        $cfgUpdates.extraArgs = $useExtra
    }
    [void](Save-LlamaServerConfig -State $State -Updates $cfgUpdates)
    if ($cfg.autoRegister) {
        Sync-LlamaServerProvider -State $State -Port $usePort -ModelAlias $alias -Enable $true
    }
    if ($State.GpuLock) {
        [System.Threading.Monitor]::Enter($State.GpuLock)
        try { $State.GpuCache = $null; $State.LastGpuCheck = [DateTime]::MinValue } finally { [System.Threading.Monitor]::Exit($State.GpuLock) }
    }
    return @{
        ok                = $true
        running           = $true
        healthy           = $healthy
        port              = $usePort
        model             = $alias
        mmproj            = $useMm
        baseUrl           = "http://127.0.0.1:$usePort/v1"
        command           = [string]$cmd.fullCommand
        jobObjectAttached = $jobAttached
        jobObjectError    = $jobError
    }
}

function global:Get-LlamaServerStatus {
    param($State)
    $cfg = Get-LlamaServerConfig -State $State
    $exeInfo = Get-LlamaServerExeInfo -State $State
    $exe = [string]$exeInfo.path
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
    $actualCtx = [int]$cfg.ctxSize
    if ($running) {
        try {
            $hr = Invoke-RestMethod -Uri "http://127.0.0.1:$activePort/health" -TimeoutSec 1 -ErrorAction Stop
            $healthy = ($hr -and $hr.status -eq "ok")
        } catch {}
        if ($healthy) {
            $pr = Get-LlamaServerProps -HostName "127.0.0.1" -Port $activePort
            if ($pr.ok -and $pr.nCtx -gt 0) { $actualCtx = [int]$pr.nCtx }
        }
    }
    $models = @(Get-LocalGgufModels -State $State)
    $extraDirsInfo = New-Object System.Collections.ArrayList
    foreach ($ed in @($cfg.extraModelDirs)) {
        $eds = ([string]$ed).Trim()
        if (-not $eds) { continue }
        $exists = (Test-Path -LiteralPath $eds -PathType Container)
        $cnt = 0
        if ($exists) {
            $edNorm = (Get-LlamaNormalizedModelKey -ModelPath $eds).TrimEnd('\') + '\'
            foreach ($m in $models) {
                $mNorm = Get-LlamaNormalizedModelKey -ModelPath ([string]$m.sourceDir)
                if ($mNorm.TrimEnd('\') + '\' -eq $edNorm) { $cnt++ }
            }
        }
        [void]$extraDirsInfo.Add(@{ path = $eds; exists = $exists; ggufCount = $cnt })
    }

    $previewModel = if ($cfg.lastModelPath -and (Test-Path -LiteralPath $cfg.lastModelPath -PathType Leaf)) {
        [string]$cfg.lastModelPath
    } elseif ($models.Count -gt 0) {
        [string]$models[0].path
    } else { "" }
    $previewCmd = (Build-LlamaServerCommandArgs -State $State -Config $cfg -ModelPath $previewModel -UseSavedExtraArgs).fullCommand

    return @{
        ok                = $true
        installed         = ($exe.Length -gt 0)
        exePath           = $exe
        exeSource         = [string]$exeInfo.source
        customExePath     = [string]$cfg.customExePath
        recommended       = [string](Get-LlamaRecommendedVariants | Select-Object -First 1)
        variants          = [object[]]@(Get-LlamaRecommendedVariants)
        running           = $running
        healthy           = $healthy
        pid               = $pidVal
        port              = $activePort
        activeModel       = [string]$State.LlamaActiveModel
        activeModelPath   = [string]$State.LlamaActiveModelPath
        activeCommand     = if ($running -and $State.LlamaActiveCommand) { [string]$State.LlamaActiveCommand } else { "" }
        previewCommand    = [string]$previewCmd
        actualCtxSize     = $actualCtx
        jobObjectAttached = if ($running) { [bool]$State.LlamaJobAttached } else { $false }
        jobObjectError    = if ($running) { [string]$State.LlamaJobError } else { "" }
        autoStart         = [bool]$cfg.autoStart
        extraModelDirs    = [object[]]@($extraDirsInfo.ToArray())
        modelExtraArgs    = $cfg.modelExtraArgs
        config            = $cfg
        installState      = if ($State.LlamaInstallState) { $State.LlamaInstallState } else { @{ active = $false } }
        downloadState     = if ($State.LlamaDownloadState) { $State.LlamaDownloadState } else { @{ active = $false } }
        models            = $models
    }
}
