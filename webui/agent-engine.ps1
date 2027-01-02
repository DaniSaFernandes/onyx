# Onyx Agent Engine v2 — Hardened Native Multi-Step Agent Harness (PowerShell 5.1 + Ollama)
# Implements P0+P1+P2 upgrades inspired by 20 leading open-source agent repos (zero extra dependencies).

# Native .NET helpers: bounded reader, live tail reader, and Win32 Job Object process supervision
if (-not ('OnyxBoundedStreamReader' -as [type])) {
    Add-Type -TypeDefinition @"
using System;
using System.IO;
using System.Text;
using System.Threading.Tasks;
public static class OnyxBoundedStreamReader {
    public static Task<string> ReadAsync(StreamReader reader, int maxChars) {
        return Task.Run(() => {
            var sb = new StringBuilder();
            var buf = new char[8192];
            bool truncated = false;
            try {
                while (true) {
                    int n = reader.Read(buf, 0, buf.Length);
                    if (n <= 0) break;
                    if (sb.Length < maxChars) {
                        int take = Math.Min(n, maxChars - sb.Length);
                        sb.Append(buf, 0, take);
                        if (take < n) truncated = true;
                    } else {
                        truncated = true;
                    }
                }
            } catch {}
            if (truncated) sb.Append("\n...[Output capped at " + maxChars + " chars to protect memory]...");
            return sb.ToString();
        });
    }
}
"@ -ErrorAction SilentlyContinue
}

if (-not ('OnyxLiveStreamReader' -as [type])) {
    Add-Type -TypeDefinition @"
using System;
using System.IO;
using System.Text;
using System.Threading.Tasks;
public sealed class OnyxLiveStreamReader {
    private readonly object _lock = new object();
    private readonly StringBuilder _sb = new StringBuilder();
    private readonly int _maxChars;
    private bool _truncated = false;
    public Task<string> Task { get; private set; }
    public int Length { get { lock (_lock) { return _sb.Length; } } }
    public OnyxLiveStreamReader(StreamReader reader, int maxChars) {
        _maxChars = maxChars;
        Task = System.Threading.Tasks.Task.Run(() => {
            var buf = new char[4096];
            try {
                while (true) {
                    int n = reader.Read(buf, 0, buf.Length);
                    if (n <= 0) break;
                    lock (_lock) {
                        if (_sb.Length < _maxChars) {
                            int take = Math.Min(n, _maxChars - _sb.Length);
                            _sb.Append(buf, 0, take);
                            if (take < n) _truncated = true;
                        } else {
                            _truncated = true;
                        }
                    }
                }
            } catch {}
            lock (_lock) {
                if (_truncated) _sb.Append("\n...[Output capped at " + _maxChars + " chars to protect memory]...");
                return _sb.ToString();
            }
        });
    }
    public string SnapshotTail(int maxTailChars) {
        lock (_lock) {
            if (_sb.Length == 0) return "";
            if (_sb.Length <= maxTailChars) return _sb.ToString();
            return "...\n" + _sb.ToString(_sb.Length - maxTailChars, maxTailChars);
        }
    }
}
"@ -ErrorAction SilentlyContinue
}

if (-not ('OnyxWinJobObject' -as [type])) {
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

$global:ReadOnlyAgentTools = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
foreach ($rt in @("list_dir", "read_file", "grep_search", "glob_files", "web_search", "fetch_webpage", "load_skill", "update_plan", "update_notes", "list_jobs", "read_job_log", "git_status", "git_diff", "index_docs", "search_docs", "screenshot")) {
    [void]$global:ReadOnlyAgentTools.Add($rt)
}

$global:ParallelSafeReadTools = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
foreach ($pt in @("list_dir", "read_file", "grep_search", "glob_files", "web_search", "fetch_webpage", "load_skill", "list_jobs", "read_job_log", "git_status", "git_diff", "search_docs")) {
    [void]$global:ParallelSafeReadTools.Add($pt)
}

$global:AgentToolGroups = [ordered]@{
    files      = @("list_dir", "glob_files", "grep_search", "read_file", "write_file", "patch_file", "multi_edit", "append_to_file", "move_file", "delete_file", "undo_last_edit")
    shell      = @("run_powershell")
    planning   = @("update_plan", "update_notes")
    memory     = @("save_memory", "delete_memory")
    web        = @("web_search", "fetch_webpage")
    desktop    = @("export_pdf", "open_path", "screenshot", "load_skill")
    background = @("start_background", "list_jobs", "read_job_log", "stop_job")
    git        = @("git_status", "git_diff", "git_checkpoint")
    rag        = @("index_docs", "search_docs")
}

function global:ConvertTo-CompactToolSchemaForSmallModel {
    param($SchemaObj)
    $fnName = [string]$SchemaObj.function.name
    $compactDescs = @{
        list_dir       = "List files/dirs inside path (or working folder)."
        glob_files     = "Find files matching glob pattern (e.g. **/*.ps1)."
        grep_search    = "Search text/regex in files."
        read_file      = "Read file lines (1-indexed start_line/end_line)."
        write_file     = "Create/overwrite file. Required: path, content."
        patch_file     = "Exact find/replace in file. Required: path, old_string, new_string."
        multi_edit     = "Batch exact edits in one file. Required: path, edits [{target,replacement}]."
        append_to_file = "Append text to file. Required: path, content."
        move_file      = "Move or rename file. Required: source, destination."
        delete_file    = "Delete a file. Required: path."
        undo_last_edit = "Restore previous snapshot of a file."
        run_powershell = "Run PowerShell 5.1 command. Required: command."
        update_plan    = "Set/update checklist steps."
        update_notes   = "Save short scratchpad notes for this task."
        save_memory    = "Save a durable user fact/preference for future chats. Required: text."
        delete_memory  = "Delete a saved user memory matching text or id."
        web_search     = "Search the web for current info. Required: query."
        fetch_webpage  = "Read readable text from a public http/https URL. Required: url."
        load_skill     = "Load a workflow guide by name."
        export_pdf     = "Convert HTML file to PDF. Required: html_path, pdf_path."
        open_path      = "Open file/folder/URL on Windows."
        screenshot     = "Capture desktop screen image."
    }
    $origP = $SchemaObj.function.parameters
    $newProps = @{}
    if ($origP -and $origP.properties) {
        foreach ($pk in $origP.properties.Keys) {
            $pv = $origP.properties[$pk]
            $np = @{ type = [string]$pv.type }
            if ($pv.description -and ([string]$pv.description).Length -le 64) {
                $np.description = [string]$pv.description
            } elseif ($pv.description) {
                $firstSent = (([string]$pv.description) -split '\.\s+')[0].Trim()
                if ($firstSent.Length -gt 64) { $firstSent = $firstSent.Substring(0, 61) + "..." }
                $np.description = $firstSent
            }
            if ($pv.items) { $np.items = $pv.items }
            if ($pv.enum) { $np.enum = $pv.enum }
            $newProps[[string]$pk] = $np
        }
    }
    $newParams = @{ type = "object"; properties = $newProps }
    if ($origP -and $origP.required) { $newParams.required = @($origP.required) }
    $desc = if ($compactDescs.ContainsKey($fnName)) { $compactDescs[$fnName] } else { (([string]$SchemaObj.function.description) -split '\.\s+')[0].Trim() }
    return @{ type = "function"; function = @{ name = $fnName; description = $desc; parameters = $newParams } }
}

function global:Test-IsCompactModelTarget {
    param([string]$ModelName = "", [int]$CtxLimit = 0)
    if ($ModelName -match '^provider:' -and $ModelName -notmatch '^provider:(?:local|external)-llama-server:') { return $false }
    if ($CtxLimit -gt 0 -and $CtxLimit -le 12288) { return $true }
    if ($ModelName -match '(?i)(?:^|[:\-_/])(\d+(?:\.\d+)?)b(?:\b|[:\-_/])') {
        $bSz = 0.0
        if ([double]::TryParse($Matches[1], [System.Globalization.NumberStyles]::Any, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$bSz)) {
            if ($bSz -gt 0 -and $bSz -le 14.5) { return $true }
        }
    }
    return $false
}

function global:Get-ScopedAgentToolsBundle {
    param($State, [string]$WorkDir = "", [array]$Messages = @(), [array]$McpSchemas = @(), [string]$ModelName = "", [int]$CtxLimit = 0)
    $sc = if (Get-Command Get-ServerSettings -ErrorAction SilentlyContinue) { Get-ServerSettings -State $State } else { @{ toolProfile = "auto"; enabledToolGroups = @{} } }
    $profile = if ($sc.toolProfile -in @("auto", "all", "custom")) { [string]$sc.toolProfile } else { "auto" }
    $activeGroups = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)

    if ($profile -eq "all") {
        foreach ($gk in $global:AgentToolGroups.Keys) { [void]$activeGroups.Add($gk) }
    } elseif ($profile -eq "custom") {
        foreach ($gk in $global:AgentToolGroups.Keys) {
            if ($sc.enabledToolGroups -and $sc.enabledToolGroups.ContainsKey($gk) -and [bool]$sc.enabledToolGroups[$gk]) {
                [void]$activeGroups.Add($gk)
            }
        }
    } else {
        # Turn-contract Smart Auto: lean 14-tool core (files+shell+planning), enabling web/memory/desktop/background/git/rag only when relevant!
        foreach ($baseG in @("files", "shell", "planning")) { [void]$activeGroups.Add($baseG) }
        $ctxTextSb = New-Object System.Text.StringBuilder
        $tailStart = [Math]::Max(0, @($Messages).Count - 8)
        $usedWebRecently = $false
        $usedMemRecently = $false
        for ($mi = $tailStart; $mi -lt @($Messages).Count; $mi++) {
            $mm = $Messages[$mi]
            if ($mm -and $mm.content) { [void]$ctxTextSb.AppendLine(([string]$mm.content)) }
            if ($mm -and $mm.tool_calls) {
                foreach ($tc in @($mm.tool_calls)) {
                    $tfn = if ($tc.function -and $tc.function.name) { [string]$tc.function.name } else { "" }
                    if ($tfn -in @("web_search", "fetch_webpage")) { $usedWebRecently = $true }
                    if ($tfn -in @("save_memory", "delete_memory")) { $usedMemRecently = $true }
                }
            }
        }
        $ctxText = $ctxTextSb.ToString().ToLowerInvariant()
        if ($usedWebRecently -or $ctxText -match 'https?://|\b(web|search|pesquis|procur|google|online|internet|latest|recent|news|docs|documentation|cve|pricing|weather|release|github\.com|url|website|webpage|fetch|api\s+reference|research)\b') {
            [void]$activeGroups.Add("web")
        }
        if ($usedMemRecently -or $ctxText -match '\b(remember|forget|memoriz|lembra|esquece|guarda|prefer|always\s+reply|never\s+use|my\s+name\s+is|i\s+live\s+in|moro\s+em|prefiro)\b') {
            [void]$activeGroups.Add("memory")
        }
        if ($ctxText -match '\b(pdf|html|report|relat[oó]rio|screenshot|screen|capture|captura|print|open|abrir|launch|skill|browser|edge)\b') {
            [void]$activeGroups.Add("desktop")
        }
        $hasBgJob = $false
        if ($State -and $State.BgJobs -and $State.BgJobs.Count -gt 0) {
            foreach ($jv in $State.BgJobs.Values) { if ($jv -and (-not $jv.Stopped)) { $hasBgJob = $true; break } }
        }
        if ($hasBgJob -or $ctxText -match '\b(server|servidor|background|daemon|dev server|http\.server|watch|job|porta|port\s+\d+|localhost:\d+)\b') {
            [void]$activeGroups.Add("background")
        }
        $hasGit = ($WorkDir -and (Test-Path -LiteralPath (Join-Path $WorkDir ".git")))
        if ($hasGit -or $ctxText -match '\b(git|commit|diff|branch|checkpoint|stash|rollback|reverter|repo|reposit[oó]rio)\b') {
            [void]$activeGroups.Add("git")
        }
        $hasRagIdx = $false
        if ($WorkDir -and (Get-Command Get-RagIndexFilePath -ErrorAction SilentlyContinue)) {
            $rp = Get-RagIndexFilePath -State $State -FolderPath $WorkDir
            if ($rp -and (Test-Path -LiteralPath $rp -PathType Leaf)) { $hasRagIdx = $true }
        }
        if ($hasRagIdx -or $ctxText -match '\b(rag|index|índice|indice|embed|embedding|semantic|sem[aâ]ntic|search_docs|index_docs|search docs|knowledge base|pesquisar docs)\b') {
            [void]$activeGroups.Add("rag")
        }
    }

    $compactApplied = ($profile -eq "auto") -and (Test-IsCompactModelTarget -ModelName $ModelName -CtxLimit $CtxLimit)
    $allowedNames = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
    foreach ($gk in $activeGroups) {
        if ($global:AgentToolGroups.Contains($gk)) {
            foreach ($tn in $global:AgentToolGroups[$gk]) { [void]$allowedNames.Add($tn) }
        }
    }
    $schemas = New-Object System.Collections.ArrayList
    foreach ($ts in $global:AgentToolsSchemaV2) {
        $fn = [string]$ts.function.name
        if ($allowedNames.Contains($fn)) {
            if ($compactApplied) { [void]$schemas.Add((ConvertTo-CompactToolSchemaForSmallModel -SchemaObj $ts)) }
            else { [void]$schemas.Add($ts) }
        }
    }
    foreach ($ms in @($McpSchemas)) {
        if ($ms -and $ms.function -and $ms.function.name) {
            [void]$allowedNames.Add([string]$ms.function.name)
            [void]$schemas.Add($ms)
        }
    }
    $namesArr = @($allowedNames | Sort-Object)
    $perToolTok = if ($compactApplied) { 42 } else { 68 }
    $estTokens = [int]($schemas.Count * $perToolTok)
    return @{ Profile = $profile; ActiveGroups = @($activeGroups); AllowedNames = $allowedNames; Names = $namesArr; Schemas = @($schemas.ToArray()); EstTokens = $estTokens; CompactApplied = $compactApplied }
}

$global:MutatingAgentTools = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
foreach ($mt in @("write_file", "patch_file", "multi_edit", "append_to_file", "move_file", "delete_file", "undo_last_edit", "start_background", "stop_job", "git_checkpoint")) {
    [void]$global:MutatingAgentTools.Add($mt)
}

$global:AgentRetryDirectives = @{
    ValidationLoop = "RETRY LOOP DETECTED: This tool call failed validation repeatedly with the same error. STOP retrying identical arguments. Re-read the tool schema and required fields, then try a different approach or explain the blocker to the user."
    TruncationLoop = "RETRY LOOP DETECTED: Output hit the token length limit and cut off a tool call. STOP sending giant payloads in one call. Write a small skeleton with write_file and expand it in chunks using patch_file or multi_edit."
    IncompleteArgs = "RETRY LOOP DETECTED: Tool arguments were incomplete or invalid JSON. Emit smaller, valid JSON with properly escaped quotes/newlines, or split the edit into smaller calls."
    RepeatWarning  = "REPEATED ACTION DETECTED: You repeated the same tool call with the same outcome. Do NOT send the same call again. Either move to the next unfinished step, read/verify a different angle, or finish and report clearly."
    TextNudge      = "Your previous reply wrote a tool call as plain text, so nothing executed. Call the tool directly now, then continue the task."
}

$global:StrictAgentPromptV2 = @"
ROLE: Autonomous Windows PC & Engineering Execution Agent.

CORE EXECUTION RULES:
1. ACT, DON'T NARRATE:
   - Call tools directly instead of announcing what you plan to do.
   - If the user says "continue", "proceed", "go ahead", or "do it", immediately execute the next unfinished tool call.
2. INSPECT ONCE, EDIT CLEANLY, TRUST DIFFS:
   - Use glob_files / grep_search / read_file (with start_line/end_line) to inspect existing files before editing.
   - Prefer patch_file or multi_edit for targeted changes; include 2-3 unique surrounding lines in target when a line might repeat.
   - After write_file, patch_file, or multi_edit succeeds, trust the returned diff snippet — do NOT call read_file on that file again unless the diff was truncated or you need a different line range.
   - If a patch returns a duplication or syntax warning, fix it immediately (or call undo_last_edit).
   - Never repeat the same exact tool call after it succeeds or returns the same error.
3. WINDOWS POWERSHELL 5.1 RULES:
   - PowerShell 5.1 has NO && or || chaining. Use ';' and check `$LASTEXITCODE.
   - Do NOT assume POSIX commands (head, tail, grep, rm -rf). Use Select-Object, Select-String, Remove-Item -Recurse -Force.
   - PS 5.1 alias traps: use where.exe (NOT where), curl.exe (NOT curl), and Invoke-WebRequest -UseBasicParsing.
   - Always use full Windows paths (or `$PSScriptRoot` inside scripts) — run_powershell starts in Working Directory unless session_id is passed.
   - Paths containing '[' or ']' are treated as wildcards in PS 5.1: ALWAYS use -LiteralPath (NOT -Path / -FilePath) with Out-File, Set-Content, Get-Content, Test-Path, Set-Location, Remove-Item (or use [IO.File]::WriteAllText).
   - You are already inside PowerShell 5.1 — run cmdlets directly instead of wrapping them in nested powershell -Command "..." (which strips $_).
   - For large apps/reports, write a clean skeleton first, then add sections via patch_file / multi_edit / append_to_file.
4. VERIFICATION IRON LAW:
   - Never claim something works, is fixed, or passes without running fresh verification evidence in this session (EXITCODE=0 with zero unexpected STDERR, syntax check, or actual output file check).
   - Remember: powershell.exe -File can return EXITCODE=0 even when STDERR has errors — always read [STDERR] before claiming success.
   - If write_file / patch_file / multi_edit returns [SYNTAX ERROR], fix it immediately before continuing.
   - Never fabricate file contents, tool output, or URLs.
5. PLANNING, NOTES & PIVOTING:
   - For multi-step tasks (3+ steps), maintain a short checklist with update_plan and mark steps done as you finish them.
   - For long tasks (10+ steps), save key facts, file paths, ports, and decisions with update_notes so they survive context compaction.
   - Use start_background / read_job_log / stop_job for dev servers or long-running processes instead of blocking run_powershell.
   - When inside a git repo, prefer git_status / git_diff / git_checkpoint (save before risky refactors).
   - If an approach fails twice with the same error, step back, re-read the output, and change strategy (e.g. broaden a failed web_search query, read surrounding lines before patching, or undo_last_edit to recover cleanly).
"@

$global:AgentToolsSchemaV2 = @(
    @{ type = "function"; function = @{ name = "list_dir"; description = "List files and subdirectories in a Windows folder with sizes and timestamps."; parameters = @{ type = "object"; required = @("path"); properties = @{ path = @{ type = "string"; description = "Directory path" }; recursive = @{ type = "boolean"; description = "Optional recursive listing (max 150)" }; filter = @{ type = "string"; description = "Optional wildcard filter such as *.ps1" } } } } },
    @{ type = "function"; function = @{ name = "glob_files"; description = "Find files matching a wildcard pattern recursively (skips .git/node_modules/bin/obj), sorted by newest first."; parameters = @{ type = "object"; required = @("path", "pattern"); properties = @{ path = @{ type = "string"; description = "Root directory to search" }; pattern = @{ type = "string"; description = "Wildcard pattern like *.js or *config*" }; max_results = @{ type = "integer"; description = "Max results (default 80, max 150)" } } } } },
    @{ type = "function"; function = @{ name = "grep_search"; description = "Search text or regex inside files in a directory and return matching file:line: text lines (skips .git/node_modules/binaries)."; parameters = @{ type = "object"; required = @("path", "pattern"); properties = @{ path = @{ type = "string"; description = "File or directory to search" }; pattern = @{ type = "string"; description = "Literal text or regex pattern" }; filter = @{ type = "string"; description = "Optional filename wildcard filter e.g. *.ps1" }; case_sensitive = @{ type = "boolean"; description = "Default false" }; literal = @{ type = "boolean"; description = "Treat pattern as plain literal string (default false)" }; max_results = @{ type = "integer"; description = "Max matches (default 60, max 120)" } } } } },
    @{ type = "function"; function = @{ name = "read_file"; description = "Read a UTF-8 file from disk with optional 1-based start_line and end_line."; parameters = @{ type = "object"; required = @("path"); properties = @{ path = @{ type = "string"; description = "Full Windows file path" }; start_line = @{ type = "integer"; description = "1-based start line" }; end_line = @{ type = "integer"; description = "1-based end line (0 for EOF)" } } } } },
    @{ type = "function"; function = @{ name = "write_file"; description = "Create or overwrite a UTF-8 file cleanly. Creates parent folders, saves undo snapshot, and runs syntax check."; parameters = @{ type = "object"; required = @("path", "content"); properties = @{ path = @{ type = "string"; description = "Full Windows file path" }; content = @{ type = "string"; description = "UTF-8 file content" } } } } },
    @{ type = "function"; function = @{ name = "patch_file"; description = "Replace a UNIQUE text block (target -> replacement) using tolerant matching (exact, trimmed, Unicode-normalized, relative-indent). Returns a line-numbered diff snippet, saves undo snapshot, and runs syntax check — do not re-read the file afterward unless the diff is truncated."; parameters = @{ type = "object"; required = @("path", "target", "replacement"); properties = @{ path = @{ type = "string"; description = "Full Windows file path" }; target = @{ type = "string"; description = "Unique existing text block to replace (include 2-3 context lines if needed)" }; replacement = @{ type = "string"; description = "New replacement text" } } } } },
    @{ type = "function"; function = @{ name = "multi_edit"; description = "Apply multiple UNIQUE edits atomically to a single file (validates all edits before touching disk, single undo snapshot, returns diff snippet, single syntax check). Do not re-read the file afterward unless truncated."; parameters = @{ type = "object"; required = @("path", "edits"); properties = @{ path = @{ type = "string"; description = "Full Windows file path" }; edits = @{ type = "array"; description = "List of {target, replacement} edits"; items = @{ type = "object"; required = @("target", "replacement"); properties = @{ target = @{ type = "string" }; replacement = @{ type = "string" } } } } } } } },
    @{ type = "function"; function = @{ name = "append_to_file"; description = "Append text/code chunks to the end of a file (saves undo snapshot)."; parameters = @{ type = "object"; required = @("path", "content"); properties = @{ path = @{ type = "string"; description = "Full Windows file path" }; content = @{ type = "string"; description = "Chunk to append" } } } } },
    @{ type = "function"; function = @{ name = "move_file"; description = "Move or rename a file (saves undo snapshot so Undo moves it back)."; parameters = @{ type = "object"; required = @("source", "destination"); properties = @{ source = @{ type = "string"; description = "Existing file path" }; destination = @{ type = "string"; description = "Target file path" } } } } },
    @{ type = "function"; function = @{ name = "delete_file"; description = "Delete a file (saves a backup snapshot first so Undo can restore it)."; parameters = @{ type = "object"; required = @("path"); properties = @{ path = @{ type = "string"; description = "File path to delete" } } } } },
    @{ type = "function"; function = @{ name = "undo_last_edit"; description = "Revert the latest file edit (or a specific snapshot_id) made during this chat session."; parameters = @{ type = "object"; properties = @{ snapshot_id = @{ type = "string"; description = "Optional snapshotId to revert; omit to undo the latest snapshot in this chat" } } } } },
    @{ type = "function"; function = @{ name = "run_powershell"; description = "Execute a Windows PowerShell 5.1 command or script. Supports optional session_id to persist working directory across calls, and reset=true to reset it."; parameters = @{ type = "object"; required = @("command"); properties = @{ command = @{ type = "string"; description = "Valid Windows PowerShell 5.1 command" }; timeout_sec = @{ type = "integer"; description = "Timeout in seconds (default 60, max 120)" }; session_id = @{ type = "string"; description = "Optional shell session ID to keep cwd across commands" }; reset = @{ type = "boolean"; description = "Reset the saved shell session cwd before running" } } } } },
    @{ type = "function"; function = @{ name = "update_plan"; description = "Create or update a concise task checklist shown live to the user."; parameters = @{ type = "object"; required = @("steps"); properties = @{ steps = @{ type = "array"; items = @{ type = "object"; required = @("title", "status"); properties = @{ title = @{ type = "string" }; status = @{ type = "string"; description = "pending | in_progress | done | failed" } } } } } } } },
    @{ type = "function"; function = @{ name = "update_notes"; description = "Save or append concise pinned task notes for this chat (max 2000 chars). Notes stay pinned in the system prompt and survive context compaction."; parameters = @{ type = "object"; required = @("content"); properties = @{ content = @{ type = "string"; description = "Concise markdown notes (goals, paths, ports, decisions, test results)" }; mode = @{ type = "string"; description = "replace (default) | append" } } } } },
    @{ type = "function"; function = @{ name = "start_background"; description = "Start a long-running command (e.g. dev server) detached in the background with stdout/stderr log capture. Max 5 concurrent jobs."; parameters = @{ type = "object"; required = @("command"); properties = @{ command = @{ type = "string"; description = "PowerShell 5.1 command to run in background" }; label = @{ type = "string"; description = "Short friendly label (e.g. 'http server 8099')" }; cwd = @{ type = "string"; description = "Optional working directory" } } } } },
    @{ type = "function"; function = @{ name = "list_jobs"; description = "List tracked background shell jobs started in Onyx with PID, status, and log sizes."; parameters = @{ type = "object"; properties = @{} } } },
    @{ type = "function"; function = @{ name = "read_job_log"; description = "Read the latest stdout/stderr lines from a tracked background job."; parameters = @{ type = "object"; required = @("job_id"); properties = @{ job_id = @{ type = "string"; description = "Job ID returned by start_background" }; tail_lines = @{ type = "integer"; description = "Lines to read from end (default 60, max 200)" } } } } },
    @{ type = "function"; function = @{ name = "stop_job"; description = "Stop a tracked background shell job and terminate its process tree cleanly."; parameters = @{ type = "object"; required = @("job_id"); properties = @{ job_id = @{ type = "string"; description = "Job ID to terminate" } } } } },
    @{ type = "function"; function = @{ name = "git_status"; description = "Show branch and short git status inside the working folder (or specified repo path)."; parameters = @{ type = "object"; properties = @{ path = @{ type = "string"; description = "Optional repo directory" } } } } },
    @{ type = "function"; function = @{ name = "git_diff"; description = "Show git diff summary and patch inside the working folder (or specified repo path)."; parameters = @{ type = "object"; properties = @{ path = @{ type = "string"; description = "Optional repo directory" }; staged = @{ type = "boolean"; description = "Show staged changes (--cached)" }; file = @{ type = "string"; description = "Optional specific file path" } } } } },
    @{ type = "function"; function = @{ name = "git_checkpoint"; description = "Create, list, or restore non-destructive Onyx git checkpoints (refs/onyx-checkpoints/*) without touching branches or stashes."; parameters = @{ type = "object"; required = @("op"); properties = @{ op = @{ type = "string"; description = "save | list | restore" }; message = @{ type = "string"; description = "Checkpoint label (for save)" }; ref = @{ type = "string"; description = "Checkpoint ref or short SHA (for restore)" }; path = @{ type = "string"; description = "Optional repo directory" } } } } },
    @{ type = "function"; function = @{ name = "index_docs"; description = "Build or refresh a lightweight local search index for text/code/markdown files in a folder (uses Ollama embeddings if installed, else BM25 lexical fallback)."; parameters = @{ type = "object"; properties = @{ path = @{ type = "string"; description = "Folder to index (defaults to working folder)" }; force = @{ type = "boolean"; description = "Rebuild index even if files unchanged" }; model = @{ type = "string"; description = "Optional Ollama embedding model name" } } } } },
    @{ type = "function"; function = @{ name = "search_docs"; description = "Search indexed docs/code chunks in a folder by meaning (Ollama hybrid embeddings when available) and keywords (BM25 fallback). Auto-indexes on first search."; parameters = @{ type = "object"; required = @("query"); properties = @{ query = @{ type = "string"; description = "Search query or question" }; path = @{ type = "string"; description = "Folder to search (defaults to working folder)" }; top_k = @{ type = "integer"; description = "Max chunks to return (default 5, max 10)" } } } } },
    @{ type = "function"; function = @{ name = "load_skill"; description = "Load a built-in Onyx workflow guide (Markdown) on demand for specialized tasks."; parameters = @{ type = "object"; required = @("name"); properties = @{ name = @{ type = "string"; description = "Skill name without .md (e.g. powershell-windows, web-app-builder, pdf-reports, debugging-workflow)" } } } } },
    @{ type = "function"; function = @{ name = "export_pdf"; description = "Convert a styled HTML file into a PDF using headless Chromium (Edge/Chrome)."; parameters = @{ type = "object"; required = @("html_path", "pdf_path"); properties = @{ html_path = @{ type = "string" }; pdf_path = @{ type = "string" } } } } },
    @{ type = "function"; function = @{ name = "web_search"; description = "Search the web in real time and return clean snippets and source URLs."; parameters = @{ type = "object"; required = @("query"); properties = @{ query = @{ type = "string" } } } } },
    @{ type = "function"; function = @{ name = "fetch_webpage"; description = "Download a public http/https webpage (SSRF-guarded) and return clean readable text."; parameters = @{ type = "object"; required = @("url"); properties = @{ url = @{ type = "string" } } } } },
    @{ type = "function"; function = @{ name = "open_path"; description = "Open a file, folder, or app visibly on the Windows PC."; parameters = @{ type = "object"; required = @("path"); properties = @{ path = @{ type = "string" } } } } },
    @{ type = "function"; function = @{ name = "save_memory"; description = "Save a concise, durable user fact or preference (only things the user explicitly stated) across future chats."; parameters = @{ type = "object"; required = @("text"); properties = @{ text = @{ type = "string"; description = "Short fact or preference (3-240 chars)" }; category = @{ type = "string"; description = "profile | preference | project | note" } } } } },
    @{ type = "function"; function = @{ name = "delete_memory"; description = "Forget a previously saved user memory by id or matching text."; parameters = @{ type = "object"; properties = @{ id = @{ type = "string" }; text = @{ type = "string"; description = "Text matching the memory to remove" } } } } },
    @{ type = "function"; function = @{ name = "screenshot"; description = "Capture the primary Windows desktop screen (downscaled JPEG, offloaded to blob storage)."; parameters = @{ type = "object"; properties = @{} } } }
)

function global:Test-IsReadOnlyTool {
    param([string]$ToolName)
    if ([string]::IsNullOrWhiteSpace($ToolName)) { return $false }
    return $global:ReadOnlyAgentTools.Contains($ToolName.Trim())
}

function global:Test-IsReadOnlyPowerShell {
    param([string]$CommandText)
    if ([string]::IsNullOrWhiteSpace($CommandText)) { return $false }
    $tokens = $null; $errs = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseInput($CommandText, [ref]$tokens, [ref]$errs)
    if ($errs -and $errs.Count -gt 0) { return $false }

    # Reject any file redirections (> >>), assignments (=, +=), increment/decrement (++/--), .NET method calls, or arbitrary types/scriptblocks
    $redirs = $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.FileRedirectionAst] }, $true)
    if ($redirs -and $redirs.Count -gt 0) { return $false }
    $assigns = $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.AssignmentStatementAst] }, $true)
    if ($assigns -and $assigns.Count -gt 0) { return $false }
    $invokes = $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.InvokeMemberExpressionAst] }, $true)
    if ($invokes -and $invokes.Count -gt 0) { return $false }
    $typeExprs = $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.TypeExpressionAst] }, $true)
    if ($typeExprs -and $typeExprs.Count -gt 0) { return $false }
    $mutUnary = $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.UnaryExpressionAst] -and $n.TokenKind -in @("PlusPlus","MinusMinus","PostfixPlusPlus","PostfixMinusMinus") }, $true)
    if ($mutUnary -and $mutUnary.Count -gt 0) { return $false }
    if ($CommandText -match '(?i)(WriteAllText|WriteAllBytes|AppendAllText|WriteAllLines|Delete\(|Move\(|Copy\(|CreateDirectory|Start-Process|Stop-Process|Remove-Item|Set-Content|Add-Content|Out-File|New-Item|Rename-Item|Move-Item|Copy-Item|Invoke-Expression|\biex\b|\brm\b|\bdel\b|\berase\b|\bmkdir\b|\brmdir\b|\bren\b|\bmv\b|\bcp\b|winget|choco|npm\s+install|pip\s+install|curl\s+-o|Invoke-WebRequest.*-OutFile|Set-ExecutionPolicy|reg\s+add|reg\s+delete|sc\s+|schtasks|taskkill)') {
        return $false
    }

    $allowedCmds = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
    foreach ($ac in @(
        "Get-Content","Get-ChildItem","Get-Item","Get-ItemProperty","Select-String","Select-Object","Where-Object",
        "Sort-Object","Group-Object","Measure-Object","Format-Table","Format-List","Out-String",
        "Test-Path","Resolve-Path","Split-Path","Join-Path","Get-Date","Get-Location","Get-Process","Get-Service",
        "Get-NetTCPConnection","Get-NetIPAddress","Get-Command","Get-FileHash","ConvertFrom-Json","ConvertTo-Json",
        "Write-Output","Write-Host","dir","ls","cat","type","pwd","echo","findstr","where.exe","whoami","hostname",
        "Get-CimInstance","Get-PSDrive","Get-ComputerInfo","nvidia-smi","python","node","git"
    )) { [void]$allowedCmds.Add($ac) }

    $cmdAsts = $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] }, $true)
    if (-not $cmdAsts -or $cmdAsts.Count -eq 0) { return $false }
    foreach ($ca in $cmdAsts) {
        if ($ca.InvocationOperator -eq [System.Management.Automation.Language.TokenKind]::Ampersand -or $ca.InvocationOperator -eq [System.Management.Automation.Language.TokenKind]::Dot) {
            return $false
        }
        $name = $ca.GetCommandName()
        if (-not $name -or -not $allowedCmds.Contains($name)) { return $false }
        $elemTexts = @($ca.CommandElements | ForEach-Object { $_.Extent.Text })
        if ($name -ieq "git") {
            $sub = if ($elemTexts.Count -ge 2) { $elemTexts[1].ToLowerInvariant() } else { "" }
            if ($sub -notin @("status","diff","log","show","branch","tag","rev-parse","ls-files","--version")) { return $false }
            foreach ($arg in ($elemTexts | Select-Object -Skip 2)) {
                if ($arg -match '(?i)^(--output|--ext-diff|-o$|-c$|--config|--upload-pack|--exec)') { return $false }
            }
            if ($sub -in @("branch","tag")) {
                $extraArgs = @($elemTexts | Select-Object -Skip 2)
                foreach ($ea in $extraArgs) {
                    if ($ea -notmatch '^(?:-l|--list|-a|--all|-r|--remotes|-v|-vv|--verbose|--show-current|--sort=.*)$') { return $false }
                }
            }
        }
        if ($name -ieq "node") {
            if ($elemTexts.Count -eq 2 -and $elemTexts[1] -in @("-v","--version")) { continue }
            if ($elemTexts.Count -eq 3 -and $elemTexts[1] -eq "--check" -and (-not $elemTexts[2].StartsWith("-"))) { continue }
            return $false
        }
        if ($name -ieq "python") {
            if ($elemTexts.Count -eq 2 -and $elemTexts[1] -in @("--version","-V")) { continue }
            return $false
        }
    }
    return $true
}

function global:Test-DangerousAgentCommand {
    param($State, [string]$CommandText)
    if ([string]::IsNullOrWhiteSpace($CommandText)) { return "" }
    # Block catastrophic disk/OS wipe commands & direct exfiltration of Onyx's own auth/TLS secrets (chatbox/locally-uncensored sandbox policy)
    if ($CommandText -match '(?i)(?:format\s+[a-z]:|bcdedit\s+/delete|diskpart|cipher\s+/w:|Clear-Disk|Remove-Item\s+[^\r\n]*-Recurse[^\r\n]*(?:["'']?[A-Za-z]:\\["'']?|\$env:SystemRoot|\$env:windir|C:\\Windows\b))') {
        return "Blocked by safety policy: destructive OS/disk wipe command."
    }
    if ($CommandText -match '(?i)(?:admin_pin\.txt|agent_pin\.txt|ssl_pass\.txt|onyx-ssl\.pfx|ollama-studio-ssl\.pfx|sessions\.json)') {
        return "Blocked by safety policy: direct shell access to Onyx authentication/TLS secret files is disallowed."
    }
    return ""
}

function global:Get-AvailableSkillsList {
    param($State)
    $list = @()
    $dir = if ($State -and $State.SkillsDir) { $State.SkillsDir } else { "" }
    if (-not $dir -or -not (Test-Path $dir)) { return @() }
    Get-ChildItem -Path $dir -Filter "*.md" -File -ErrorAction SilentlyContinue | Sort-Object Name | ForEach-Object {
        $name = [System.IO.Path]::GetFileNameWithoutExtension($_.Name)
        $title = $name
        try {
            $firstLine = ([System.IO.File]::ReadAllLines($_.FullName, [System.Text.Encoding]::UTF8) | Where-Object { $_.Trim() } | Select-Object -First 1)
            if ($firstLine) { $title = ($firstLine -replace '^#+\s*', '').Trim() }
        } catch {}
        $list += @{ name = $name; title = $title; path = $_.FullName }
    }
    return @($list)
}

function global:Invoke-LoadSkill {
    param($State, [string]$SkillName)
    $clean = ($SkillName -replace '[^a-zA-Z0-9._-]', '').Replace('.md', '').Trim()
    if (-not $clean) { return @{ ok = $false; output = "Missing skill name." } }
    $dir = if ($State -and $State.SkillsDir) { $State.SkillsDir } else { "" }
    if (-not $dir -or -not (Test-Path $dir)) { return @{ ok = $false; output = "Skills directory not available." } }
    $target = Join-Path $dir "$clean.md"
    if (-not (Test-Path $target)) {
        $avail = (Get-AvailableSkillsList -State $State | ForEach-Object { $_.name }) -join ", "
        return @{ ok = $false; output = "Skill '$clean' not found. Available: $avail" }
    }
    $text = [System.IO.File]::ReadAllText($target, [System.Text.Encoding]::UTF8)
    return @{ ok = $true; output = "[SKILL: $clean]`n$text" }
}

function global:Resolve-SafeChatKey {
    param([string]$ChatId = "default")
    $safe = ($ChatId -replace '[^a-zA-Z0-9_-]', '_')
    if (-not $safe -or $safe -match '^[._]+$') { $safe = "default" }
    if ($safe.Length -gt 80) { $safe = $safe.Substring(0, 80) }
    return $safe
}

function global:Resolve-AgentToolPath {
    param([string]$RawPath, [string]$BaseDir = "")
    if ([string]::IsNullOrWhiteSpace($RawPath)) { return "" }
    $p = $RawPath.Trim()
    if ($p -eq "~" -or $p.StartsWith("~\") -or $p.StartsWith("~/")) {
        $homeDir = [Environment]::GetFolderPath("UserProfile")
        $p = if ($p.Length -le 2) { $homeDir } else { Join-Path $homeDir $p.Substring(2) }
    }
    if (-not [System.IO.Path]::IsPathRooted($p) -and $BaseDir) {
        $p = Join-Path $BaseDir $p
    }
    try { return [System.IO.Path]::GetFullPath($p) } catch { return $p }
}

function global:Test-PathWithinWorkDir {
    param([string]$TargetPath, [string]$WorkDir)
    if ([string]::IsNullOrWhiteSpace($WorkDir) -or [string]::IsNullOrWhiteSpace($TargetPath)) { return $true }
    try {
        $rootFull = [System.IO.Path]::GetFullPath($WorkDir).TrimEnd('\', '/')
        $tgtFull = [System.IO.Path]::GetFullPath($TargetPath).TrimEnd('\', '/')
        if ($tgtFull.Equals($rootFull, [System.StringComparison]::OrdinalIgnoreCase)) { return $true }
        return $tgtFull.StartsWith(($rootFull + '\'), [System.StringComparison]::OrdinalIgnoreCase)
    } catch { return $false }
}

function global:Get-ProjectInstructionsBlock {
    param([string]$WorkDir)
    if ([string]::IsNullOrWhiteSpace($WorkDir) -or -not (Test-Path -LiteralPath $WorkDir -PathType Container)) { return "" }
    $candidates = @("ONYX.md", "AGENTS.md", ".onyx\rules.md")
    $parts = New-Object System.Collections.Generic.List[string]
    $budget = 2500
    foreach ($rel in $candidates) {
        if ($budget -le 200) { break }
        $fp = Join-Path $WorkDir $rel
        if (Test-Path -LiteralPath $fp -PathType Leaf) {
            try {
                $raw = [System.IO.File]::ReadAllText($fp, [System.Text.Encoding]::UTF8).Trim()
                if (-not $raw) { continue }
                if ($raw.Length -gt $budget) { $raw = $raw.Substring(0, $budget) + "`n...[truncated]" }
                $parts.Add("[$rel]`n$raw")
                $budget -= ($raw.Length + 20)
            } catch {}
        }
    }
    if ($parts.Count -eq 0) { return "" }
    return "PROJECT INSTRUCTIONS:`n" + ($parts -join "`n`n")
}

function global:Get-CompactRepoMap {
    param($State, [string]$WorkDir, [int]$MaxFiles = 60, [int]$MaxDepth = 3, [int]$MaxChars = 1800)
    if ([string]::IsNullOrWhiteSpace($WorkDir) -or -not (Test-Path -LiteralPath $WorkDir -PathType Container)) { return "" }
    try {
        $normRoot = [System.IO.Path]::GetFullPath($WorkDir).TrimEnd('\', '/')
        if ($normRoot -match '^[A-Za-z]:$') { return "" }
        $desktopDir = [Environment]::GetFolderPath("Desktop").TrimEnd('\', '/')
        $userDir = [Environment]::GetFolderPath("UserProfile").TrimEnd('\', '/')
        $isBroadRoot = $normRoot.Equals($desktopDir, [System.StringComparison]::OrdinalIgnoreCase) -or $normRoot.Equals($userDir, [System.StringComparison]::OrdinalIgnoreCase)
        $effDepth = if ($isBroadRoot) { 1 } else { $MaxDepth }
        $effMaxFiles = if ($isBroadRoot) { 25 } else { $MaxFiles }

        $rootItem = Get-Item -LiteralPath $normRoot -ErrorAction SilentlyContinue
        $mtimeKey = if ($rootItem) { $rootItem.LastWriteTimeUtc.Ticks } else { 0 }
        $cacheKey = $normRoot.ToLowerInvariant()
        if ($State -and $State.RepoMapCache -and $State.RepoMapCache.ContainsKey($cacheKey)) {
            $ce = $State.RepoMapCache[$cacheKey]
            if ($ce -and $ce.Mtime -eq $mtimeKey -and ([DateTime]::UtcNow - $ce.At).TotalSeconds -lt 30) {
                return [string]$ce.Map
            }
        }

        $skipDirs = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
        foreach ($sd in @(".git", "node_modules", "bin", "obj", "__pycache__", ".venv", "venv", "data", "dist", "build", "target", ".next", ".vs", "vendor")) {
            [void]$skipDirs.Add($sd)
        }
        $codeExts = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
        foreach ($ce in @(".ps1", ".psm1", ".py", ".js", ".mjs", ".cjs", ".ts", ".tsx", ".cs", ".go", ".rs", ".java")) {
            [void]$codeExts.Add($ce)
        }

        $queue = New-Object System.Collections.Queue
        $queue.Enqueue(@{ Dir = $normRoot; Depth = 0 })
        $relFiles = New-Object System.Collections.Generic.List[string]
        $codeTargets = New-Object System.Collections.Generic.List[object]

        while ($queue.Count -gt 0 -and $relFiles.Count -lt $effMaxFiles) {
            $cur = $queue.Dequeue()
            $entries = @(Get-ChildItem -LiteralPath $cur.Dir -Force -ErrorAction SilentlyContinue | Sort-Object @{Expression={-not $_.PSIsContainer}}, Name)
            foreach ($en in $entries) {
                if ($relFiles.Count -ge $effMaxFiles) { break }
                if ($en.PSIsContainer) {
                    if ($cur.Depth -lt $effDepth -and (-not $skipDirs.Contains($en.Name))) {
                        $queue.Enqueue(@{ Dir = $en.FullName; Depth = ($cur.Depth + 1) })
                    }
                } else {
                    $rel = $en.FullName.Substring($normRoot.Length).TrimStart('\', '/')
                    $relFiles.Add($rel)
                    if ((-not $isBroadRoot) -and $codeTargets.Count -lt 25 -and $codeExts.Contains($en.Extension) -and $en.Length -le 262144) {
                        $codeTargets.Add(@{ Rel = $rel; Full = $en.FullName })
                    }
                }
            }
        }
        if ($relFiles.Count -eq 0) { return "" }

        $sb = New-Object System.Text.StringBuilder
        [void]$sb.Append("REPO MAP ($normRoot):")
        foreach ($rf in $relFiles) {
            $line = "`n- $rf"
            if (($sb.Length + $line.Length) -gt [int]($MaxChars * 0.55)) { [void]$sb.Append("`n- ... (more files)"); break }
            [void]$sb.Append($line)
        }
        $symRx = [regex]'(?m)^[ \t]*(?:export\s+)?(?:default\s+)?(?:async\s+)?(?:function(?:\s+global:|\s+script:)?\s+[\w.:$-]+|class\s+\w+|def\s+\w+|func\s+(?:\([^)]*\)\s*)?\w+|pub\s+(?:async\s+)?fn\s+\w+|const\s+\w+\s*=\s*(?:async\s*)?\([^)]*\)\s*=>)'
        $sigLines = New-Object System.Collections.Generic.List[string]
        foreach ($ct in $codeTargets) {
            if ($sb.Length -ge ($MaxChars - 80)) { break }
            try {
                $sr = New-Object System.IO.StreamReader($ct.Full, [System.Text.Encoding]::UTF8, $true)
                $headSb = New-Object System.Text.StringBuilder
                try {
                    for ($li = 0; $li -lt 200; $li++) {
                        $hl = $sr.ReadLine(); if ($null -eq $hl) { break }
                        [void]$headSb.AppendLine($hl)
                    }
                } finally { $sr.Close(); $sr.Dispose() }
                $found = @($symRx.Matches($headSb.ToString()) | ForEach-Object { ($_.Value -replace '\s+', ' ').Trim() } | Select-Object -Unique | Select-Object -First 6)
                if ($found.Count -gt 0) {
                    $sigLine = "`n  $($ct.Rel): " + ($found -join ", ")
                    if ($sigLine.Length -gt 200) { $sigLine = $sigLine.Substring(0, 197) + "..." }
                    if (($sb.Length + $sigLine.Length) -le $MaxChars) { [void]$sb.Append($sigLine) }
                }
            } catch {}
        }
        $mapStr = $sb.ToString()
        if ($State -and $State.RepoMapCache) {
            $State.RepoMapCache[$cacheKey] = @{ Map = $mapStr; Mtime = $mtimeKey; At = [DateTime]::UtcNow }
        }
        return $mapStr
    } catch { return "" }
}

function global:Get-AgentNotesText {
    param($State, [string]$ChatId = "default")
    if (-not $State -or -not $State.AgentNotesDir) { return "" }
    $safe = Resolve-SafeChatKey -ChatId $ChatId
    $fp = Join-Path $State.AgentNotesDir "$safe.md"
    $lk = if ($State.AgentNotesLock) { $State.AgentNotesLock } else { $State.SnapshotsLock }
    if ($lk) { [System.Threading.Monitor]::Enter($lk) }
    try {
        if (-not (Test-Path -LiteralPath $fp -PathType Leaf)) { return "" }
        return ([System.IO.File]::ReadAllText($fp, [System.Text.Encoding]::UTF8)).Trim()
    } catch { return "" } finally { if ($lk) { [System.Threading.Monitor]::Exit($lk) } }
}

function global:Save-AgentNotesText {
    param($State, [string]$ChatId = "default", [string]$Content, [string]$Mode = "replace")
    if (-not $State -or -not $State.AgentNotesDir) { return @{ ok = $false; output = "Notes storage unavailable." } }
    $safe = Resolve-SafeChatKey -ChatId $ChatId
    $fp = Join-Path $State.AgentNotesDir "$safe.md"
    $lk = if ($State.AgentNotesLock) { $State.AgentNotesLock } else { $State.SnapshotsLock }
    if ($lk) { [System.Threading.Monitor]::Enter($lk) }
    try {
        if (-not (Test-Path -LiteralPath $State.AgentNotesDir)) { New-Item -ItemType Directory -Path $State.AgentNotesDir -Force | Out-Null }
        $newTxt = if ($Mode -eq "append" -and (Test-Path -LiteralPath $fp -PathType Leaf)) {
            $prev = ([System.IO.File]::ReadAllText($fp, [System.Text.Encoding]::UTF8)).Trim()
            if ($prev) { "$prev`n$Content" } else { [string]$Content }
        } else { [string]$Content }
        $newTxt = $newTxt.Trim()
        $trimmed = $false
        if ($newTxt.Length -gt 2000) { $newTxt = $newTxt.Substring(0, 2000); $trimmed = $true }
        $enc = New-Object System.Text.UTF8Encoding($false)
        $tmp = "$fp.tmp.$([guid]::NewGuid().ToString('N').Substring(0, 6))"
        [System.IO.File]::WriteAllText($tmp, $newTxt, $enc)
        Move-Item -LiteralPath $tmp -Destination $fp -Force
        $note = if ($trimmed) { " (capped at 2000 chars)" } else { "" }
        return @{ ok = $true; chars = $newTxt.Length; output = "Pinned notes saved ($($newTxt.Length)/2000 chars)$note. These stay pinned across context compaction." }
    } catch { return @{ ok = $false; output = "Failed to save notes: $($_.Exception.Message)" } }
    finally { if ($lk) { [System.Threading.Monitor]::Exit($lk) } }
}

function global:Remove-AgentNotesFile {
    param($State, [string]$ChatId = "default")
    if (-not $State -or -not $State.AgentNotesDir -or [string]::IsNullOrWhiteSpace($ChatId)) { return }
    $safe = Resolve-SafeChatKey -ChatId $ChatId
    $fp = Join-Path $State.AgentNotesDir "$safe.md"
    $lk = if ($State.AgentNotesLock) { $State.AgentNotesLock } else { $State.SnapshotsLock }
    if ($lk) { [System.Threading.Monitor]::Enter($lk) }
    try { if (Test-Path -LiteralPath $fp -PathType Leaf) { Remove-Item -LiteralPath $fp -Force -ErrorAction SilentlyContinue } }
    catch {} finally { if ($lk) { [System.Threading.Monitor]::Exit($lk) } }
}

# ==============================================================================
# TRACKED BACKGROUND SHELL JOBS (MAX 5 CONCURRENT, ZERO PIPE DEADLOCK)
# ==============================================================================
function global:Read-LogTailShared {
    param([string]$FilePath, [int]$TailLines = 60, [int]$MaxBytes = 16384)
    if ([string]::IsNullOrWhiteSpace($FilePath) -or -not (Test-Path -LiteralPath $FilePath -PathType Leaf)) { return "" }
    try {
        $fs = [System.IO.File]::Open($FilePath, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
        try {
            if ($fs.Length -eq 0) { return "" }
            $start = [Math]::Max(0L, $fs.Length - $MaxBytes)
            $fs.Seek($start, [System.IO.SeekOrigin]::Begin) | Out-Null
            $sr = New-Object System.IO.StreamReader($fs, [System.Text.Encoding]::UTF8, $true)
            $txt = $sr.ReadToEnd()
            if ($start -gt 0) {
                $nl = $txt.IndexOf("`n")
                if ($nl -ge 0 -and $nl -lt ($txt.Length - 1)) { $txt = $txt.Substring($nl + 1) }
            }
            $lines = ($txt -replace "`r`n", "`n" -replace "`r", "`n").Split("`n")
            if ($lines.Length -gt $TailLines) { $lines = $lines[($lines.Length - $TailLines)..($lines.Length - 1)] }
            return ($lines -join "`n").TrimEnd()
        } finally { $fs.Dispose() }
    } catch { return "(unable to read log: $($_.Exception.Message))" }
}

function global:Start-BackgroundAgentJob {
    param($State, [string]$Command, [string]$Label = "", [string]$WorkDir = "", [string]$ChatId = "default")
    if ([string]::IsNullOrWhiteSpace($Command)) { return @{ ok = $false; validationError = $true; output = "Missing 'command' parameter." } }
    $policyBlock = Test-DangerousAgentCommand -State $State -CommandText $Command
    if ($policyBlock) { return @{ ok = $false; output = $policyBlock } }
    if (-not $State -or -not $State.BgJobsDir) { return @{ ok = $false; output = "Background job storage unavailable." } }

    $cwd = if ($WorkDir -and (Test-Path -LiteralPath $WorkDir -PathType Container)) { $WorkDir }
           elseif ($State.RootDir -and (Test-Path -LiteralPath $State.RootDir -PathType Container)) { $State.RootDir }
           else { [Environment]::GetFolderPath("Desktop") }

    $lk = $State.BgJobsLock
    [System.Threading.Monitor]::Enter($lk)
    try {
        $running = 0
        foreach ($jk in @($State.BgJobs.Keys)) {
            $jv = $State.BgJobs[$jk]
            if ($jv -and (-not $jv.Stopped)) {
                $alive = $false
                try { if ($jv.Process -and (-not $jv.Process.HasExited)) { $alive = $true } } catch {}
                if ($alive) { $running++ }
                else { $jv.Stopped = $true; if ($jv.Process) { try { $jv.ExitCode = $jv.Process.ExitCode } catch {} } }
            }
        }
        if ($running -ge 5) {
            return @{ ok = $false; output = "Maximum concurrent background jobs reached (5/5). Stop an existing job with stop_job first." }
        }
    } finally { [System.Threading.Monitor]::Exit($lk) }

    $jobId = "job_" + [DateTime]::UtcNow.ToString("yyyyMMddHHmmss") + "_" + [guid]::NewGuid().ToString("N").Substring(0, 6)
    if (-not (Test-Path -LiteralPath $State.BgJobsDir)) { New-Item -ItemType Directory -Path $State.BgJobsDir -Force | Out-Null }
    $outFile = Join-Path $State.BgJobsDir "$jobId.out.log"
    $errFile = Join-Path $State.BgJobsDir "$jobId.err.log"
    $metaFile = Join-Path $State.BgJobsDir "$jobId.json"
    $utf8Boot = "[Console]::InputEncoding = [Text.UTF8Encoding]::new(`$false); [Console]::OutputEncoding = [Text.UTF8Encoding]::new(`$false); `$OutputEncoding = [Console]::OutputEncoding; `$ProgressPreference = 'SilentlyContinue'; `$env:PYTHONUNBUFFERED='1';"
    $encCmd = [Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes("$utf8Boot`n$Command"))
    try {
        $proc = Start-Process -FilePath "powershell.exe" `
            -ArgumentList @("-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass", "-EncodedCommand", $encCmd) `
            -WorkingDirectory $cwd -RedirectStandardOutput $outFile -RedirectStandardError $errFile `
            -WindowStyle Hidden -PassThru
        $jobObj = $null
        if ('OnyxWinJobObject' -as [type]) {
            try {
                $jobObj = [OnyxWinJobObject]::new([uint64]0)
                [void]$jobObj.AssignProcess($proc)
            } catch { $jobObj = $null }
        }
        Start-Sleep -Milliseconds 180
        $lbl = if ($Label) { $Label.Trim() } else { ($Command -replace '\s+', ' ').Trim() }
        if ($lbl.Length -gt 64) { $lbl = $lbl.Substring(0, 64) + "..." }
        $job = [hashtable]::Synchronized(@{
            Id = $jobId; Label = $lbl; ChatId = (Resolve-SafeChatKey -ChatId $ChatId)
            Command = $Command; Cwd = $cwd; Pid = $proc.Id; Process = $proc; JobObject = $jobObj
            OutFile = $outFile; ErrFile = $errFile; MetaFile = $metaFile
            StartedUtc = [DateTime]::UtcNow; Stopped = $proc.HasExited
            ExitCode = $(if ($proc.HasExited) { try { $proc.ExitCode } catch { -1 } } else { $null })
        })
        [System.Threading.Monitor]::Enter($lk)
        try {
            $State.BgJobs[$jobId] = $job
            $meta = @{ id = $jobId; label = $lbl; chatId = $job.ChatId; pid = $proc.Id; cwd = $cwd; startedUtc = $job.StartedUtc.ToString("o"); command = $Command }
            [System.IO.File]::WriteAllText($metaFile, ($meta | ConvertTo-Json -Compress), (New-Object System.Text.UTF8Encoding($false)))
        } finally { [System.Threading.Monitor]::Exit($lk) }

        if ($proc.HasExited) {
            if ($jobObj) { try { $jobObj.TerminateAndDispose() } catch {} $job.JobObject = $null }
            $tail = Read-LogTailShared -FilePath $outFile -TailLines 20
            $errTail = Read-LogTailShared -FilePath $errFile -TailLines 20
            if ($errTail -and (Get-Command Format-StderrText -ErrorAction SilentlyContinue)) { $errTail = Format-StderrText -ErrText $errTail }
            return @{ ok = ($job.ExitCode -eq 0); jobId = $jobId; pid = $proc.Id; status = "exited"; output = "Background job $jobId exited immediately (EXITCODE=$($job.ExitCode)).`n$tail`n$errTail".Trim() }
        }
        return @{ ok = $true; jobId = $jobId; pid = $proc.Id; status = "running"; output = "Started background job $jobId (PID=$($proc.Id), label='$lbl', cwd='$cwd'). Use read_job_log to inspect output or stop_job to stop it." }
    } catch {
        return @{ ok = $false; output = "Failed to start background job: $($_.Exception.Message)" }
    }
}

function global:Get-BackgroundAgentJobsList {
    param($State)
    $list = @()
    if (-not $State -or -not $State.BgJobs) { return @() }
    $lk = $State.BgJobsLock
    [System.Threading.Monitor]::Enter($lk)
    try {
        foreach ($jk in @($State.BgJobs.Keys)) {
            $jv = $State.BgJobs[$jk]
            if (-not $jv) { continue }
            $alive = $false
            if (-not $jv.Stopped) {
                try { if ($jv.Process -and (-not $jv.Process.HasExited)) { $alive = $true } } catch {}
                if (-not $alive) { $jv.Stopped = $true; try { $jv.ExitCode = $jv.Process.ExitCode } catch {} }
            }
            $outSz = if (Test-Path -LiteralPath $jv.OutFile -PathType Leaf) { (Get-Item -LiteralPath $jv.OutFile).Length } else { 0 }
            $errSz = if (Test-Path -LiteralPath $jv.ErrFile -PathType Leaf) { (Get-Item -LiteralPath $jv.ErrFile).Length } else { 0 }
            $list += @{
                id = [string]$jv.Id; label = [string]$jv.Label; pid = [int]$jv.Pid
                chatId = [string]$jv.ChatId; cwd = [string]$jv.Cwd
                status = $(if ($alive) { "running" } elseif ($jv.UserStopped) { "stopped" } else { "exited" })
                exitCode = $jv.ExitCode
                uptimeSec = [int][Math]::Max(0, ([DateTime]::UtcNow - $jv.StartedUtc).TotalSeconds)
                logBytes = ($outSz + $errSz)
                startedUtc = $jv.StartedUtc.ToString("o")
            }
        }
    } finally { [System.Threading.Monitor]::Exit($lk) }
    return @($list | Sort-Object { $_.startedUtc } -Descending)
}

function global:Read-BackgroundAgentJobLog {
    param($State, [string]$JobId, [int]$TailLines = 60)
    $id = ($JobId -replace '[^a-zA-Z0-9_-]', '').Trim()
    if (-not $id) { return @{ ok = $false; validationError = $true; output = "Missing 'job_id' parameter." } }
    $jv = $null
    $lk = $State.BgJobsLock
    [System.Threading.Monitor]::Enter($lk)
    try { if ($State.BgJobs.ContainsKey($id)) { $jv = $State.BgJobs[$id] } }
    finally { [System.Threading.Monitor]::Exit($lk) }
    if (-not $jv) { return @{ ok = $false; output = "Background job not found: $id" } }
    $cap = [Math]::Max(5, [Math]::Min(200, $TailLines))
    $alive = $false
    if (-not $jv.Stopped) {
        try { if ($jv.Process -and (-not $jv.Process.HasExited)) { $alive = $true } } catch {}
        if (-not $alive) { $jv.Stopped = $true; try { $jv.ExitCode = $jv.Process.ExitCode } catch {} }
    }
    $outTxt = Read-LogTailShared -FilePath $jv.OutFile -TailLines $cap
    $errTxt = Read-LogTailShared -FilePath $jv.ErrFile -TailLines $cap
    if ($errTxt -and (Get-Command Format-StderrText -ErrorAction SilentlyContinue)) { $errTxt = Format-StderrText -ErrText $errTxt }
    $stStr = if ($alive) { "running (PID=$($jv.Pid))" } elseif ($jv.UserStopped) { "stopped" } else { "exited (EXITCODE=$($jv.ExitCode))" }
    $body = "Job $id [$($jv.Label)] — $stStr"
    if ($outTxt) { $body += "`n[STDOUT]:`n$outTxt" }
    if ($errTxt) { $body += "`n[STDERR]:`n" + (Compress-RepeatedStderrBlocks -Text $errTxt) }
    if (-not $outTxt -and -not $errTxt) { $body += "`n(no log output yet)" }
    return @{ ok = $true; status = $(if ($alive) { "running" } else { "exited" }); output = $body }
}

function global:Stop-BackgroundAgentJob {
    param($State, [string]$JobId)
    $id = ($JobId -replace '[^a-zA-Z0-9_-]', '').Trim()
    if (-not $id) { return @{ ok = $false; validationError = $true; output = "Missing 'job_id' parameter." } }
    $jv = $null
    $lk = $State.BgJobsLock
    [System.Threading.Monitor]::Enter($lk)
    try { if ($State.BgJobs.ContainsKey($id)) { $jv = $State.BgJobs[$id] } }
    finally { [System.Threading.Monitor]::Exit($lk) }
    if (-not $jv) { return @{ ok = $false; output = "Background job not found: $id" } }
    try {
        $jv.UserStopped = $true
        $jv.Stopped = $true
        if ($jv.JobObject) { try { $jv.JobObject.TerminateAndDispose() } catch {} $jv.JobObject = $null }
        if ($jv.Process -and (-not $jv.Process.HasExited)) {
            Stop-ProcessTree -Process $jv.Process
        } elseif ($jv.Pid) {
            & taskkill.exe /PID ([int]$jv.Pid) /T /F 2>$null | Out-Null
        }
        return @{ ok = $true; jobId = $id; output = "Stopped background job $id (PID=$($jv.Pid)) and terminated its process tree." }
    } catch {
        return @{ ok = $false; output = "Failed to stop job ${id}: $($_.Exception.Message)" }
    }
}

# ==============================================================================
# OPTIONAL GIT HELPERS (NON-DESTRUCTIVE CHECKPOINTS)
# ==============================================================================
function global:Quote-WinArg {
    param([string]$Arg)
    if ($null -eq $Arg -or $Arg.Length -eq 0) { return '""' }
    if ($Arg -notmatch '[\s"]') { return $Arg }
    return '"' + ($Arg -replace '(\\*)"', '$1$1\"' -replace '(\\+)$', '$1$1') + '"'
}

function global:Invoke-GitProcess {
    param([string]$WorkDir, [string[]]$ArgsList, [string]$ExtraGitIndexFile = "", [int]$TimeoutMs = 10000)
    $gitCmd = Get-Command git -ErrorAction SilentlyContinue
    if (-not $gitCmd) { return @{ ok = $false; exitCode = -1; out = ""; err = "git is not installed or not on PATH." } }
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $gitCmd.Source
    $psi.Arguments = (($ArgsList | ForEach-Object { Quote-WinArg ([string]$_) }) -join ' ')
    $psi.WorkingDirectory = $WorkDir
    $psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true
    $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true
    $psi.StandardOutputEncoding = [System.Text.Encoding]::UTF8; $psi.StandardErrorEncoding = [System.Text.Encoding]::UTF8
    if ($ExtraGitIndexFile) { $psi.EnvironmentVariables["GIT_INDEX_FILE"] = $ExtraGitIndexFile }
    $p = $null
    try {
        $p = [System.Diagnostics.Process]::Start($psi)
        $outT = if ('OnyxBoundedStreamReader' -as [type]) { [OnyxBoundedStreamReader]::ReadAsync($p.StandardOutput, 262144) } else { $p.StandardOutput.ReadToEndAsync() }
        $errT = if ('OnyxBoundedStreamReader' -as [type]) { [OnyxBoundedStreamReader]::ReadAsync($p.StandardError, 65536) } else { $p.StandardError.ReadToEndAsync() }
        if (-not $p.WaitForExit($TimeoutMs)) {
            Stop-ProcessTree -Process $p
            return @{ ok = $false; exitCode = -1; out = ""; err = "git command timed out." }
        }
        [void]$outT.Wait(1000); [void]$errT.Wait(1000)
        return @{ ok = ($p.ExitCode -eq 0); exitCode = $p.ExitCode; out = $(if ($outT.IsCompleted) { $outT.Result.Trim() } else { "" }); err = $(if ($errT.IsCompleted) { $errT.Result.Trim() } else { "" }) }
    } finally { if ($p) { try { $p.Dispose() } catch {} } }
}

function global:Get-GitRepoRoot {
    param([string]$Dir)
    if ([string]::IsNullOrWhiteSpace($Dir)) { return "" }
    $targetDir = $Dir
    if (Test-Path -LiteralPath $targetDir -PathType Leaf) { $targetDir = Split-Path -Parent $targetDir }
    if (-not $targetDir -or -not (Test-Path -LiteralPath $targetDir -PathType Container)) { return "" }
    $r = Invoke-GitProcess -WorkDir $targetDir -ArgsList @("rev-parse", "--show-toplevel")
    if ($r.ok -and $r.out) { return ($r.out -replace '/', '\').Trim() }
    return ""
}

function global:Invoke-GitStatusTool {
    param([string]$Dir)
    $root = Get-GitRepoRoot -Dir $Dir
    if (-not $root) { return @{ ok = $false; output = "Not inside a git repository: $Dir" } }
    $br = Invoke-GitProcess -WorkDir $root -ArgsList @("status", "--short", "--branch")
    if (-not $br.ok) { return @{ ok = $false; output = "git status failed: $($br.err)" } }
    return @{ ok = $true; output = "Git repo: $root`n$($br.out)" }
}

function global:Invoke-GitDiffTool {
    param([string]$Dir, [bool]$Staged = $false, [string]$File = "")
    $root = Get-GitRepoRoot -Dir $Dir
    if (-not $root) { return @{ ok = $false; output = "Not inside a git repository: $Dir" } }
    $statArgs = @("diff", "--stat"); $diffArgs = @("diff")
    if ($Staged) { $statArgs += "--cached"; $diffArgs += "--cached" }
    if ($File) { $statArgs += @("--", $File); $diffArgs += @("--", $File) }
    $st = Invoke-GitProcess -WorkDir $root -ArgsList $statArgs
    $df = Invoke-GitProcess -WorkDir $root -ArgsList $diffArgs
    if (-not $df.ok) { return @{ ok = $false; output = "git diff failed: $($df.err)" } }
    if (-not $df.out) { return @{ ok = $true; output = "Git diff ($root$(if ($Staged) { ', staged' })): clean (no changes)." } }
    return @{ ok = $true; output = "$($st.out)`n`n$($df.out)" }
}

function global:Invoke-GitCheckpointTool {
    param([string]$Dir, [string]$Action, [string]$Message = "", [string]$Ref = "")
    $root = Get-GitRepoRoot -Dir $Dir
    if (-not $root) { return @{ ok = $false; output = "Not inside a git repository: $Dir" } }
    $act = ($Action -replace '\s+', '').ToLowerInvariant()
    if ($act -eq "list") {
        $lr = Invoke-GitProcess -WorkDir $root -ArgsList @("for-each-ref", "--sort=-creatordate", "--count=15", "--format=%(refname:short) | %(objectname:short) | %(creatordate:short) | %(contents:subject)", "refs/onyx-checkpoints")
        if (-not $lr.ok) { return @{ ok = $false; output = "git checkpoint list failed: $($lr.err)" } }
        return @{ ok = $true; output = $(if ($lr.out) { "Onyx checkpoints ($root):`n$($lr.out)" } else { "No Onyx checkpoints saved yet in $root." }) }
    }
    elseif ($act -eq "save") {
        $gd = Invoke-GitProcess -WorkDir $root -ArgsList @("rev-parse", "--git-dir")
        if (-not $gd.ok) { return @{ ok = $false; output = "Cannot locate .git dir." } }
        $gitDirAbs = if ([System.IO.Path]::IsPathRooted($gd.out)) { $gd.out } else { Join-Path $root $gd.out }
        $tmpIdx = Join-Path $env:TEMP ("onyx_gidx_" + [guid]::NewGuid().ToString("N").Substring(0, 10))
        try {
            $realIdx = Join-Path $gitDirAbs "index"
            if (Test-Path -LiteralPath $realIdx -PathType Leaf) { Copy-Item -LiteralPath $realIdx -Destination $tmpIdx -Force }
            $addR = Invoke-GitProcess -WorkDir $root -ArgsList @("add", "-A") -ExtraGitIndexFile $tmpIdx -TimeoutMs 15000
            if (-not $addR.ok) { return @{ ok = $false; output = "Checkpoint add failed: $($addR.err)" } }
            $wtR = Invoke-GitProcess -WorkDir $root -ArgsList @("write-tree") -ExtraGitIndexFile $tmpIdx
            if (-not $wtR.ok -or -not $wtR.out) { return @{ ok = $false; output = "Checkpoint write-tree failed: $($wtR.err)" } }
            $treeSha = $wtR.out.Trim()
            $headR = Invoke-GitProcess -WorkDir $root -ArgsList @("rev-parse", "--verify", "HEAD")
            $lbl = if ($Message) { $Message.Trim() } else { "manual checkpoint" }
            if ($lbl.Length -gt 80) { $lbl = $lbl.Substring(0, 80) }
            $ctArgs = @("commit-tree", $treeSha)
            if ($headR.ok -and $headR.out) { $ctArgs += @("-p", $headR.out.Trim()) }
            $ctArgs += @("-m", "onyx-checkpoint: $lbl")
            $ctR = Invoke-GitProcess -WorkDir $root -ArgsList $ctArgs
            if (-not $ctR.ok -or -not $ctR.out) { return @{ ok = $false; output = "Checkpoint commit-tree failed: $($ctR.err)" } }
            $commitSha = $ctR.out.Trim()
            $stamp = [DateTime]::UtcNow.ToString("yyyyMMddHHmmss") + "_" + [guid]::NewGuid().ToString("N").Substring(0, 4)
            $refName = "refs/onyx-checkpoints/$stamp"
            $ur = Invoke-GitProcess -WorkDir $root -ArgsList @("update-ref", $refName, $commitSha)
            if (-not $ur.ok) { return @{ ok = $false; output = "Checkpoint update-ref failed: $($ur.err)" } }
            return @{ ok = $true; ref = "onyx-checkpoints/$stamp"; sha = $commitSha.Substring(0, 7); output = "Saved non-destructive git checkpoint: onyx-checkpoints/$stamp ($($commitSha.Substring(0,7))) — '$lbl'. Working tree and branch untouched." }
        } finally {
            if (Test-Path -LiteralPath $tmpIdx) { Remove-Item -LiteralPath $tmpIdx -Force -ErrorAction SilentlyContinue }
        }
    }
    elseif ($act -eq "restore") {
        $reqRef = ([string]$Ref).Trim()
        if (-not $reqRef -or $reqRef -notmatch '^(?:refs/)?onyx-checkpoints/[a-zA-Z0-9._-]+$') {
            return @{ ok = $false; validationError = $true; output = "Pass a valid Onyx checkpoint ref from git_checkpoint action='list' (e.g. onyx-checkpoints/20261229...)." }
        }
        $fullRef = if ($reqRef.StartsWith("refs/")) { $reqRef } else { "refs/$reqRef" }
        $chk = Invoke-GitProcess -WorkDir $root -ArgsList @("rev-parse", "--verify", $fullRef)
        if (-not $chk.ok) { return @{ ok = $false; output = "Checkpoint ref not found: $reqRef" } }
        # Save safety backup checkpoint first so restore is itself reversible
        [void](Invoke-GitCheckpointTool -Dir $root -Action "save" -Message "auto-backup before restore $reqRef")
        $co = Invoke-GitProcess -WorkDir $root -ArgsList @("checkout", $fullRef, "--", ".")
        if (-not $co.ok) { return @{ ok = $false; output = "Checkpoint restore failed: $($co.err)" } }
        return @{ ok = $true; output = "Restored working tree files from $reqRef (auto-backup checkpoint saved first). HEAD/branch unchanged." }
    }
    return @{ ok = $false; validationError = $true; output = "Invalid git_checkpoint action '$Action'. Use save | list | restore." }
}

# ==============================================================================
# OPTIONAL LIGHTWEIGHT MCP CLIENT (HTTP/SSE + LOCAL STDIO, ADMIN/LOCAL ONLY)
# ==============================================================================
function global:Stop-McpStdioSession {
    param($State, [string]$ServerId)
    if (-not $State -or -not $State.McpStdioSessions -or [string]::IsNullOrWhiteSpace($ServerId)) { return }
    $sess = $null
    $lk = if ($State.McpLock) { $State.McpLock } else { $State.SettingsLock }
    [System.Threading.Monitor]::Enter($lk)
    try {
        if ($State.McpStdioSessions.ContainsKey($ServerId)) {
            $sess = $State.McpStdioSessions[$ServerId]
            $State.McpStdioSessions.Remove($ServerId) | Out-Null
        }
    } finally { [System.Threading.Monitor]::Exit($lk) }
    if ($sess) {
        try { if ($sess.Stdin) { $sess.Stdin.Close() } } catch {}
        try { if ($sess.JobObject) { $sess.JobObject.TerminateAndDispose() } } catch {}
        try { if ($sess.Process -and (-not $sess.Process.HasExited)) { Stop-ProcessTree -Process $sess.Process } } catch {}
        try { if ($sess.Process) { $sess.Process.Dispose() } } catch {}
    }
}

function global:Get-McpServersConfig {
    param($State, [bool]$MaskSecrets = $false)
    if (-not $State -or -not $State.McpConfigFile) { return @() }
    $lk = if ($State.McpLock) { $State.McpLock } else { $State.SettingsLock }
    [System.Threading.Monitor]::Enter($lk)
    try {
        if (-not (Test-Path -LiteralPath $State.McpConfigFile -PathType Leaf)) { return @() }
        $raw = ([System.IO.File]::ReadAllText($State.McpConfigFile, [System.Text.Encoding]::UTF8) -replace "^\uFEFF", "").Trim()
        if (-not $raw -or -not $raw.StartsWith("[")) { return @() }
        $parsed = ConvertFrom-JsonLarge -JsonText $raw
        $out = @()
        foreach ($item in @($parsed)) {
            if (-not ($item -is [System.Collections.IDictionary])) { continue }
            $transport = if ($item["transport"] -eq "stdio") { "stdio" } else { "http" }
            $url = ([string]$item["url"]).Trim()
            $command = ([string]$item["command"]).Trim()
            if ($transport -eq "http" -and (-not $url)) { continue }
            if ($transport -eq "stdio" -and (-not $command)) { continue }
            $argsList = @()
            if ($item["args"]) {
                foreach ($a in @($item["args"])) {
                    $as = [string]$a
                    if ($as -ne "") { $argsList += $as }
                }
            }
            $hdrs = @{}
            if ($item["headers"] -is [System.Collections.IDictionary]) {
                foreach ($hk in $item["headers"].Keys) {
                    $hv = [string]$item["headers"][$hk]
                    $hdrs[[string]$hk] = if ($MaskSecrets -and $hv) { "••••••" } else { $hv }
                }
            }
            $envs = @{}
            if ($item["env"] -is [System.Collections.IDictionary]) {
                foreach ($ek in $item["env"].Keys) {
                    $ev = [string]$item["env"][$ek]
                    $envs[[string]$ek] = if ($MaskSecrets -and $ev) { "••••••" } else { $ev }
                }
            }
            $out += @{
                id = $(if ($item["id"]) { [string]$item["id"] } else { "mcp_" + [guid]::NewGuid().ToString("N").Substring(0, 8) })
                name = $(if ($item["name"]) { ([string]$item["name"]).Trim() } else { "server" })
                transport = $transport
                url = $url
                command = $command
                args = $argsList
                enabled = $(if ($null -ne $item["enabled"]) { [bool]$item["enabled"] } else { $true })
                headers = $hdrs
                env = $envs
            }
        }
        return @($out)
    } catch { return @() } finally { [System.Threading.Monitor]::Exit($lk) }
}

function global:Save-McpServersConfig {
    param($State, [array]$Servers)
    if (-not $State -or -not $State.McpConfigFile) { return @{ ok = $false; error = "MCP config unavailable." } }
    $existing = @(Get-McpServersConfig -State $State -MaskSecrets $false)
    $byId = @{}; foreach ($ex in $existing) { $byId[$ex.id] = $ex }
    $clean = @()
    $keptIds = New-Object 'System.Collections.Generic.HashSet[string]'
    foreach ($srv in @($Servers)) {
        if ($null -eq $srv) { continue }
        $transport = if ([string]$srv["transport"] -eq "stdio") { "stdio" } else { "http" }
        $url = ([string]$srv["url"]).Trim()
        $command = ([string]$srv["command"]).Trim()
        if ($transport -eq "http") {
            if (-not $url -or ($url -notmatch '^https?://')) {
                return @{ ok = $false; error = "Invalid MCP URL (must start with http:// or https://): $url" }
            }
            $uObj = $null
            if (-not ([System.Uri]::TryCreate($url, [System.UriKind]::Absolute, [ref]$uObj) -and ($uObj.Scheme -in @("http", "https")))) {
                return @{ ok = $false; error = "Malformed MCP URL: $url" }
            }
            $command = ""
        } else {
            if (-not $command -or ($command -match '[\r\n\0]')) {
                return @{ ok = $false; error = "Invalid stdio MCP command." }
            }
            $url = ""
        }
        $argsList = @()
        if ($srv["args"]) {
            foreach ($a in @($srv["args"])) {
                $as = [string]$a
                if ($as -match '[\r\n\0]') { return @{ ok = $false; error = "Invalid control char in stdio MCP arg." } }
                if ($as -ne "") { $argsList += $as }
            }
        }
        $id = if ($srv["id"]) { ([string]$srv["id"] -replace '[^a-zA-Z0-9_-]', '') } else { "mcp_" + [guid]::NewGuid().ToString("N").Substring(0, 8) }
        [void]$keptIds.Add($id)
        $name = (([string]$srv["name"]) -replace '[^a-zA-Z0-9_-]', '_').Trim('_')
        if (-not $name) { $name = "mcp" }
        if ($name.Length -gt 20) { $name = $name.Substring(0, 20) }
        $hdrs = @{}
        $oldHdrs = if ($byId.ContainsKey($id) -and $byId[$id].headers) { $byId[$id].headers } else { @{} }
        if ($srv["headers"] -is [System.Collections.IDictionary]) {
            foreach ($hk in $srv["headers"].Keys) {
                $kName = ([string]$hk).Trim()
                if (-not $kName) { continue }
                $hv = [string]$srv["headers"][$hk]
                if ($hv -eq "••••••" -and $oldHdrs.ContainsKey($kName)) { $hdrs[$kName] = [string]$oldHdrs[$kName] }
                elseif ($hv) { $hdrs[$kName] = $hv }
            }
        }
        $envs = @{}
        $oldEnvs = if ($byId.ContainsKey($id) -and $byId[$id].env) { $byId[$id].env } else { @{} }
        if ($srv["env"] -is [System.Collections.IDictionary]) {
            foreach ($ek in $srv["env"].Keys) {
                $kName = ([string]$ek).Trim()
                if (-not $kName) { continue }
                $ev = [string]$srv["env"][$ek]
                if ($ev -eq "••••••" -and $oldEnvs.ContainsKey($kName)) { $envs[$kName] = [string]$oldEnvs[$kName] }
                elseif ($ev) { $envs[$kName] = $ev }
            }
        }
        $clean += @{
            id = $id; name = $name; transport = $transport
            url = $url; command = $command; args = $argsList
            enabled = $(if ($null -ne $srv["enabled"]) { [bool]$srv["enabled"] } else { $true })
            headers = $hdrs; env = $envs
        }
        if ($clean.Count -ge 12) { break }
    }
    # Stop any stdio sessions that were removed, disabled, or modified
    foreach ($ex in $existing) { Stop-McpStdioSession -State $State -ServerId $ex.id }
    $lk = if ($State.McpLock) { $State.McpLock } else { $State.SettingsLock }
    [System.Threading.Monitor]::Enter($lk)
    try {
        $json = if ($clean.Count -eq 0) { "[]" } else { ConvertTo-JsonLarge -InputObject $clean }
        $tmp = "$($State.McpConfigFile).tmp.$([guid]::NewGuid().ToString('N').Substring(0, 6))"
        [System.IO.File]::WriteAllText($tmp, $json, (New-Object System.Text.UTF8Encoding($false)))
        Move-Item -LiteralPath $tmp -Destination $State.McpConfigFile -Force
        if ($State.McpToolsCache) { $State.McpToolsCache.Clear() }
        return @{ ok = $true; count = $clean.Count }
    } catch { return @{ ok = $false; error = $_.Exception.Message } }
    finally { [System.Threading.Monitor]::Exit($lk) }
}

function global:Invoke-McpHttpJsonRpc {
    param([hashtable]$Server, [string]$Method, $Params = $null, [string]$SessionId = "", [int]$TimeoutMs = 15000, [bool]$IsNotification = $false)
    $url = [string]$Server.url
    if (-not $url -or $url -notmatch '^https?://') { return @{ ok = $false; error = "Invalid MCP URL." } }
    $bodyObj = if ($IsNotification) { @{ jsonrpc = "2.0"; method = $Method } }
               else { @{ jsonrpc = "2.0"; id = [guid]::NewGuid().ToString("N").Substring(0, 8); method = $Method } }
    if ($null -ne $Params) { $bodyObj.params = $Params }
    $pb = [System.Text.Encoding]::UTF8.GetBytes((ConvertTo-JsonLarge -InputObject $bodyObj))
    $req = $null; $resp = $null; $rdr = $null
    try {
        $req = [System.Net.HttpWebRequest]::Create($url)
        $req.Method = "POST"
        $req.ContentType = "application/json; charset=utf-8"
        $req.Accept = "application/json, text/event-stream"
        $req.Timeout = $TimeoutMs; $req.ReadWriteTimeout = $TimeoutMs
        if ($SessionId) { $req.Headers["Mcp-Session-Id"] = $SessionId }
        if ($Server.headers -is [System.Collections.IDictionary]) {
            foreach ($hk in $Server.headers.Keys) {
                $kn = [string]$hk; $kv = [string]$Server.headers[$hk]
                if ($kn -and $kv -and $kn -notin @("Host", "Content-Length", "Content-Type", "Accept")) {
                    $req.Headers[$kn] = $kv
                }
            }
        }
        $rs = $req.GetRequestStream(); $rs.Write($pb, 0, $pb.Length); $rs.Close()
        $resp = $req.GetResponse()
        $newSid = try { [string]$resp.Headers["Mcp-Session-Id"] } catch { "" }
        if ($IsNotification) { return @{ ok = $true; sessionId = $newSid } }
        $rdr = New-Object System.IO.StreamReader($resp.GetResponseStream(), [System.Text.Encoding]::UTF8)
        $raw = if ('OnyxBoundedStreamReader' -as [type]) { [OnyxBoundedStreamReader]::ReadAsync($rdr, 524288).Result } else { $rdr.ReadToEnd() }
        $ct = ([string]$resp.ContentType).ToLowerInvariant()
        $jsonText = $raw.Trim()
        if ($ct -match 'text/event-stream' -or $jsonText.StartsWith("event:") -or $jsonText.StartsWith("data:")) {
            $dataLines = @($jsonText.Split("`n") | Where-Object { $_ -match '^\s*data:\s*(\{.*\})\s*$' } | ForEach-Object { $Matches[1] })
            if ($dataLines.Count -gt 0) { $jsonText = $dataLines[$dataLines.Count - 1] }
        }
        if (-not $jsonText) { return @{ ok = $false; error = "Empty response from MCP server."; sessionId = $newSid } }
        $parsed = ConvertFrom-JsonLarge -JsonText $jsonText
        if ($parsed["error"]) {
            $eMsg = if ($parsed["error"] -is [System.Collections.IDictionary]) { [string]$parsed["error"]["message"] } else { [string]$parsed["error"] }
            return @{ ok = $false; error = "MCP error: $eMsg"; sessionId = $newSid }
        }
        return @{ ok = $true; result = $parsed["result"]; sessionId = $newSid }
    } catch {
        $ei = Get-WebExceptionDetails -Exception $_.Exception
        return @{ ok = $false; error = $ei.Message }
    } finally {
        if ($rdr) { try { $rdr.Close() } catch {} }
        if ($resp) { try { $resp.Close() } catch {} }
        if ($req) { try { $req.Abort() } catch {} }
    }
}

function global:Start-McpStdioSession {
    param($State, [hashtable]$Server, [int]$InitTimeoutMs = 10000)
    $cmdRaw = ([string]$Server.command).Trim()
    if (-not $cmdRaw) { return @{ ok = $false; error = "Missing stdio command." } }
    $resolved = $cmdRaw
    $gc = Get-Command $cmdRaw -ErrorAction SilentlyContinue
    if ($gc -and $gc.Source) { $resolved = [string]$gc.Source }
    $argsArr = @(); if ($Server.args) { $argsArr = @($Server.args | ForEach-Object { [string]$_ }) }
    $ext = [System.IO.Path]::GetExtension($resolved).ToLowerInvariant()
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    if ($ext -in @(".cmd", ".bat")) {
        $inner = Quote-WinArg $resolved
        if ($argsArr.Count -gt 0) { $inner += " " + (($argsArr | ForEach-Object { Quote-WinArg $_ }) -join ' ') }
        $psi.FileName = "cmd.exe"
        $psi.Arguments = "/d /s /c `"$inner`""
    } else {
        $psi.FileName = $resolved
        $psi.Arguments = (($argsArr | ForEach-Object { Quote-WinArg $_ }) -join ' ')
    }
    $psi.RedirectStandardInput = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.StandardOutputEncoding = [System.Text.Encoding]::UTF8
    $psi.StandardErrorEncoding = [System.Text.Encoding]::UTF8
    if ($Server.env -is [System.Collections.IDictionary]) {
        foreach ($ek in $Server.env.Keys) {
            $kn = ([string]$ek).Trim(); $kv = [string]$Server.env[$ek]
            if ($kn) { $psi.EnvironmentVariables[$kn] = $kv }
        }
    }
    $proc = $null; $jobObj = $null
    try {
        $proc = [System.Diagnostics.Process]::Start($psi)
        if ('OnyxWinJobObject' -as [type]) {
            $jobObj = [OnyxWinJobObject]::new([uint64]0)
            [void]$jobObj.AssignProcess($proc)
        }
        $stdinWriter = New-Object System.IO.StreamWriter($proc.StandardInput.BaseStream, (New-Object System.Text.UTF8Encoding($false)))
        $stdinWriter.AutoFlush = $true
        $errTask = if ('OnyxBoundedStreamReader' -as [type]) { [OnyxBoundedStreamReader]::ReadAsync($proc.StandardError, 65536) } else { $proc.StandardError.ReadToEndAsync() }
        $sess = [hashtable]::Synchronized(@{
            ServerId = [string]$Server.id; Process = $proc; JobObject = $jobObj
            Stdin = $stdinWriter; Stdout = $proc.StandardOutput; ErrTask = $errTask
            Lock = [object]::new(); NextId = 1; PendingLineTask = $null
        })
        $init = Invoke-McpStdioJsonRpc -Session $sess -Method "initialize" -Params @{
            protocolVersion = "2024-11-05"
            capabilities = @{}
            clientInfo = @{ name = "onyx"; version = "1.8.1" }
        } -TimeoutMs $InitTimeoutMs
        if (-not $init.ok) {
            try { $stdinWriter.Close() } catch {}
            try { if ($jobObj) { $jobObj.TerminateAndDispose() } } catch {}
            try { Stop-ProcessTree -Process $proc } catch {}
            try { $proc.Dispose() } catch {}
            return @{ ok = $false; error = $init.error }
        }
        [void](Invoke-McpStdioJsonRpc -Session $sess -Method "notifications/initialized" -TimeoutMs 2000 -IsNotification $true)
        return @{ ok = $true; session = $sess }
    } catch {
        if ($jobObj) { try { $jobObj.TerminateAndDispose() } catch {} }
        if ($proc) { try { Stop-ProcessTree -Process $proc; $proc.Dispose() } catch {} }
        return @{ ok = $false; error = "Failed to launch stdio MCP '$cmdRaw': $($_.Exception.Message)" }
    }
}

function global:Invoke-McpStdioJsonRpc {
    param([hashtable]$Session, [string]$Method, $Params = $null, [int]$TimeoutMs = 15000, [bool]$IsNotification = $false)
    if (-not $Session -or -not $Session.Process -or $Session.Process.HasExited) {
        return @{ ok = $false; error = "stdio MCP process is not running." }
    }
    [System.Threading.Monitor]::Enter($Session.Lock)
    try {
        $reqId = if ($IsNotification) { $null } else { [int]$Session.NextId; $Session.NextId = ([int]$Session.NextId + 1) }
        $msgObj = if ($IsNotification) { @{ jsonrpc = "2.0"; method = $Method } }
                  else { @{ jsonrpc = "2.0"; id = $reqId; method = $Method } }
        if ($null -ne $Params) { $msgObj.params = $Params }
        $lineOut = ConvertTo-JsonLarge -InputObject $msgObj
        $Session.Stdin.WriteLine($lineOut)
        if ($IsNotification) { return @{ ok = $true } }

        $deadline = [DateTime]::UtcNow.AddMilliseconds($TimeoutMs)
        while ([DateTime]::UtcNow -lt $deadline) {
            if (-not $Session.PendingLineTask) {
                $Session.PendingLineTask = $Session.Stdout.ReadLineAsync()
            }
            $remMs = [int][Math]::Max(50, [Math]::Min(500, ($deadline - [DateTime]::UtcNow).TotalMilliseconds))
            if (-not $Session.PendingLineTask.Wait($remMs)) {
                if ($Session.Process.HasExited) { break }
                continue
            }
            $ln = $Session.PendingLineTask.Result
            $Session.PendingLineTask = $null
            if ($null -eq $ln) { break }
            if ([string]::IsNullOrWhiteSpace($ln)) { continue }
            $parsed = $null
            try { $parsed = ConvertFrom-JsonLarge -JsonText $ln } catch { continue }
            if (-not ($parsed -is [System.Collections.IDictionary])) { continue }
            if ($null -eq $parsed["id"]) { continue }
            if ([string]$parsed["id"] -ne [string]$reqId) { continue }
            if ($parsed["error"]) {
                $eMsg = if ($parsed["error"] -is [System.Collections.IDictionary]) { [string]$parsed["error"]["message"] } else { [string]$parsed["error"] }
                return @{ ok = $false; error = "MCP error: $eMsg" }
            }
            return @{ ok = $true; result = $parsed["result"] }
        }
        $errHint = if ($Session.ErrTask -and $Session.ErrTask.IsCompleted -and $Session.ErrTask.Result) {
            $et = $Session.ErrTask.Result.Trim(); if ($et.Length -gt 240) { $et = $et.Substring(0, 240) }; " ($et)"
        } else { "" }
        return @{ ok = $false; error = "stdio MCP timeout/EOF waiting for '$Method'$errHint" }
    } catch {
        return @{ ok = $false; error = "stdio MCP error: $($_.Exception.Message)" }
    } finally { [System.Threading.Monitor]::Exit($Session.Lock) }
}

function global:Get-OrStartMcpStdioSession {
    param($State, [hashtable]$Server, [int]$InitTimeoutMs = 10000)
    $isTemp = ($Server.id -eq "test")
    if (-not $isTemp -and $State -and $State.McpStdioSessions) {
        $lk = if ($State.McpLock) { $State.McpLock } else { $State.SettingsLock }
        [System.Threading.Monitor]::Enter($lk)
        try {
            if ($State.McpStdioSessions.ContainsKey($Server.id)) {
                $cand = $State.McpStdioSessions[$Server.id]
                if ($cand -and $cand.Process -and (-not $cand.Process.HasExited)) {
                    return @{ ok = $true; session = $cand; reused = $true }
                }
                $State.McpStdioSessions.Remove($Server.id) | Out-Null
            }
        } finally { [System.Threading.Monitor]::Exit($lk) }
    }
    $started = Start-McpStdioSession -State $State -Server $Server -InitTimeoutMs $InitTimeoutMs
    if (-not $started.ok) { return $started }
    if (-not $isTemp -and $State -and $State.McpStdioSessions) {
        $lk = if ($State.McpLock) { $State.McpLock } else { $State.SettingsLock }
        [System.Threading.Monitor]::Enter($lk)
        try { $State.McpStdioSessions[$Server.id] = $started.session }
        finally { [System.Threading.Monitor]::Exit($lk) }
    }
    return @{ ok = $true; session = $started.session; reused = $false }
}

function global:Get-McpServerSessionAndTools {
    param($State, [hashtable]$Server, [int]$TimeoutMs = 10000)
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    if ($Server.transport -eq "stdio") {
        $gs = Get-OrStartMcpStdioSession -State $State -Server $Server -InitTimeoutMs $TimeoutMs
        if (-not $gs.ok) { return @{ ok = $false; error = $gs.error; ms = $sw.ElapsedMilliseconds; tools = @() } }
        $sess = $gs.session
        try {
            $list = Invoke-McpStdioJsonRpc -Session $sess -Method "tools/list" -Params @{} -TimeoutMs $TimeoutMs
            if (-not $list.ok) { return @{ ok = $false; error = $list.error; ms = $sw.ElapsedMilliseconds; tools = @() } }
            $rawTools = if ($list.result -is [System.Collections.IDictionary] -and $list.result["tools"]) { @($list.result["tools"]) } else { @() }
            return @{ ok = $true; sessionId = "stdio"; ms = $sw.ElapsedMilliseconds; tools = $rawTools }
        } finally {
            if ($Server.id -eq "test") {
                try { $sess.Stdin.Close() } catch {}
                try { if ($sess.JobObject) { $sess.JobObject.TerminateAndDispose() } } catch {}
                try { if ($sess.Process -and (-not $sess.Process.HasExited)) { Stop-ProcessTree -Process $sess.Process }; $sess.Process.Dispose() } catch {}
            }
        }
    }
    $init = Invoke-McpHttpJsonRpc -Server $Server -Method "initialize" -Params @{
        protocolVersion = "2024-11-05"
        capabilities = @{}
        clientInfo = @{ name = "onyx"; version = "1.8.1" }
    } -TimeoutMs $TimeoutMs
    if (-not $init.ok) { return @{ ok = $false; error = $init.error; ms = $sw.ElapsedMilliseconds; tools = @() } }
    $sid = [string]$init.sessionId
    [void](Invoke-McpHttpJsonRpc -Server $Server -Method "notifications/initialized" -SessionId $sid -TimeoutMs 3000 -IsNotification $true)
    $list = Invoke-McpHttpJsonRpc -Server $Server -Method "tools/list" -Params @{} -SessionId $sid -TimeoutMs $TimeoutMs
    if (-not $list.ok) { return @{ ok = $false; error = $list.error; ms = $sw.ElapsedMilliseconds; tools = @(); sessionId = $sid } }
    $rawTools = if ($list.result -is [System.Collections.IDictionary] -and $list.result["tools"]) { @($list.result["tools"]) } else { @() }
    return @{ ok = $true; sessionId = $sid; ms = $sw.ElapsedMilliseconds; tools = $rawTools }
}

function global:Get-McpActiveToolMap {
    param($State, [bool]$ForceRefresh = $false)
    $servers = @(Get-McpServersConfig -State $State -MaskSecrets $false | Where-Object { $_.enabled })
    $map = @{}
    $schemas = @()
    if ($servers.Count -eq 0) { return @{ Map = $map; Schemas = $schemas; Notices = @() } }
    $notices = @()
    foreach ($srv in $servers) {
        $ck = $srv.id
        $cached = if ((-not $ForceRefresh) -and $State.McpToolsCache -and $State.McpToolsCache.ContainsKey($ck)) { $State.McpToolsCache[$ck] } else { $null }
        $ttlSec = if ($cached -and $cached.ok) { 60 } else { 20 }
        if ($cached -and ([DateTime]::UtcNow - $cached.at).TotalSeconds -lt $ttlSec) {
            $res = $cached.res
        } else {
            $res = Get-McpServerSessionAndTools -State $State -Server $srv -TimeoutMs 8000
            if ($State.McpToolsCache) { $State.McpToolsCache[$ck] = @{ ok = $res.ok; res = $res; at = [DateTime]::UtcNow } }
        }
        if (-not $res.ok) {
            $notices += "MCP '$($srv.name)' offline/skipped: $($res.error)"
            continue
        }
        $safeSrv = (($srv.name -replace '[^a-zA-Z0-9_]', '_').ToLowerInvariant()).Trim('_')
        if (-not $safeSrv) { $safeSrv = "srv" }
        foreach ($tl in @($res.tools)) {
            if (-not ($tl -is [System.Collections.IDictionary]) -or -not $tl["name"]) { continue }
            $rName = [string]$tl["name"]
            $safeTool = ($rName -replace '[^a-zA-Z0-9_]', '_').Trim('_')
            $prefixed = "mcp_${safeSrv}_${safeTool}"
            if ($prefixed.Length -gt 64) { $prefixed = $prefixed.Substring(0, 64) }
            $inSchema = if ($tl["inputSchema"] -is [System.Collections.IDictionary]) { $tl["inputSchema"] } else { @{ type = "object"; properties = @{} } }
            $desc = "[MCP: $($srv.name)] " + $(if ($tl["description"]) { [string]$tl["description"] } else { $rName })
            $map[$prefixed] = @{ Server = $srv; SessionId = [string]$res.sessionId; RemoteName = $rName }
            $schemas += @{ type = "function"; function = @{ name = $prefixed; description = $desc; parameters = $inSchema } }
        }
    }
    return @{ Map = $map; Schemas = $schemas; Notices = $notices }
}

function global:Invoke-McpCallTool {
    param($State, [hashtable]$Entry, $Payload)
    $cleanArgs = @{}
    if ($Payload -is [System.Collections.IDictionary]) {
        foreach ($k in $Payload.Keys) {
            if ($k -eq "_arg_action") { $cleanArgs["action"] = $Payload[$k] }
            elseif ($k -notin @("action", "pin", "agentMode", "chatId", "_call_id")) { $cleanArgs[[string]$k] = $Payload[$k] }
        }
    } elseif ($Payload) {
        foreach ($pr in $Payload.PSObject.Properties) {
            if ($pr.Name -eq "_arg_action") { $cleanArgs["action"] = $pr.Value }
            elseif ($pr.Name -notin @("action", "pin", "agentMode", "chatId", "_call_id")) { $cleanArgs[$pr.Name] = $pr.Value }
        }
    }
    $callRes = if ($Entry.Server.transport -eq "stdio") {
        $gs = Get-OrStartMcpStdioSession -State $State -Server $Entry.Server -InitTimeoutMs 10000
        if (-not $gs.ok) { $gs } else {
            Invoke-McpStdioJsonRpc -Session $gs.session -Method "tools/call" -Params @{ name = $Entry.RemoteName; arguments = $cleanArgs } -TimeoutMs 20000
        }
    } else {
        Invoke-McpHttpJsonRpc -Server $Entry.Server -Method "tools/call" -Params @{ name = $Entry.RemoteName; arguments = $cleanArgs } -SessionId $Entry.SessionId -TimeoutMs 20000
    }
    if (-not $callRes.ok) {
        return @{ ok = $false; output = "MCP call '$($Entry.RemoteName)' failed: $($callRes.error)" }
    }
    $rObj = $callRes.result
    $isErr = $false; $txtParts = @()
    if ($rObj -is [System.Collections.IDictionary]) {
        if ($rObj["isError"]) { $isErr = [bool]$rObj["isError"] }
        if ($rObj["content"]) {
            foreach ($ci in @($rObj["content"])) {
                if ($ci -is [System.Collections.IDictionary]) {
                    if ($ci["text"]) { $txtParts += [string]$ci["text"] }
                    elseif ($ci["type"]) { $txtParts += "[$($ci["type"])]" }
                } else { $txtParts += [string]$ci }
            }
        }
    }
    $outStr = if ($txtParts.Count -gt 0) { $txtParts -join "`n" } else { ConvertTo-JsonLarge -InputObject $rObj }
    return @{ ok = (-not $isErr); output = $outStr }
}

# ==============================================================================
# LIGHTWEIGHT LOCAL RAG / DOC SEARCH (OLLAMA EMBEDDINGS + BM25 FALLBACK)
# ==============================================================================
function global:Get-OllamaEmbeddingModel {
    param([string]$Preferred = "", $State = $null)
    if ($Preferred) { return $Preferred.Trim() }
    if ($State -and $State.OllamaDownUntilUtc) {
        try { if ([DateTime]::UtcNow -lt [DateTime]$State.OllamaDownUntilUtc) { return "" } } catch {}
    }
    try {
        $olBaseE = if (Get-Command Get-OllamaBaseUrl -ErrorAction SilentlyContinue) { Get-OllamaBaseUrl -State $State } else { "http://127.0.0.1:11434" }
        $req = [System.Net.HttpWebRequest]::Create("$olBaseE/api/tags")
        $req.Timeout = 1000; $req.ReadWriteTimeout = 1000
        $resp = $req.GetResponse()
        $rdr = New-Object System.IO.StreamReader($resp.GetResponseStream(), [System.Text.Encoding]::UTF8)
        try {
            $raw = $rdr.ReadToEnd()
            $j = ConvertFrom-JsonLarge -JsonText $raw
            $names = @($j["models"] | ForEach-Object { [string]$_["name"] } | Where-Object { $_ })
            foreach ($pref in @("nomic-embed-text", "mxbai-embed-large", "bge-m3", "embeddinggemma", "snowflake-arctic-embed", "qwen3-embedding", "all-minilm")) {
                $hit = $names | Where-Object { $_ -match ('^' + [regex]::Escape($pref) + '(?::|$)') } | Select-Object -First 1
                if ($hit) { return [string]$hit }
            }
            $any = $names | Where-Object { $_ -match 'embed|bge-|e5-' } | Select-Object -First 1
            if ($any) { return [string]$any }
        } finally { $rdr.Close(); $resp.Close() }
    } catch {}
    return ""
}

function global:Invoke-OllamaEmbedBatch {
    param([string]$ModelName, [string[]]$Inputs, [int]$TimeoutMs = 20000, $State = $null)
    if (-not $ModelName -or -not $Inputs -or $Inputs.Count -eq 0) { return $null }
    $pb = [System.Text.Encoding]::UTF8.GetBytes((ConvertTo-JsonLarge -InputObject @{ model = $ModelName; input = @($Inputs) }))
    $req = $null; $resp = $null; $rdr = $null
    try {
        $olBaseEB = if (Get-Command Get-OllamaBaseUrl -ErrorAction SilentlyContinue) { Get-OllamaBaseUrl -State $State } else { "http://127.0.0.1:11434" }
        $req = [System.Net.HttpWebRequest]::Create("$olBaseEB/api/embed")
        $req.Method = "POST"; $req.ContentType = "application/json; charset=utf-8"
        $req.Timeout = $TimeoutMs; $req.ReadWriteTimeout = $TimeoutMs
        $rs = $req.GetRequestStream(); $rs.Write($pb, 0, $pb.Length); $rs.Close()
        $resp = $req.GetResponse()
        $rdr = New-Object System.IO.StreamReader($resp.GetResponseStream(), [System.Text.Encoding]::UTF8)
        $raw = $rdr.ReadToEnd()
        $parsed = ConvertFrom-JsonLarge -JsonText $raw
        if ($parsed -and $parsed["embeddings"]) {
            return @($parsed["embeddings"])
        }
    } catch { return $null }
    finally {
        if ($rdr) { try { $rdr.Close() } catch {} }
        if ($resp) { try { $resp.Close() } catch {} }
        if ($req) { try { $req.Abort() } catch {} }
    }
    return $null
}

function global:Get-RagIndexFilePath {
    param($State, [string]$FolderPath)
    if (-not $State -or -not $State.RagIndexDir -or [string]::IsNullOrWhiteSpace($FolderPath)) { return "" }
    $norm = [System.IO.Path]::GetFullPath($FolderPath).TrimEnd('\', '/').ToLowerInvariant()
    $hash = (Get-Sha256Hex -Text $norm).Substring(0, 16)
    return (Join-Path $State.RagIndexDir "$hash.json")
}

function global:Get-RagLexicalTokens {
    param([string]$Text)
    if ([string]::IsNullOrWhiteSpace($Text)) { return @() }
    $stop = New-Object 'System.Collections.Generic.HashSet[string]'
    foreach ($sw in @("the","and","for","that","this","with","from","are","was","were","will","have","has","not","but","you","your","can","into","about","what","when","where","how","which","para","com","que","uma","por","dos","das","não","nao","como","mais")) { [void]$stop.Add($sw) }
    $toks = New-Object System.Collections.Generic.List[string]
    foreach ($m in [regex]::Matches($Text.ToLowerInvariant(), '[\p{L}0-9_]{2,}')) {
        $v = $m.Value
        if ($v.Length -le 40 -and (-not $stop.Contains($v))) { $toks.Add($v) }
    }
    return @($toks.ToArray())
}

function global:Split-TextIntoRagChunks {
    param([string]$Text, [int]$ChunkChars = 1000, [int]$OverlapLines = 3)
    $norm = ($Text -replace "`r`n", "`n" -replace "`r", "`n")
    $lines = $norm.Split("`n")
    $chunks = @()
    $i = 0
    while ($i -lt $lines.Length -and $chunks.Count -lt 80) {
        $startIdx = $i
        $sb = New-Object System.Text.StringBuilder
        while ($i -lt $lines.Length) {
            $ln = $lines[$i]
            if ($sb.Length -gt 0 -and ($sb.Length + $ln.Length + 1) -gt $ChunkChars) { break }
            if ($sb.Length -gt 0) { [void]$sb.Append("`n") }
            [void]$sb.Append($ln)
            $i++
        }
        $txt = $sb.ToString().Trim()
        if ($txt.Length -ge 12) {
            if ($txt.Length -gt ($ChunkChars + 400)) { $txt = $txt.Substring(0, $ChunkChars + 400) }
            $chunks += @{ startLine = ($startIdx + 1); endLine = $i; text = $txt }
        }
        if ($i -ge $lines.Length) { break }
        $nextI = [Math]::Max($startIdx + 1, $i - $OverlapLines)
        $i = $nextI
    }
    return @($chunks)
}

function global:Get-RagVectorCosine {
    param([array]$A, [array]$B)
    if (-not $A -or -not $B -or $A.Count -eq 0 -or $A.Count -ne $B.Count) { return 0.0 }
    [double]$dot = 0.0; [double]$na = 0.0; [double]$nb = 0.0
    for ($i = 0; $i -lt $A.Count; $i++) {
        [double]$va = $A[$i]; [double]$vb = $B[$i]
        $dot += ($va * $vb); $na += ($va * $va); $nb += ($vb * $vb)
    }
    if ($na -le 0 -or $nb -le 0) { return 0.0 }
    return ($dot / ([Math]::Sqrt($na) * [Math]::Sqrt($nb)))
}

function global:Get-RagIndexStatus {
    param($State, [string]$FolderPath)
    $embedModel = Get-OllamaEmbeddingModel -State $State
    if ([string]::IsNullOrWhiteSpace($FolderPath) -or -not (Test-Path -LiteralPath $FolderPath -PathType Container)) {
        return @{ ok = $true; indexed = $false; mode = "none"; files = 0; chunks = 0; embedModel = $embedModel; path = $FolderPath }
    }
    $norm = [System.IO.Path]::GetFullPath($FolderPath).TrimEnd('\', '/')
    $idxPath = Get-RagIndexFilePath -State $State -FolderPath $norm
    if (-not $idxPath -or -not (Test-Path -LiteralPath $idxPath -PathType Leaf)) {
        return @{ ok = $true; indexed = $false; mode = "none"; files = 0; chunks = 0; embedModel = $embedModel; path = $norm }
    }
    try {
        $j = ConvertFrom-JsonLarge -JsonText ([System.IO.File]::ReadAllText($idxPath, [System.Text.Encoding]::UTF8))
        return @{
            ok = $true; indexed = $true; path = [string]$j["root"]
            mode = [string]$j["mode"]; files = [int]$j["fileCount"]; chunks = @($j["chunks"]).Count
            embedModel = $(if ($j["embedModel"]) { [string]$j["embedModel"] } else { $embedModel })
            indexedEmbedModel = [string]$j["embedModel"]
            updatedUtc = [string]$j["updatedUtc"]
        }
    } catch {
        return @{ ok = $true; indexed = $false; mode = "none"; files = 0; chunks = 0; embedModel = $embedModel; path = $norm }
    }
}

function global:Remove-RagIndexForPath {
    param($State, [string]$FolderPath)
    if ([string]::IsNullOrWhiteSpace($FolderPath)) { return @{ ok = $false; error = "Missing folder path." } }
    $idxPath = Get-RagIndexFilePath -State $State -FolderPath $FolderPath
    $lk = if ($State.RagLock) { $State.RagLock } else { $State.SettingsLock }
    [System.Threading.Monitor]::Enter($lk)
    try {
        if ($idxPath -and (Test-Path -LiteralPath $idxPath -PathType Leaf)) { Remove-Item -LiteralPath $idxPath -Force -ErrorAction SilentlyContinue }
        return @{ ok = $true }
    } finally { [System.Threading.Monitor]::Exit($lk) }
}

function global:Invoke-RagIndexDocs {
    param($State, [string]$FolderPath, [string]$PreferredModel = "", [bool]$Force = $false)
    if ([string]::IsNullOrWhiteSpace($FolderPath) -or -not (Test-Path -LiteralPath $FolderPath -PathType Container)) {
        return @{ ok = $false; output = "Folder not found for indexing: $FolderPath" }
    }
    if (-not $State -or -not $State.RagIndexDir) { return @{ ok = $false; output = "RAG index storage unavailable." } }
    $norm = [System.IO.Path]::GetFullPath($FolderPath).TrimEnd('\', '/')
    $idxPath = Get-RagIndexFilePath -State $State -FolderPath $norm
    $embedModel = Get-OllamaEmbeddingModel -Preferred $PreferredModel -State $State

    $skipDirs = '(?i)\\(\.git|node_modules|bin|obj|__pycache__|\.venv|venv|data|dist|build|target|\.next|vendor)(\\|$)'
    $officeExts = @(".pdf",".docx",".xlsx",".pptx")
    $textExts = @(".md",".txt",".ps1",".psm1",".py",".js",".mjs",".cjs",".ts",".tsx",".jsx",".cs",".go",".rs",".java",".c",".cpp",".h",".json",".yaml",".yml",".toml",".ini",".csv",".html",".htm",".css",".sql",".xml",".sh",".bat",".cmd") + $officeExts
    $files = @(Get-ChildItem -LiteralPath $norm -Recurse -File -ErrorAction SilentlyContinue |
        Where-Object {
            $exL = $_.Extension.ToLowerInvariant()
            $maxSz = if ($officeExts -contains $exL) { 15728640 } else { 524288 }
            $_.FullName -notmatch $skipDirs -and $_.Length -gt 0 -and $_.Length -le $maxSz -and ($textExts -contains $exL)
        } |
        Sort-Object LastWriteTimeUtc -Descending | Select-Object -First 200)

    # Load prior index for incremental SHA-256 reuse
    $prevHashes = @{}; $prevChunksByPath = @{}; $prevEmbed = ""
    if ((-not $Force) -and (Test-Path -LiteralPath $idxPath -PathType Leaf)) {
        try {
            $oldJ = ConvertFrom-JsonLarge -JsonText ([System.IO.File]::ReadAllText($idxPath, [System.Text.Encoding]::UTF8))
            $prevEmbed = [string]$oldJ["embedModel"]
            if ($oldJ["fileHashes"] -is [System.Collections.IDictionary]) {
                foreach ($fk in $oldJ["fileHashes"].Keys) { $prevHashes[[string]$fk] = [string]$oldJ["fileHashes"][$fk] }
            }
            if ($prevEmbed -eq $embedModel) {
                foreach ($oc in @($oldJ["chunks"])) {
                    $cp = [string]$oc["path"]
                    if (-not $prevChunksByPath.ContainsKey($cp)) { $prevChunksByPath[$cp] = New-Object System.Collections.ArrayList }
                    [void]$prevChunksByPath[$cp].Add($oc)
                }
            }
        } catch {}
    }

    $newHashes = @{}
    $allChunks = New-Object System.Collections.ArrayList
    $toEmbedIdx = New-Object System.Collections.Generic.List[int]
    $toEmbedTexts = New-Object System.Collections.Generic.List[string]
    $reusedFiles = 0; $newFiles = 0; $skippedBin = 0

    foreach ($f in $files) {
        if ($allChunks.Count -ge 2000) { break }
        $rel = $f.FullName.Substring($norm.Length).TrimStart('\', '/')
        try {
            $bytes = [System.IO.File]::ReadAllBytes($f.FullName)
            $fExtLow = $f.Extension.ToLowerInvariant()
            $isOfficeDoc = ($officeExts -contains $fExtLow)
            if (-not $isOfficeDoc) {
                $isBin = $false
                for ($bi = 0; $bi -lt [Math]::Min(512, $bytes.Length); $bi++) { if ($bytes[$bi] -eq 0) { $isBin = $true; break } }
                if ($isBin) { $skippedBin++; continue }
            }
            $sha = [System.Security.Cryptography.SHA256]::Create()
            try { $fHash = ([System.BitConverter]::ToString($sha.ComputeHash($bytes))).Replace("-", "").ToLowerInvariant().Substring(0, 16) } finally { $sha.Dispose() }
            $newHashes[$rel] = $fHash

            if ((-not $Force) -and $prevHashes.ContainsKey($rel) -and $prevHashes[$rel] -eq $fHash -and $prevChunksByPath.ContainsKey($rel) -and $prevEmbed -eq $embedModel) {
                foreach ($rc in $prevChunksByPath[$rel]) {
                    if ($allChunks.Count -ge 2000) { break }
                    [void]$allChunks.Add($rc)
                }
                $reusedFiles++
                continue
            }
            $txt = ""
            if ($isOfficeDoc -and (Get-Command Extract-DocumentText -ErrorAction SilentlyContinue)) {
                $extD = Extract-DocumentText -FileName $f.Name -Bytes $bytes
                if ($extD.ok -and $extD.text) { $txt = [string]$extD.text }
                else { $skippedBin++; continue }
            } else {
                $txt = [System.Text.Encoding]::UTF8.GetString($bytes) -replace "^\uFEFF", ""
            }
            $fChunks = @(Split-TextIntoRagChunks -Text $txt -ChunkChars 1000 -OverlapLines 3)
            foreach ($fc in $fChunks) {
                if ($allChunks.Count -ge 2000) { break }
                $idxPos = $allChunks.Count
                $rec = @{ path = $rel; startLine = [int]$fc.startLine; endLine = [int]$fc.endLine; text = [string]$fc.text }
                [void]$allChunks.Add($rec)
                if ($embedModel) {
                    $toEmbedIdx.Add($idxPos)
                    $toEmbedTexts.Add("$rel`n$($fc.text)")
                }
            }
            $newFiles++
        } catch {}
    }

    $usedMode = "lexical"
    $finalEmbedModel = ""
    if ($embedModel -and $allChunks.Count -gt 0) {
        $embedFailed = $false
        if ($toEmbedTexts.Count -gt 0) {
            for ($bi = 0; $bi -lt $toEmbedTexts.Count; $bi += 32) {
                $take = [Math]::Min(32, $toEmbedTexts.Count - $bi)
                $batch = @($toEmbedTexts.GetRange($bi, $take))
                $vecs = Invoke-OllamaEmbedBatch -ModelName $embedModel -Inputs $batch -TimeoutMs 25000 -State $State
                if (-not $vecs -or $vecs.Count -ne $take) { $embedFailed = $true; break }
                for ($vi = 0; $vi -lt $take; $vi++) {
                    $cIdx = $toEmbedIdx[$bi + $vi]
                    $allChunks[$cIdx]["vec"] = @($vecs[$vi] | ForEach-Object { [Math]::Round([double]$_, 5) })
                }
            }
        }
        $hasVec = ($allChunks[0].ContainsKey("vec") -and @($allChunks[0]["vec"]).Count -gt 0)
        if ((-not $embedFailed) -and $hasVec) {
            $usedMode = "hybrid"
            $finalEmbedModel = $embedModel
        }
    }

    $lk = if ($State.RagLock) { $State.RagLock } else { $State.SettingsLock }
    [System.Threading.Monitor]::Enter($lk)
    try {
        if (-not (Test-Path -LiteralPath $State.RagIndexDir)) { New-Item -ItemType Directory -Path $State.RagIndexDir -Force | Out-Null }
        $doc = @{
            root = $norm; mode = $usedMode; embedModel = $finalEmbedModel
            fileCount = $newHashes.Count; chunkCount = $allChunks.Count
            updatedUtc = [DateTime]::UtcNow.ToString("o")
            fileHashes = $newHashes; chunks = @($allChunks.ToArray())
        }
        $tmp = "$idxPath.tmp.$([guid]::NewGuid().ToString('N').Substring(0, 6))"
        [System.IO.File]::WriteAllText($tmp, (ConvertTo-JsonLarge -InputObject $doc), (New-Object System.Text.UTF8Encoding($false)))
        Move-Item -LiteralPath $tmp -Destination $idxPath -Force
    } finally { [System.Threading.Monitor]::Exit($lk) }

    $tip = if ($usedMode -eq "lexical") { " (BM25 lexical mode — install e.g. 'nomic-embed-text' in Ollama to auto-enable hybrid vector embeddings)" } else { " (embedding model: $finalEmbedModel)" }
    return @{
        ok = $true; mode = $usedMode; files = $newHashes.Count; chunks = $allChunks.Count; embedModel = $finalEmbedModel
        output = "Indexed '$norm': $($newHashes.Count) file(s) ($newFiles updated, $reusedFiles cached, $skippedBin binary skipped), $($allChunks.Count) chunk(s), mode=$usedMode$tip."
    }
}

function global:Invoke-RagSearchDocs {
    param($State, [string]$FolderPath, [string]$Query, [int]$TopK = 5)
    if ([string]::IsNullOrWhiteSpace($Query)) { return @{ ok = $false; validationError = $true; output = "Missing 'query' parameter." } }
    if ([string]::IsNullOrWhiteSpace($FolderPath) -or -not (Test-Path -LiteralPath $FolderPath -PathType Container)) {
        return @{ ok = $false; output = "Folder not found: $FolderPath" }
    }
    $norm = [System.IO.Path]::GetFullPath($FolderPath).TrimEnd('\', '/')
    $idxPath = Get-RagIndexFilePath -State $State -FolderPath $norm
    if (-not $idxPath -or -not (Test-Path -LiteralPath $idxPath -PathType Leaf)) {
        $auto = Invoke-RagIndexDocs -State $State -FolderPath $norm
        if (-not $auto.ok) { return $auto }
    }
    $doc = $null
    try { $doc = ConvertFrom-JsonLarge -JsonText ([System.IO.File]::ReadAllText($idxPath, [System.Text.Encoding]::UTF8)) } catch {}
    $chunks = if ($doc -and $doc["chunks"]) { @($doc["chunks"]) } else { @() }
    if ($chunks.Count -eq 0) { return @{ ok = $true; output = "search_docs '$Query' in '$norm': index is empty (no indexable text files found)." } }

    $qToks = @(Get-RagLexicalTokens -Text $Query)
    $qSet = New-Object 'System.Collections.Generic.HashSet[string]'
    foreach ($qt in $qToks) { [void]$qSet.Add($qt) }

    # Compute BM25 stats across chunks
    $N = $chunks.Count
    $df = @{}; $chunkToks = New-Object 'object[]' $N; $totalLen = 0.0
    for ($i = 0; $i -lt $N; $i++) {
        $toks = @(Get-RagLexicalTokens -Text ("$($chunks[$i]['path']) $($chunks[$i]['text'])"))
        $chunkToks[$i] = $toks
        $totalLen += $toks.Length
        $seen = New-Object 'System.Collections.Generic.HashSet[string]'
        foreach ($tk in $toks) {
            if ($qSet.Contains($tk) -and $seen.Add($tk)) {
                $df[$tk] = if ($df.ContainsKey($tk)) { $df[$tk] + 1 } else { 1 }
            }
        }
    }
    $avgLen = if ($N -gt 0 -and $totalLen -gt 0) { $totalLen / $N } else { 1.0 }

    # Optional vector query if index was built with embeddings
    $qVec = $null
    $useVec = ([string]$doc["mode"] -eq "hybrid" -and [string]$doc["embedModel"])
    if ($useVec) {
        $qvArr = Invoke-OllamaEmbedBatch -ModelName ([string]$doc["embedModel"]) -Inputs @($Query) -TimeoutMs 10000 -State $State
        if ($qvArr -and $qvArr.Count -ge 1) { $qVec = @($qvArr[0]) } else { $useVec = $false }
    }

    $scores = New-Object 'System.Collections.Generic.List[object]'
    [double]$k1 = 1.5; [double]$b = 0.75
    for ($i = 0; $i -lt $N; $i++) {
        $toks = $chunkToks[$i]
        $tf = @{}
        foreach ($tk in $toks) { if ($qSet.Contains($tk)) { $tf[$tk] = if ($tf.ContainsKey($tk)) { $tf[$tk] + 1 } else { 1 } } }
        [double]$bm25 = 0.0
        foreach ($qt in $qSet) {
            if (-not $tf.ContainsKey($qt)) { continue }
            $dfv = if ($df.ContainsKey($qt)) { $df[$qt] } else { 0 }
            $idf = [Math]::Log((($N - $dfv + 0.5) / ($dfv + 0.5)) + 1.0)
            $tfv = [double]$tf[$qt]
            $bm25 += $idf * (($tfv * ($k1 + 1.0)) / ($tfv + $k1 * (1.0 - $b + $b * ($toks.Length / $avgLen))))
        }
        [double]$cos = 0.0
        if ($useVec -and $chunks[$i]["vec"]) {
            $cos = [Math]::Max(0.0, (Get-RagVectorCosine -A $qVec -B @($chunks[$i]["vec"])))
        }
        [double]$final = if ($useVec) { ($cos * 0.68) + ([Math]::Min(1.0, $bm25 / 6.0) * 0.32) } else { $bm25 }
        if ($final -gt 0.01) {
            $scores.Add(@{ score = $final; bm25 = $bm25; cos = $cos; chunk = $chunks[$i] })
        }
    }
    $cap = [Math]::Max(1, [Math]::Min(10, $TopK))
    $top = @($scores | Sort-Object { $_.score } -Descending | Select-Object -First $cap)
    $modeLbl = if ($useVec) { "hybrid ($($doc['embedModel']))" } else { "lexical BM25" }
    if ($top.Count -eq 0) {
        return @{ ok = $true; mode = $modeLbl; output = "search_docs '$Query' [$modeLbl] -> 0 matching chunks in '$norm'." }
    }
    $outLines = @("search_docs '$Query' ($($top.Count) hit(s), $modeLbl):")
    foreach ($hit in $top) {
        $ch = $hit.chunk
        $snip = ([string]$ch["text"]).Trim()
        if ($snip.Length -gt 700) { $snip = $snip.Substring(0, 700) + "`n..." }
        $outLines += "`n--- $($ch['path']):$($ch['startLine'])-$($ch['endLine']) (score=$([Math]::Round($hit.score, 3))) ---`n$snip"
    }
    return @{ ok = $true; mode = $modeLbl; output = ($outLines -join "`n") }
}

function global:Get-DynamicAgentSystemPromptV2 {
    param($State, [string]$AgentMode = "confirm", [bool]$UseNativeTools = $true, [int]$Step = 1, [int]$MaxSteps = 150, [string]$WorkDirOverride = "", [bool]$LockToWorkDir = $false, [string]$ChatId = "default", [string[]]$ActiveToolNames = @())
    $hasValidOverride = ($WorkDirOverride -and (Test-Path -LiteralPath $WorkDirOverride -PathType Container))
    $workDir = if ($hasValidOverride) { [System.IO.Path]::GetFullPath($WorkDirOverride) }
               elseif ($State -and $State.RootDir) { $State.RootDir }
               else { [Environment]::GetFolderPath("Desktop") }
    $desktopDir = [Environment]::GetFolderPath("Desktop")
    $sys = Get-SystemHardwareProfile -State $State

    $installed = @("PowerShell 5.1")
    $missing = @()
    foreach ($tool in @(
        @{ Name = "Python"; Cmd = "python" }, @{ Name = "Node.js"; Cmd = "node" },
        @{ Name = "Git"; Cmd = "git" }, @{ Name = "ripgrep (rg)"; Cmd = "rg" }, @{ Name = "winget"; Cmd = "winget" },
        @{ Name = "Ollama"; Cmd = "ollama" }, @{ Name = "Tailscale"; Cmd = "tailscale" }
    )) {
        if (Get-Command $tool.Cmd -ErrorAction SilentlyContinue) { $installed += $tool.Name } else { $missing += $tool.Name }
    }
    $edgePath = @("${env:ProgramFiles(x86)}\Microsoft\Edge\Application\msedge.exe", "$env:ProgramFiles\Microsoft\Edge\Application\msedge.exe") | Where-Object { Test-Path $_ } | Select-Object -First 1
    $pdfHintLine = ""
    if ($edgePath) {
        $installed += "Edge Headless (export_pdf)"
        $pdfHintLine = "`n- PDF Export: call the export_pdf TOOL (NOT inside PowerShell!) for one-off HTML->PDF. If a .ps1 script itself must generate PDFs, use Edge headless with full paths/`$PSScriptRoot: `$uri = ([uri](Resolve-Path `$htmlPath).Path).AbsoluteUri; Start-Process -FilePath '$edgePath' -ArgumentList '--headless=new','--disable-gpu','--no-pdf-header-footer',('--print-to-pdf=' + `$pdfPath),`$uri -Wait (do NOT try wkhtmltopdf or Python fpdf)."
    }

    $skills = @(Get-AvailableSkillsList -State $State)
    $skillsLine = if ($skills.Count -gt 0) {
        "`n- On-demand skills (call load_skill): " + (($skills | ForEach-Object { "$($_.name)" }) -join ", ")
    } else { "" }
    $missingLine = if ($missing.Count -gt 0) { "`n- Not on PATH: $($missing -join ', ')" } else { "" }
    $lockLine = if ($hasValidOverride -and $LockToWorkDir) { "`n- Folder Lock: ENABLED — file write/edit/move/delete/export_pdf are strictly fenced inside '$workDir' (note: PowerShell itself runs on the host)." } else { "" }
    $nowStr = (Get-Date).ToString("yyyy-MM-dd HH:mm")
    $envBlock = @"
ENVIRONMENT:
- Current Time: $nowStr
- OS: $($sys.os) (PowerShell 5.1 / .NET Framework 4.8)
- Hardware: $($sys.cpu) ($($sys.cpuCores) threads), $($sys.ramGb) GB RAM, $($sys.shortLabel)
- Desktop: $desktopDir
- Working Directory: $workDir$lockLine
- Available Tools: $($installed -join ', ')$missingLine$pdfHintLine$skillsLine
"@

    $extraBlocks = New-Object System.Collections.Generic.List[string]
    if ($hasValidOverride) {
        $instr = Get-ProjectInstructionsBlock -WorkDir $workDir
        if ($instr) { $extraBlocks.Add($instr) }
        $repoMap = Get-CompactRepoMap -State $State -WorkDir $workDir
        if ($repoMap) { $extraBlocks.Add($repoMap) }
    }
    $notesTxt = Get-AgentNotesText -State $State -ChatId $ChatId
    if ($notesTxt) {
        $extraBlocks.Add("PINNED TASK SCRATCHPAD (survives compaction):`n$notesTxt")
    }
    if (Get-Command Get-MemoryPromptBlock -ErrorAction SilentlyContinue) {
        $memBlock = Get-MemoryPromptBlock -State $State -OwnerScope "local"
        if ($memBlock) { $extraBlocks.Add($memBlock) }
    }
    $extraText = if ($extraBlocks.Count -gt 0) { "`n`n" + ($extraBlocks -join "`n`n") } else { "" }

    $modeNorm = ($AgentMode -replace '\s+', '').ToLowerInvariant()
    $stateBlock = switch ($modeNorm) {
        "turbo" { "EXECUTION MODE: TURBO AUTONOMOUS. Tools execute immediately without confirmation. Chain calls until built and verified." }
        "plan"  { "EXECUTION MODE: PLAN (READ-ONLY). Mutating file edits and state-modifying shell commands are BLOCKED. Investigate thoroughly with read_file/grep_search/glob_files, build a clear actionable plan using update_plan, and present it for approval." }
        default { "EXECUTION MODE: CONFIRMATION. Read-only tools auto-run; mutating file edits and shell commands ask the user for approval." }
    }

    $budgetNote = if ($MaxSteps -le 0) {
        "`n<turn-budget>Step $Step (Unlimited mode: work methodically, verify your changes, and stop as soon as the task is complete).</turn-budget>"
    } else {
        $remaining = [Math]::Max(0, $MaxSteps - $Step + 1)
        $lowThresh = [Math]::Min(6, [Math]::Max(4, [int][Math]::Ceiling($MaxSteps * 0.15)))
        if ($remaining -le $lowThresh) {
            "`n<turn-budget>Step $Step/$MaxSteps ($remaining remaining). LOW BUDGET: stop exploring, batch final verification, and conclude clearly with observed results.</turn-budget>"
        } else {
            "`n<turn-budget>Step $Step/$MaxSteps ($remaining remaining).</turn-budget>"
        }
    }

    $formatNote = if (-not $UseNativeTools) {
        $actList = if ($ActiveToolNames -and $ActiveToolNames.Count -gt 0) { $ActiveToolNames -join ", " } else { "list_dir, glob_files, grep_search, read_file, write_file, patch_file, multi_edit, move_file, delete_file, run_powershell, update_plan, update_notes, web_search, fetch_webpage" }
        "`nFALLBACK FORMAT: Output ONLY <agent_tool>{`"action`": `"name`", ...}</agent_tool> with double-escaped \\\\ paths. Enabled actions: $actList."
    } else { "" }

    return "$($global:StrictAgentPromptV2)`n`n$envBlock$extraText`n`n$stateBlock$budgetNote$formatNote"
}

# ==============================================================================
# 4-TIER + RELATIVE-INDENT PATCH ENGINE & ATOMIC MULTI-EDIT
# ==============================================================================
function global:ConvertTo-AsciiNormalizedLine {
    param([string]$Line)
    if ($null -eq $Line) { return "" }
    $sb = New-Object System.Text.StringBuilder
    foreach ($ch in $Line.Trim().ToCharArray()) {
        $code = [int]$ch
        if ($code -in @(0x2010, 0x2011, 0x2012, 0x2013, 0x2014, 0x2015, 0x2212)) { [void]$sb.Append('-') }
        elseif ($code -in @(0x2018, 0x2019, 0x201A, 0x201B)) { [void]$sb.Append("'") }
        elseif ($code -in @(0x201C, 0x201D, 0x201E, 0x201F)) { [void]$sb.Append('"') }
        elseif ($code -in @(0x00A0, 0x2002, 0x2003, 0x2004, 0x2005, 0x2006, 0x2007, 0x2008, 0x2009, 0x200A, 0x202F, 0x205F, 0x3000)) { [void]$sb.Append(' ') }
        else { [void]$sb.Append($ch) }
    }
    return $sb.ToString()
}

function global:ConvertTo-RelativeIndentLines {
    param([string[]]$Lines)
    $out = New-Object string[] $Lines.Length
    $prevIndent = 0
    for ($i = 0; $i -lt $Lines.Length; $i++) {
        $ln = $Lines[$i]
        if ([string]::IsNullOrWhiteSpace($ln)) { $out[$i] = ""; continue }
        $lead = 0
        while ($lead -lt $ln.Length -and ($ln[$lead] -eq ' ' -or $ln[$lead] -eq "`t")) { $lead++ }
        $delta = $lead - $prevIndent
        $out[$i] = "$delta|" + $ln.Substring($lead).TrimEnd()
        $prevIndent = $lead
    }
    return ,$out
}

function global:Test-HasUtf8Bom {
    param([string]$FilePath)
    try {
        if (-not (Test-Path -LiteralPath $FilePath -PathType Leaf)) { return $false }
        $fs = [System.IO.File]::OpenRead($FilePath)
        try {
            if ($fs.Length -lt 3) { return $false }
            $b0 = $fs.ReadByte(); $b1 = $fs.ReadByte(); $b2 = $fs.ReadByte()
            return ($b0 -eq 0xEF -and $b1 -eq 0xBB -and $b2 -eq 0xBF)
        } finally { $fs.Close(); $fs.Dispose() }
    } catch { return $false }
}

function global:Write-FileAtomicSafe {
    param([string]$FilePath, [string]$Content, [bool]$PreserveExistingBom = $true)
    $parent = Split-Path -Parent $FilePath
    if ($parent -and -not (Test-Path -LiteralPath $parent)) { New-Item -ItemType Directory -Force -Path $parent | Out-Null }
    $useBom = $false
    if ($PreserveExistingBom -and (Test-Path -LiteralPath $FilePath -PathType Leaf)) {
        $useBom = Test-HasUtf8Bom -FilePath $FilePath
    }
    # PowerShell 5.1 requires UTF-8 BOM for .ps1/.psm1/.psd1 files containing non-ASCII characters!
    $ext = [System.IO.Path]::GetExtension($FilePath).ToLowerInvariant()
    if ((-not $useBom) -and ($ext -in @(".ps1",".psm1",".psd1"))) {
        foreach ($ch in $Content.ToCharArray()) {
            if ([int]$ch -gt 127) { $useBom = $true; break }
        }
    }
    $enc = New-Object System.Text.UTF8Encoding($useBom)
    $tmp = "$FilePath.onyxtmp.$([guid]::NewGuid().ToString('N').Substring(0, 8))"
    try {
        [System.IO.File]::WriteAllText($tmp, $Content, $enc)
        Move-Item -LiteralPath $tmp -Destination $FilePath -Force
    } catch {
        if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue }
        throw
    }
}

function global:Strip-ReadFileLinePrefixes {
    param([string[]]$Lines)
    if (-not $Lines -or $Lines.Length -eq 0) { return ,$Lines }
    $nonEmpty = @($Lines | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
    if ($nonEmpty.Count -eq 0) { return ,$Lines }
    # Strip leading "42: " line-number prefixes only if ALL non-empty lines look like read_file output (Roo Code pattern)
    foreach ($ne in $nonEmpty) {
        if ($ne -notmatch '^\s*\d+:\s') { return ,$Lines }
    }
    $stripped = for ($i = 0; $i -lt $Lines.Length; $i++) {
        if ($Lines[$i] -match '^\s*\d+:\s?(.*)$') { $Matches[1] } else { $Lines[$i] }
    }
    return ,([string[]]$stripped)
}

function global:Find-TextBlockMatch {
    param([string]$Original, [string]$Target, [string]$Replacement = "")
    if ([string]::IsNullOrEmpty($Target)) { return @{ Found = $false; Reason = "Empty target block." } }

    # Pass 1: Exact Ordinal match (refuse ambiguous multi-matches like Claude Code / OpenHands)
    $idx = $Original.IndexOf($Target, [System.StringComparison]::Ordinal)
    if ($idx -ge 0) {
        $matchLines = New-Object System.Collections.Generic.List[int]
        $lineNum = 1 + ([regex]::Matches($Original.Substring(0, $idx), "`n")).Count
        $matchLines.Add($lineNum)
        $extra = 0; $pos = $idx + $Target.Length
        while ($pos -lt $Original.Length) {
            $n = $Original.IndexOf($Target, $pos, [System.StringComparison]::Ordinal)
            if ($n -lt 0) { break }
            $extra++
            if ($matchLines.Count -lt 6) {
                $matchLines.Add(1 + ([regex]::Matches($Original.Substring(0, $n), "`n")).Count)
            }
            $pos = $n + $Target.Length
        }
        if ($extra -gt 0) {
            return @{ Found = $false; Ambiguous = $true; AlreadyApplied = $false; Reason = "Target block matched $($extra + 1) locations (lines $($matchLines -join ', ')). Include 2-3 surrounding lines in 'target' so it matches uniquely, or use multi_edit." }
        }
        return @{ Found = $true; Start = $idx; Length = $Target.Length; Strategy = "exact"; ExtraMatches = 0; LineNumber = $lineNum; LeadingIndent = ""; PatternIndent = "" }
    }

    # Normalize CRLF/LF for line-based passes while mapping exact char offsets back to original text
    $lineStarts = New-Object System.Collections.Generic.List[int]
    $lineEnds = New-Object System.Collections.Generic.List[int]
    $origLinesList = New-Object System.Collections.Generic.List[string]
    $p = 0
    while ($p -le $Original.Length) {
        $nl = $Original.IndexOf("`n", $p)
        if ($nl -lt 0) {
            $lineStarts.Add($p); $lineEnds.Add($Original.Length)
            $seg = $Original.Substring($p)
            $origLinesList.Add($seg.TrimEnd("`r"))
            break
        }
        $lineStarts.Add($p); $lineEnds.Add($nl + 1)
        $seg = $Original.Substring($p, $nl - $p)
        $origLinesList.Add($seg.TrimEnd("`r"))
        $p = $nl + 1
    }
    $origLines = $origLinesList.ToArray()
    $normTarget = ($Target -replace "`r`n", "`n" -replace "`r", "`n")
    $useTrailingNl = $normTarget.EndsWith("`n")
    if ($useTrailingNl) { $normTarget = $normTarget.Substring(0, $normTarget.Length - 1) }
    $patLines = Strip-ReadFileLinePrefixes -Lines ($normTarget.Split("`n"))

    if ($patLines.Length -gt 0 -and $patLines.Length -le $origLines.Length) {
        $maxStart = $origLines.Length - $patLines.Length

        foreach ($strategy in @("trim_end", "trim_both", "unicode_norm", "relative_indent", "whitespace_ignored")) {
            $hitLine = -1
            $extraHits = 0
            $hitLines = New-Object System.Collections.Generic.List[int]
            $patRel = if ($strategy -eq "relative_indent") { ConvertTo-RelativeIndentLines -Lines $patLines } else { $null }
            $origRel = if ($strategy -eq "relative_indent") { ConvertTo-RelativeIndentLines -Lines $origLines } else { $null }
            for ($i = 0; $i -le $maxStart; $i++) {
                $ok = $true
                for ($j = 0; $j -lt $patLines.Length; $j++) {
                    $ol = $origLines[$i + $j]; $pl = $patLines[$j]
                    $match = switch ($strategy) {
                        "trim_end"           { $ol.TrimEnd() -ceq $pl.TrimEnd() }
                        "trim_both"          { $ol.Trim() -ceq $pl.Trim() }
                        "unicode_norm"       { (ConvertTo-AsciiNormalizedLine $ol) -ceq (ConvertTo-AsciiNormalizedLine $pl) }
                        "relative_indent"    {
                            if ($j -eq 0) { $ol.Trim() -ceq $pl.Trim() }
                            else { $origRel[$i + $j] -ceq $patRel[$j] }
                        }
                        "whitespace_ignored" { ([regex]::Replace($ol, '\s+', '')) -ceq ([regex]::Replace($pl, '\s+', '')) }
                    }
                    if (-not $match) { $ok = $false; break }
                }
                if ($ok) {
                    if ($hitLine -lt 0) { $hitLine = $i } else { $extraHits++ }
                    if ($hitLines.Count -lt 6) { $hitLines.Add($i + 1) }
                }
            }
            if ($hitLine -ge 0) {
                if ($extraHits -gt 0) {
                    return @{ Found = $false; Ambiguous = $true; AlreadyApplied = $false; Reason = "Target block matched $($extraHits + 1) locations [$strategy] (lines $($hitLines -join ', ')). Include 2-3 surrounding lines in 'target' so it matches uniquely, or use multi_edit." }
                }
                $sOff = $lineStarts[$hitLine]
                $lastLineIdx = $hitLine + $patLines.Length - 1
                $eOff = if ($useTrailingNl) { $lineEnds[$lastLineIdx] } else {
                    $rawEnd = $lineEnds[$lastLineIdx]
                    if ($rawEnd -gt $sOff -and $Original[$rawEnd - 1] -eq "`n") { $rawEnd-- }
                    if ($rawEnd -gt $sOff -and $Original[$rawEnd - 1] -eq "`r") { $rawEnd-- }
                    $rawEnd
                }
                $leadIndent = ""
                if ($origLines[$hitLine] -match '^([ \t]*)') { $leadIndent = $Matches[1] }
                $patLead = ""; if ($patLines[0] -match '^([ \t]*)') { $patLead = $Matches[1] }
                return @{
                    Found = $true; Start = $sOff; Length = ($eOff - $sOff)
                    Strategy = $strategy; ExtraMatches = $extraHits
                    LineNumber = ($hitLine + 1); LeadingIndent = $leadIndent; PatternIndent = $patLead
                }
            }
        }
    }

    # Already-applied hint (Aider pattern — checks exact and case-sensitive trimmed-line match)
    if ($Replacement -and $Replacement.Trim().Length -ge 12) {
        $already = ($Original.IndexOf($Replacement.Trim(), [System.StringComparison]::Ordinal) -ge 0)
        if (-not $already) {
            $repLines = ($Replacement.Trim() -replace "`r`n", "`n" -replace "`r", "`n").Split("`n")
            if ($repLines.Length -gt 0 -and $repLines.Length -le $origLines.Length) {
                for ($ri = 0; $ri -le ($origLines.Length - $repLines.Length); $ri++) {
                    $rm = $true
                    for ($rj = 0; $rj -lt $repLines.Length; $rj++) {
                        if ($origLines[$ri + $rj].Trim() -cne $repLines[$rj].Trim()) { $rm = $false; break }
                    }
                    if ($rm) { $already = $true; break }
                }
            }
        }
        if ($already) {
            return @{ Found = $false; AlreadyApplied = $true; Reason = "Target not found, but the replacement text already exists in the file (change appears already applied)." }
        }
    }
    return @{ Found = $false; AlreadyApplied = $false; Reason = "Target block not found after exact, trim_end, trim_both, unicode_norm, relative_indent, and whitespace_ignored passes. Call read_file to inspect exact lines." }
}

function global:Apply-ReindentedReplacement {
    param([string]$Replacement, [string]$ActualIndent, [string]$PatternIndent, [string]$Eol = "`n")
    if ([string]::IsNullOrEmpty($Replacement)) { return $Replacement }
    $norm = ($Replacement -replace "`r`n", "`n" -replace "`r", "`n")
    if ($ActualIndent -eq $PatternIndent) {
        return $(if ($Eol -eq "`r`n") { $norm.Replace("`n", "`r`n") } else { $norm })
    }
    $lines = $norm.Split("`n")
    $out = for ($i = 0; $i -lt $lines.Length; $i++) {
        $ln = $lines[$i]
        if ([string]::IsNullOrWhiteSpace($ln)) { $ln }
        elseif ($PatternIndent -and $ln.StartsWith($PatternIndent)) { $ActualIndent + $ln.Substring($PatternIndent.Length) }
        elseif (-not $PatternIndent) { $ActualIndent + $ln }
        else { $ln }
    }
    return ($out -join $Eol)
}

function global:Format-CompactEditDiff {
    param([string]$Before, [string]$After, [int]$ContextLines = 2, [int]$MaxLines = 48, [int]$MaxChars = 2200)
    $bLines = ($Before -replace "`r`n", "`n" -replace "`r", "`n").Split("`n")
    $aLines = ($After -replace "`r`n", "`n" -replace "`r", "`n").Split("`n")
    $minLen = [Math]::Min($bLines.Length, $aLines.Length)
    $prefix = 0
    while ($prefix -lt $minLen -and $bLines[$prefix] -ceq $aLines[$prefix]) { $prefix++ }
    if ($prefix -eq $bLines.Length -and $prefix -eq $aLines.Length) {
        return @{ Text = "(No line changes)"; Truncated = $false; StartLine = 1; EndLine = 1; Changed = $false }
    }
    $suffix = 0
    while ($suffix -lt ($bLines.Length - $prefix) -and $suffix -lt ($aLines.Length - $prefix) -and
           $bLines[$bLines.Length - 1 - $suffix] -ceq $aLines[$aLines.Length - 1 - $suffix]) { $suffix++ }

    $bEnd = $bLines.Length - $suffix - 1
    $aEnd = $aLines.Length - $suffix - 1
    $ctxStart = [Math]::Max(0, $prefix - $ContextLines)
    $ctxAfterCount = [Math]::Min($ContextLines, $suffix)

    $dl = New-Object System.Collections.Generic.List[string]
    $truncated = $false
    $hdrStart = $ctxStart + 1
    $hdrEnd = [Math]::Min($aLines.Length, $aEnd + 1 + $ctxAfterCount)
    $dl.Add("@@ lines $hdrStart-$hdrEnd of $($aLines.Length) @@")
    for ($i = $ctxStart; $i -lt $prefix; $i++) { $dl.Add(" $($i + 1)| $($aLines[$i])") }
    for ($i = $prefix; $i -le $bEnd; $i++) { $dl.Add("-$($i + 1)| $($bLines[$i])") }
    for ($i = $prefix; $i -le $aEnd; $i++) { $dl.Add("+$($i + 1)| $($aLines[$i])") }
    for ($i = 0; $i -lt $ctxAfterCount; $i++) {
        $ai = $aEnd + 1 + $i
        if ($ai -lt $aLines.Length) { $dl.Add(" $($ai + 1)| $($aLines[$ai])") }
    }

    $sb = New-Object System.Text.StringBuilder
    $linesUsed = 0
    foreach ($line in $dl) {
        if ($linesUsed -ge $MaxLines -or ($sb.Length + $line.Length + 1) -gt $MaxChars) {
            $truncated = $true
            [void]$sb.Append("... (diff truncated — $($dl.Count - $linesUsed) more line(s))")
            break
        }
        if ($sb.Length -gt 0) { [void]$sb.Append("`n") }
        [void]$sb.Append($line)
        $linesUsed++
    }
    return @{ Text = $sb.ToString(); Truncated = $truncated; StartLine = ($prefix + 1); EndLine = [Math]::Max($prefix + 1, $aEnd + 1); Changed = $true }
}

function global:Test-EditIntroducedDuplication {
    param([string]$Before, [string]$After)
    $bLines = @(($Before -replace "`r`n", "`n" -replace "`r", "`n").Split("`n") | ForEach-Object { $_.Trim() } | Where-Object { $_ })
    $aLines = @(($After -replace "`r`n", "`n" -replace "`r", "`n").Split("`n") | ForEach-Object { $_.Trim() } | Where-Object { $_ })
    if (($aLines.Count - $bLines.Count) -lt 4 -or $aLines.Count -lt 8) { return "" }
    $win = 4
    $bCounts = @{}
    for ($i = 0; $i -le ($bLines.Count - $win); $i++) {
        $k = ($bLines[$i..($i + $win - 1)] -join "`n")
        if ($k.Length -lt 50) { continue }
        $bCounts[$k] = if ($bCounts.ContainsKey($k)) { $bCounts[$k] + 1 } else { 1 }
    }
    $aCounts = @{}
    for ($i = 0; $i -le ($aLines.Count - $win); $i++) {
        $k = ($aLines[$i..($i + $win - 1)] -join "`n")
        if ($k.Length -lt 50) { continue }
        $aCounts[$k] = if ($aCounts.ContainsKey($k)) { $aCounts[$k] + 1 } else { 1 }
    }
    foreach ($k in $aCounts.Keys) {
        $ac = $aCounts[$k]
        $bc = if ($bCounts.ContainsKey($k)) { $bCounts[$k] } else { 0 }
        if ($ac -ge 2 -and $ac -gt $bc) {
            $preview = ($k.Split("`n")[0])
            if ($preview.Length -gt 70) { $preview = $preview.Substring(0, 70) + "..." }
            return "`n[WARNING — POSSIBLE DUPLICATION]: This edit introduced a repeated $win-line block (appears ${ac}x now, was ${bc}x), starting with: `"$preview`". Inspect the diff below and undo/remove duplicates if unintended."
        }
    }
    return ""
}

function global:Compress-RepeatedStderrBlocks {
    param([string]$Text)
    if ([string]::IsNullOrWhiteSpace($Text) -or $Text.Length -lt 250) { return $Text }
    $norm = $Text -replace "`r`n", "`n" -replace "`r", "`n"
    # Collapse repeated blank-line-separated PowerShell error records (e.g. 10,000x CommandNotFoundException)
    $blocks = [regex]::Split($norm, '\n{2,}')
    if ($blocks.Count -ge 3) {
        $out = New-Object System.Collections.Generic.List[string]
        $i = 0
        while ($i -lt $blocks.Count) {
            $cur = $blocks[$i].Trim()
            if (-not $cur) { $i++; continue }
            $rep = 1
            while (($i + $rep) -lt $blocks.Count -and $blocks[$i + $rep].Trim() -ceq $cur) { $rep++ }
            $out.Add($blocks[$i])
            if ($rep -ge 2) { $out.Add("[... identical error block repeated $($rep - 1) more time(s) ...]") }
            $i += $rep
        }
        $norm = ($out -join "`n`n")
    }
    # Also collapse consecutive identical single lines repeated >= 3x
    $lines = $norm.Split("`n")
    if ($lines.Length -ge 4) {
        $lo = New-Object System.Collections.Generic.List[string]
        $j = 0
        while ($j -lt $lines.Length) {
            $cl = $lines[$j]
            $r = 1
            if ($cl.Trim()) {
                while (($j + $r) -lt $lines.Length -and $lines[$j + $r] -ceq $cl) { $r++ }
            }
            $lo.Add($cl)
            if ($r -ge 3) { $lo.Add("[... line repeated $($r - 1) more time(s) ...]") }
            elseif ($r -eq 2) { $lo.Add($cl) }
            $j += $r
        }
        $norm = ($lo -join "`n")
    }
    return $norm
}

function global:Test-CodeSyntaxAfterEdit {
    param([string]$FilePath)
    if (-not (Test-Path -LiteralPath $FilePath -PathType Leaf)) { return "" }
    $ext = [System.IO.Path]::GetExtension($FilePath).ToLowerInvariant()
    try {
        if ($ext -in @(".ps1", ".psm1")) {
            $t = $null; $e = $null
            [System.Management.Automation.Language.Parser]::ParseFile($FilePath, [ref]$t, [ref]$e) | Out-Null
            if ($e -and $e.Count -gt 0) {
                $msg = ($e | Select-Object -First 4 | ForEach-Object { "L$($_.Extent.StartLineNumber): $($_.Message)" }) -join "; "
                return "`n[SYNTAX ERROR — FIX NOW]: PowerShell AST errors: $msg"
            }
            return "`n[SYNTAX OK: PowerShell]"
        }
        elseif ($ext -eq ".json") {
            $raw = [System.IO.File]::ReadAllText($FilePath, [System.Text.Encoding]::UTF8)
            [void](ConvertFrom-JsonLarge -JsonText $raw)
            return "`n[SYNTAX OK: JSON]"
        }
        elseif ($ext -in @(".html", ".htm")) {
            $raw = [System.IO.File]::ReadAllText($FilePath, [System.Text.Encoding]::UTF8)
            $openSc = ([regex]::Matches($raw, '(?i)<script\b')).Count
            $closeSc = ([regex]::Matches($raw, '(?i)</script>')).Count
            $openSt = ([regex]::Matches($raw, '(?i)<style\b')).Count
            $closeSt = ([regex]::Matches($raw, '(?i)</style>')).Count
            if ($openSc -ne $closeSc -or $openSt -ne $closeSt) {
                return "`n[SYNTAX ERROR — FIX NOW]: Unbalanced HTML tags (<script>: $openSc/$closeSc, <style>: $openSt/$closeSt)"
            }
            return "`n[SYNTAX OK: HTML]"
        }
        elseif ($ext -in @(".js", ".mjs", ".cjs")) {
            $nodeCmd = Get-Command node -ErrorAction SilentlyContinue
            if ($nodeCmd) {
                $psi = New-Object System.Diagnostics.ProcessStartInfo
                $psi.FileName = $nodeCmd.Source
                $psi.Arguments = "--check `"$FilePath`""
                $psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true
                $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true
                $p = $null
                try {
                    $p = [System.Diagnostics.Process]::Start($psi)
                    $outT = $p.StandardOutput.ReadToEndAsync()
                    $errT = $p.StandardError.ReadToEndAsync()
                    if (-not $p.WaitForExit(5000)) {
                        Stop-ProcessTree -Process $p
                        return "`n[SYNTAX CHECK TIMEOUT: JS]"
                    }
                    if ($p.ExitCode -ne 0) {
                        $err = $errT.Result.Trim()
                        if ($err.Length -gt 400) { $err = $err.Substring(0, 400) }
                        return "`n[SYNTAX ERROR — FIX NOW]: JavaScript check failed: $err"
                    }
                    return "`n[SYNTAX OK: JS]"
                } finally { if ($p) { try { $p.Dispose() } catch {} } }
            }
        }
        elseif ($ext -eq ".py") {
            $pyCmd = Get-Command python -ErrorAction SilentlyContinue
            if ($pyCmd) {
                $psi = New-Object System.Diagnostics.ProcessStartInfo
                $psi.FileName = $pyCmd.Source
                $psi.Arguments = "-m py_compile `"$FilePath`""
                $psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true
                $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true
                $p = $null
                try {
                    $p = [System.Diagnostics.Process]::Start($psi)
                    $outT = $p.StandardOutput.ReadToEndAsync()
                    $errT = $p.StandardError.ReadToEndAsync()
                    if (-not $p.WaitForExit(5000)) {
                        Stop-ProcessTree -Process $p
                        return "`n[SYNTAX CHECK TIMEOUT: Python]"
                    }
                    if ($p.ExitCode -ne 0) {
                        $err = $errT.Result.Trim()
                        if ($err.Length -gt 400) { $err = $err.Substring(0, 400) }
                        return "`n[SYNTAX ERROR — FIX NOW]: Python compile failed: $err"
                    }
                    return "`n[SYNTAX OK: Python]"
                } finally { if ($p) { try { $p.Dispose() } catch {} } }
            }
        }
    } catch {
        return "`n[SYNTAX ERROR — FIX NOW]: $($_.Exception.Message)"
    }
    return ""
}

# ==============================================================================
# SNAPSHOTS / 1-CLICK UNDO
# ==============================================================================
function global:Get-SafeSnapshotChatDir {
    param($State, [string]$ChatId = "default")
    $safeChat = ($ChatId -replace '[^a-zA-Z0-9_-]', '_')
    if (-not $safeChat -or $safeChat -match '^[._]+$') { $safeChat = "default" }
    $rootFull = [System.IO.Path]::GetFullPath($State.SnapshotsDir).TrimEnd('\') + '\'
    $dir = [System.IO.Path]::GetFullPath((Join-Path $State.SnapshotsDir $safeChat))
    if (-not $dir.StartsWith($rootFull, [System.StringComparison]::OrdinalIgnoreCase)) {
        $safeChat = "default"
        $dir = Join-Path $State.SnapshotsDir "default"
    }
    return @{ SafeChat = $safeChat; Dir = $dir }
}

function global:Save-AgentSnapshot {
    param($State, [string]$ChatId = "default", [string]$Action = "", [string]$TargetPath = "", [string]$DestPath = "")
    if (-not $State -or -not $State.SnapshotsDir -or [string]::IsNullOrWhiteSpace($TargetPath)) { return "" }
    $snapId = "snap_" + [DateTime]::UtcNow.ToString("yyyyMMddHHmmss") + "_" + [guid]::NewGuid().ToString("N").Substring(0, 6)
    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    $resolved = Get-SafeSnapshotChatDir -State $State -ChatId $ChatId
    $safeChat = $resolved.SafeChat; $dir = $resolved.Dir
    [System.Threading.Monitor]::Enter($State.SnapshotsLock)
    try {
        if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
        $existed = Test-Path -LiteralPath $TargetPath -PathType Leaf
        $backupFile = ""
        if ($existed) {
            $fi = Get-Item -LiteralPath $TargetPath -ErrorAction SilentlyContinue
            if ($fi -and $fi.Length -le 10485760) { # cap 10 MB per snapshot
                $backupFile = Join-Path $dir "$snapId.bak"
                Copy-Item -LiteralPath $TargetPath -Destination $backupFile -Force
            } else {
                return "" # File exceeds 10 MB snapshot cap — do not emit a broken snapshotId
            }
        }
        # For move_file, also snapshot any existing destination file that will be overwritten!
        $destExisted = $false; $destBackupFile = ""
        if ($Action -eq "move_file" -and $DestPath -and (Test-Path -LiteralPath $DestPath -PathType Leaf)) {
            $dfi = Get-Item -LiteralPath $DestPath -ErrorAction SilentlyContinue
            if ($dfi -and $dfi.Length -le 10485760) {
                $destExisted = $true
                $destBackupFile = Join-Path $dir "${snapId}.dest.bak"
                Copy-Item -LiteralPath $DestPath -Destination $destBackupFile -Force
            }
        }
        $meta = @{
            snapshotId = $snapId; chatId = $safeChat; action = $Action
            path = $TargetPath; destPath = $DestPath; existed = $existed
            backupFile = $backupFile; destExisted = $destExisted; destBackupFile = $destBackupFile
            createdUtc = [DateTime]::UtcNow.ToString("o"); undone = $false
        }
        [System.IO.File]::WriteAllText((Join-Path $dir "$snapId.json"), ($meta | ConvertTo-Json -Compress), $utf8NoBom)
        return $snapId
    } catch { return "" } finally { [System.Threading.Monitor]::Exit($State.SnapshotsLock) }
}

function global:Restore-AgentSnapshot {
    param($State, [string]$ChatId = "default", [string]$SnapshotId = "")
    if (-not $State -or -not $State.SnapshotsDir) { return @{ ok = $false; error = "Snapshots unavailable." } }
    $safeSnap = ($SnapshotId -replace '[^a-zA-Z0-9_-]', '')
    [System.Threading.Monitor]::Enter($State.SnapshotsLock)
    try {
        $metaPath = ""
        $resolved = Get-SafeSnapshotChatDir -State $State -ChatId $ChatId
        if (-not $safeSnap) {
            # Empty snapshotId -> undo the latest non-undone snapshot in this chat (undo_last_edit support)
            if (Test-Path -LiteralPath $resolved.Dir) {
                $cands = Get-ChildItem -LiteralPath $resolved.Dir -Filter "*.json" -File -ErrorAction SilentlyContinue | Sort-Object LastWriteTimeUtc -Descending
                foreach ($cf in $cands) {
                    try {
                        $cm = [System.IO.File]::ReadAllText($cf.FullName, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
                        if ($cm -and (-not $cm.undone)) { $metaPath = $cf.FullName; break }
                    } catch {}
                }
            }
            if (-not $metaPath) { return @{ ok = $false; error = "No undoable snapshots found for this chat." } }
        } else {
            $cand = Join-Path $resolved.Dir "$safeSnap.json"
            if (Test-Path -LiteralPath $cand -PathType Leaf) { $metaPath = $cand }
            if (-not $metaPath -and (Test-Path -LiteralPath $State.SnapshotsDir)) {
                $found = Get-ChildItem -LiteralPath $State.SnapshotsDir -Filter "$safeSnap.json" -Recurse -File -ErrorAction SilentlyContinue | Select-Object -First 1
                if ($found) { $metaPath = $found.FullName }
            }
            if (-not $metaPath) { return @{ ok = $false; error = "Snapshot not found: $SnapshotId" } }
        }
        $meta = [System.IO.File]::ReadAllText($metaPath, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
        if ($meta.undone) { return @{ ok = $false; error = "Snapshot was already undone." } }

        if ($meta.action -eq "move_file" -and $meta.destPath) {
            if (Test-Path -LiteralPath $meta.destPath -PathType Leaf) {
                $parent = Split-Path -Parent $meta.path
                if ($parent -and -not (Test-Path -LiteralPath $parent)) { New-Item -ItemType Directory -Path $parent -Force | Out-Null }
                Move-Item -LiteralPath $meta.destPath -Destination $meta.path -Force
            }
            if ($meta.destExisted -and $meta.destBackupFile -and (Test-Path -LiteralPath $meta.destBackupFile -PathType Leaf)) {
                Copy-Item -LiteralPath $meta.destBackupFile -Destination $meta.destPath -Force
            }
        } elseif ($meta.existed -and $meta.backupFile -and (Test-Path -LiteralPath $meta.backupFile -PathType Leaf)) {
            $parent = Split-Path -Parent $meta.path
            if ($parent -and -not (Test-Path -LiteralPath $parent)) { New-Item -ItemType Directory -Path $parent -Force | Out-Null }
            Copy-Item -LiteralPath $meta.backupFile -Destination $meta.path -Force
        } elseif (-not $meta.existed) {
            if (Test-Path -LiteralPath $meta.path -PathType Leaf) { Remove-Item -LiteralPath $meta.path -Force }
        } else {
            return @{ ok = $false; error = "Snapshot backup file missing." }
        }
        $meta.undone = $true
        [System.IO.File]::WriteAllText($metaPath, ($meta | ConvertTo-Json -Compress), (New-Object System.Text.UTF8Encoding($false)))
        return @{ ok = $true; snapshotId = [string]$meta.snapshotId; path = [string]$meta.path; action = [string]$meta.action; message = "Undid $($meta.action) on $($meta.path)" }
    } catch {
        return @{ ok = $false; error = $_.Exception.Message }
    } finally { [System.Threading.Monitor]::Exit($State.SnapshotsLock) }
}

function global:Get-AgentSnapshots {
    param($State, [string]$ChatId = "default", [int]$Limit = 40)
    $list = @()
    if (-not $State -or -not $State.SnapshotsDir) { return @() }
    $resolved = Get-SafeSnapshotChatDir -State $State -ChatId $ChatId
    [System.Threading.Monitor]::Enter($State.SnapshotsLock)
    try {
        if (-not (Test-Path -LiteralPath $resolved.Dir)) { return @() }
        Get-ChildItem -LiteralPath $resolved.Dir -Filter "*.json" -File -ErrorAction SilentlyContinue | Sort-Object LastWriteTimeUtc -Descending | Select-Object -First $Limit | ForEach-Object {
            try {
                $m = [System.IO.File]::ReadAllText($_.FullName, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
                if ($m -and $m.snapshotId) {
                    $list += @{ snapshotId = [string]$m.snapshotId; action = [string]$m.action; path = [string]$m.path; undone = [bool]$m.undone; createdUtc = [string]$m.createdUtc }
                }
            } catch {}
        }
        return @($list)
    } finally { [System.Threading.Monitor]::Exit($State.SnapshotsLock) }
}

# ==============================================================================
# CONTENT-ADDRESSED BLOB OFFLOAD (SCREENSHOTS / IMAGES)
# ==============================================================================
function global:Save-BlobImage {
    param($State, [byte[]]$Bytes, [string]$Ext = "jpg")
    if (-not $State -or -not $State.BlobsDir -or -not $Bytes -or $Bytes.Length -eq 0) { return $null }
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try { $hash = ([System.BitConverter]::ToString($sha.ComputeHash($Bytes))).Replace("-", "").ToLowerInvariant() } finally { $sha.Dispose() }
    $safeExt = if ($Ext -in @("jpg","jpeg","png","webp")) { $Ext } else { "jpg" }
    $filePath = Join-Path $State.BlobsDir "$hash.$safeExt"
    $lockObj = if ($State.BlobLock) { $State.BlobLock } else { $State.SnapshotsLock }
    if ($lockObj) { [System.Threading.Monitor]::Enter($lockObj) }
    try {
        if (-not (Test-Path -LiteralPath $State.BlobsDir)) { New-Item -ItemType Directory -Path $State.BlobsDir -Force | Out-Null }
        if (-not (Test-Path -LiteralPath $filePath)) {
            $tmp = "$filePath.tmp.$([guid]::NewGuid().ToString('N').Substring(0, 8))"
            [System.IO.File]::WriteAllBytes($tmp, $Bytes)
            Move-Item -LiteralPath $tmp -Destination $filePath -Force
        }
        return @{ hash = $hash; file = "$hash.$safeExt"; url = "/api/blobs/$hash.$safeExt"; path = $filePath }
    } finally { if ($lockObj) { [System.Threading.Monitor]::Exit($lockObj) } }
}

# ==============================================================================
# GREP / GLOB / PERSISTENT SHELL SESSIONS
# ==============================================================================
function global:Invoke-GlobFiles {
    param([string]$RootPath, [string]$Pattern = "*", [int]$MaxResults = 80)
    if ([string]::IsNullOrWhiteSpace($RootPath) -or -not (Test-Path -LiteralPath $RootPath)) {
        return @{ ok = $false; output = "Directory not found: $RootPath" }
    }
    $cap = [Math]::Max(1, [Math]::Min($MaxResults, 150))
    $skipRe = '(?i)\\(\.git|node_modules|bin|obj|__pycache__|\.venv|venv|dist\\cache)(\\|$)'
    $items = Get-ChildItem -LiteralPath $RootPath -Filter $Pattern -Recurse -File -ErrorAction SilentlyContinue |
        Where-Object { $_.FullName -notmatch $skipRe } |
        Sort-Object LastWriteTimeUtc -Descending |
        Select-Object -First $cap
    $lines = @("glob_files '$Pattern' in $RootPath ($($items.Count) file(s)):")
    foreach ($it in $items) { $lines += "$($it.FullName) | $($it.Length) B | $($it.LastWriteTime.ToString('yyyy-MM-dd HH:mm'))" }
    if ($items.Count -eq 0) { $lines += "(no matching files)" }
    return @{ ok = $true; output = ($lines -join "`n") }
}

function global:Find-RipgrepExe {
    param($State = $null)
    if ($State -and $State.ContainsKey("RgPathCache") -and $null -ne $State.RgPathCache) {
        return $(if ($State.RgPathCache -eq "NONE") { "" } else { [string]$State.RgPathCache })
    }
    $rgCmd = Get-Command rg -ErrorAction SilentlyContinue
    $found = if ($rgCmd -and $rgCmd.Source) { [string]$rgCmd.Source } else { "" }
    if (-not $found -and $State -and $State.DataDir) {
        $localBinRg = Join-Path $State.DataDir "bin\rg.exe"
        if (Test-Path -LiteralPath $localBinRg -PathType Leaf) { $found = $localBinRg }
    }
    if (-not $found -and $env:LOCALAPPDATA) {
        $wgPkgRoot = Join-Path $env:LOCALAPPDATA "Microsoft\WinGet\Packages"
        if (Test-Path -LiteralPath $wgPkgRoot -PathType Container) {
            $wgHit = Get-ChildItem -LiteralPath $wgPkgRoot -Filter "rg.exe" -Recurse -File -ErrorAction SilentlyContinue | Select-Object -First 1
            if ($wgHit) { $found = [string]$wgHit.FullName }
        }
    }
    if ($State) { $State.RgPathCache = if ($found) { $found } else { "NONE" } }
    return $found
}

function global:Invoke-GrepSearch {
    param([string]$RootPath, [string]$Pattern, [string]$Filter = "*", [bool]$CaseSensitive = $false, [bool]$Literal = $false, [int]$MaxResults = 60, $State = $null)
    if ([string]::IsNullOrWhiteSpace($RootPath) -or -not (Test-Path -LiteralPath $RootPath)) {
        return @{ ok = $false; output = "Path not found: $RootPath" }
    }
    if ([string]::IsNullOrEmpty($Pattern)) { return @{ ok = $false; output = "Missing 'pattern' parameter." } }
    $cap = [Math]::Max(1, [Math]::Min($MaxResults, 120))

    # Fast path: auto-use ripgrep (rg) if installed on PATH or via WinGet (shared cache across runspaces)
    $rgExe = Find-RipgrepExe -State $State
    if ($rgExe) {
        $rgArgs = @("--line-number", "--no-heading", "--color=never", "--max-count", "$cap", "--max-filesize", "2M",
                    "--glob", "!.git", "--glob", "!node_modules", "--glob", "!bin", "--glob", "!obj", "--glob", "!__pycache__")
        if ($Literal) { $rgArgs += "-F" }
        if ($CaseSensitive) { $rgArgs += "-s" } else { $rgArgs += "-i" }
        if ($Filter -and $Filter -ne "*") { $rgArgs += @("--glob", $Filter) }
        $rgArgs += @("--", $Pattern, $RootPath)
        $psi = New-Object System.Diagnostics.ProcessStartInfo
        $psi.FileName = $rgExe
        $psi.Arguments = (($rgArgs | ForEach-Object { Quote-WinArg ([string]$_) }) -join ' ')
        $psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true
        $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true
        $psi.StandardOutputEncoding = [System.Text.Encoding]::UTF8; $psi.StandardErrorEncoding = [System.Text.Encoding]::UTF8
        $p = $null
        try {
            $p = [System.Diagnostics.Process]::Start($psi)
            $outT = if ('OnyxBoundedStreamReader' -as [type]) { [OnyxBoundedStreamReader]::ReadAsync($p.StandardOutput, 262144) } else { $p.StandardOutput.ReadToEndAsync() }
            $errT = if ('OnyxBoundedStreamReader' -as [type]) { [OnyxBoundedStreamReader]::ReadAsync($p.StandardError, 32768) } else { $p.StandardError.ReadToEndAsync() }
            if ($p.WaitForExit(5000)) {
                [void]$outT.Wait(500); [void]$errT.Wait(500)
                if ($p.ExitCode -eq 1) { return @{ ok = $true; output = "grep_search '$Pattern' in $RootPath -> 0 matches [via rg]." } }
                if ($p.ExitCode -eq 0) {
                    $rgLines = @((($outT.Result -replace "`r`n", "`n").TrimEnd()).Split("`n") | Where-Object { $_ } | Select-Object -First $cap | ForEach-Object { if ($_.Length -gt 280) { $_.Substring(0, 280) + "..." } else { $_ } })
                    return @{ ok = $true; output = ("grep_search '$Pattern' ($($rgLines.Count) match(es)) [via rg]:`n" + ($rgLines -join "`n")) }
                }
            } else { Stop-ProcessTree -Process $p }
        } catch {} finally { if ($p) { try { $p.Dispose() } catch {} } }
    }

    $skipRe = '(?i)\\(\.git|node_modules|bin|obj|__pycache__|\.venv|venv)(\\|$)'
    $binExts = @(".png",".jpg",".jpeg",".gif",".webp",".ico",".pdf",".zip",".gz",".exe",".dll",".pfx",".gguf",".bin",".woff",".woff2",".ttf",".mp4",".mp3")
    $regexOpts = if ($CaseSensitive) { [System.Text.RegularExpressions.RegexOptions]::None } else { [System.Text.RegularExpressions.RegexOptions]::IgnoreCase }
    $rxPat = if ($Literal) { [regex]::Escape($Pattern) } else { $Pattern }
    $rx = $null
    try { $rx = New-Object System.Text.RegularExpressions.Regex($rxPat, $regexOpts, [TimeSpan]::FromMilliseconds(250)) } catch { return @{ ok = $false; output = "Invalid regex pattern: $($_.Exception.Message)" } }

    $files = if (Test-Path -LiteralPath $RootPath -PathType Leaf) {
        $sf = Get-Item -LiteralPath $RootPath
        if ($sf.Length -gt 2097152) { return @{ ok = $false; output = "File exceeds 2 MB grep_search limit ($($sf.Length) bytes): $RootPath" } }
        if ($binExts -contains $sf.Extension.ToLowerInvariant()) { return @{ ok = $false; output = "Binary file skipped: $RootPath" } }
        @($sf)
    } else {
        @(Get-ChildItem -LiteralPath $RootPath -Filter $Filter -Recurse -File -ErrorAction SilentlyContinue | Where-Object { $_.FullName -notmatch $skipRe -and $_.Length -le 2097152 -and $binExts -notcontains $_.Extension.ToLowerInvariant() } | Sort-Object LastWriteTimeUtc -Descending | Select-Object -First 400)
    }
    $matchesOut = New-Object System.Collections.ArrayList
    $timedOutFiles = 0
    foreach ($f in $files) {
        if ($matchesOut.Count -ge $cap) { break }
        try {
            # Quick NUL-byte binary sniff on first 512 bytes
            $fs = [System.IO.File]::OpenRead($f.FullName)
            $isBin = $false
            try {
                $sniff = New-Object byte[] ([Math]::Min(512, [int]$fs.Length))
                if ($sniff.Length -gt 0) {
                    $nr = $fs.Read($sniff, 0, $sniff.Length)
                    for ($bi = 0; $bi -lt $nr; $bi++) { if ($sniff[$bi] -eq 0) { $isBin = $true; break } }
                }
            } finally { $fs.Close(); $fs.Dispose() }
            if ($isBin) { continue }

            $lines = [System.IO.File]::ReadAllLines($f.FullName, [System.Text.Encoding]::UTF8)
            for ($i = 0; $i -lt $lines.Length -and $matchesOut.Count -lt $cap; $i++) {
                try {
                    if ($rx.IsMatch($lines[$i])) {
                        $snip = $lines[$i].Trim()
                        if ($snip.Length -gt 200) { $snip = $snip.Substring(0, 200) + "..." }
                        [void]$matchesOut.Add("$($f.FullName):$($i + 1): $snip")
                    }
                } catch [System.Text.RegularExpressions.RegexMatchTimeoutException] {
                    $timedOutFiles++; break
                }
            }
        } catch {}
    }
    $toNote = if ($timedOutFiles -gt 0) { " ($timedOutFiles file(s) skipped due to regex timeout)" } else { "" }
    if ($matchesOut.Count -eq 0) { return @{ ok = $true; output = "grep_search '$Pattern' in $RootPath -> 0 matches.$toNote" } }
    return @{ ok = $true; output = ("grep_search '$Pattern' ($($matchesOut.Count) match(es))$toNote`:`n" + ($matchesOut -join "`n")) }
}

function global:Get-ShellSessionCwd {
    param($State, [string]$SessionId, [string]$DefaultDir)
    if ([string]::IsNullOrWhiteSpace($SessionId) -or -not $State -or -not $State.ShellSessionsDir) { return $DefaultDir }
    $safe = ($SessionId -replace '[^a-zA-Z0-9_-]', '_'); if (-not $safe -or $safe -match '^\.+$') { return $DefaultDir }
    $f = Join-Path $State.ShellSessionsDir "$safe.json"
    $lk = $State.ShellSessionLock
    if ($lk) { [System.Threading.Monitor]::Enter($lk) }
    try {
        if (Test-Path -LiteralPath $f -PathType Leaf) {
            try {
                $j = [System.IO.File]::ReadAllText($f, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
                if ($j.cwd -and (Test-Path -LiteralPath ([string]$j.cwd) -PathType Container)) { return [string]$j.cwd }
            } catch {}
        }
        return $DefaultDir
    } finally { if ($lk) { [System.Threading.Monitor]::Exit($lk) } }
}

function global:Save-ShellSessionCwd {
    param($State, [string]$SessionId, [string]$Cwd)
    if ([string]::IsNullOrWhiteSpace($SessionId) -or -not $State -or -not $State.ShellSessionsDir -or [string]::IsNullOrWhiteSpace($Cwd)) { return }
    $safe = ($SessionId -replace '[^a-zA-Z0-9_-]', '_'); if (-not $safe -or $safe -match '^\.+$') { return }
    $lk = $State.ShellSessionLock
    if ($lk) { [System.Threading.Monitor]::Enter($lk) }
    try {
        if (-not (Test-Path -LiteralPath $State.ShellSessionsDir)) { New-Item -ItemType Directory -Path $State.ShellSessionsDir -Force | Out-Null }
        $f = Join-Path $State.ShellSessionsDir "$safe.json"
        $tmp = "$f.tmp.$([guid]::NewGuid().ToString('N').Substring(0, 8))"
        [System.IO.File]::WriteAllText($tmp, (@{ cwd = $Cwd; updatedUtc = [DateTime]::UtcNow.ToString("o") } | ConvertTo-Json -Compress), (New-Object System.Text.UTF8Encoding($false)))
        Move-Item -LiteralPath $tmp -Destination $f -Force
    } catch {} finally { if ($lk) { [System.Threading.Monitor]::Exit($lk) } }
}

# ==============================================================================
# UNIVERSAL TOOL WRAPPER (REDACT BEFORE CAP, LINE+CHAR CAP, DYNAMIC SPILL)
# ==============================================================================
function global:Format-ToolResultBounded {
    param($State, [string]$ToolName, [string]$Text, [int]$ContextLimit = 12288, [string]$SourcePath = "")
    # 1. Redact secrets BEFORE capping so cuts never leave partial secrets behind (Crush pattern)
    $clean = Redact-SensitiveText -State $State -Text ([string]$Text) -IsAuditLog $false
    # 2. Size cap dynamically to model context window (6K..24K chars) + 320-line cap (Kilo pattern)
    $limit = [int][Math]::Max(6000, [Math]::Min(24000, [Math]::Floor($ContextLimit * 0.40 * 3)))
    $maxLines = 320
    $lineArr = $clean.Split("`n")
    $overLines = ($lineArr.Length -gt $maxLines)
    if ($clean.Length -le $limit -and (-not $overLines)) { return $clean }
    $clipped = if ($overLines) { (($lineArr | Select-Object -First $maxLines) -join "`n") } else { $clean }
    if ($clipped.Length -gt $limit) { $clipped = $clipped.Substring(0, $limit) }
    # 3. Smart overflow clip: for read_file point back to original path without duplicating on disk (DeepAgents pattern)
    if ($ToolName -eq "read_file" -and $SourcePath) {
        return $clipped + "`n...[Truncated ($($clean.Length) chars / $($lineArr.Length) lines). Re-read $SourcePath using start_line/end_line]..."
    }
    # 4. Universal temp-file spill for ALL other tools (Goose pattern)
    try {
        $capMax = [Math]::Min($clean.Length, 4194304)
        $capPath = Join-Path $env:TEMP ("onyx_cmd_" + [guid]::NewGuid().ToString("N").Substring(0, 12) + ".txt")
        [System.IO.File]::WriteAllText($capPath, $clean.Substring(0, $capMax), (New-Object System.Text.UTF8Encoding($false)))
        return $clipped + "`n...[Truncated ($($clean.Length) chars / $($lineArr.Length) lines). Full output ($capMax chars) saved to: $capPath — use read_file or grep_search]..."
    } catch {
        return $clipped + "`n...[Truncated at $limit chars / $maxLines lines]..."
    }
}

function global:Read-ProcessStreamBounded {
    param([System.IO.StreamReader]$Reader, [int]$MaxChars = 4194304)
    $sb = New-Object System.Text.StringBuilder
    $buf = New-Object char[] 8192
    $truncated = $false
    while ($true) {
        $n = $Reader.Read($buf, 0, $buf.Length)
        if ($n -le 0) { break }
        if ($sb.Length -lt $MaxChars) {
            $take = [Math]::Min($n, $MaxChars - $sb.Length)
            [void]$sb.Append($buf, 0, $take)
            if ($take -lt $n) { $truncated = $true }
        } else { $truncated = $true }
    }
    if ($truncated) { [void]$sb.Append("`n...[Stream capped at $MaxChars chars to protect memory]...") }
    return $sb.ToString()
}

function global:Test-DictHasKey {
    param($Obj, [string]$Key)
    if ($null -eq $Obj -or [string]::IsNullOrEmpty($Key)) { return $false }
    if ($Obj -is [System.Collections.Hashtable]) {
        return $Obj.ContainsKey($Key)
    }
    if ($Obj -is [System.Collections.Generic.IDictionary[string, object]]) {
        return $Obj.ContainsKey($Key)
    }
    if ($Obj -is [System.Collections.IDictionary]) {
        try { return [bool]$Obj.ContainsKey($Key) } catch {
            try { return [bool]$Obj.Contains($Key) } catch { return $false }
        }
    }
    if ($Obj.PSObject -and $Obj.PSObject.Properties) {
        return ($null -ne $Obj.PSObject.Properties[$Key])
    }
    return $false
}

function global:Get-DictValue {
    param($Obj, [string]$Key)
    if (-not (Test-DictHasKey -Obj $Obj -Key $Key)) { return $null }
    if ($Obj -is [System.Collections.IDictionary]) {
        return ,$Obj[$Key]
    }
    return ,$Obj.PSObject.Properties[$Key].Value
}

function global:Test-IsScalarStringValue {
    param($Val)
    if ($null -eq $Val) { return $false }
    if ($Val -is [string] -or $Val -is [char]) { return $true }
    if ($Val -is [bool] -or $Val -is [int] -or $Val -is [long] -or $Val -is [double] -or $Val -is [decimal] -or $Val -is [float]) { return $true }
    return $false
}

function global:Invoke-AgentToolV2 {
    param(
        $State, $Payload, [bool]$IsLocal, [string]$RemoteIp,
        [bool]$IsSessionAuthenticated = $false,
        [string]$AgentMode = "confirm",
        [string]$ChatId = "default",
        [int]$ContextLimit = 12288,
        $RunContext = $null,
        $McpToolMap = $null,
        [string]$CallId = ""
    )
    $savedPin = Get-StudioPin -State $State
    if (-not ($IsLocal -or $IsSessionAuthenticated)) {
        $lockSecs = Test-RemoteLockout -State $State -RemoteIp $RemoteIp
        if ($lockSecs -gt 0) { return @{ ok = $false; authError = $true; lockedOutSeconds = $lockSecs; output = "Too many failed PIN attempts. Wait $lockSecs seconds." } }
        if (-not (Test-SecretEqual -A ([string]$Payload.pin) -B $savedPin)) {
            $cnt = Register-AuthAttempt -State $State -RemoteIp $RemoteIp -Success $false
            Write-AgentAuditLog -State $State -RemoteIp $RemoteIp -Action "AUTH_DENIED" -Target ([string]$Payload.action) -Ok $false
            return @{ ok = $false; authError = $true; output = "Invalid PIN ($cnt/5). Unlock the remote session first." }
        }
        [void](Register-AuthAttempt -State $State -RemoteIp $RemoteIp -Success $true)
    }

    $action = ([string]$Payload.action).Trim()
    # Normalize common parameter aliases sent by local/abliterated GGUF models
    if ($Payload -is [System.Collections.IDictionary]) {
        $fileTools = @("read_file","write_file","patch_file","multi_edit","append_to_file","delete_file")
        $dirTools = @("list_dir","glob_files","grep_search","git_status","git_diff","git_checkpoint","index_docs","search_docs")
        if (($fileTools -contains $action) -and [string]::IsNullOrWhiteSpace([string](Get-DictValue -Obj $Payload -Key "path"))) {
            foreach ($ak in @("file_path","filepath","filename","file_name","target_file","target_path","targetPath","file")) {
                if ((Test-DictHasKey -Obj $Payload -Key $ak) -and -not [string]::IsNullOrWhiteSpace([string]$Payload[$ak])) { $Payload["path"] = $Payload[$ak]; break }
            }
        }
        if (($dirTools -contains $action) -and [string]::IsNullOrWhiteSpace([string](Get-DictValue -Obj $Payload -Key "path"))) {
            foreach ($ak in @("dir","directory","folder","root","dir_path","file_path","filepath")) {
                if ((Test-DictHasKey -Obj $Payload -Key $ak) -and -not [string]::IsNullOrWhiteSpace([string]$Payload[$ak])) { $Payload["path"] = $Payload[$ak]; break }
            }
        }
        if ($action -in @("write_file","append_to_file") -and (-not (Test-DictHasKey -Obj $Payload -Key "content"))) {
            foreach ($ak in @("contents","text","body","code","data","value")) {
                if ((Test-DictHasKey -Obj $Payload -Key $ak) -and $null -ne $Payload[$ak]) { $Payload["content"] = $Payload[$ak]; break }
            }
        }
        if ($action -in @("run_powershell","start_background") -and [string]::IsNullOrWhiteSpace([string](Get-DictValue -Obj $Payload -Key "command"))) {
            foreach ($ak in @("cmd","script","powershell","shell","command_line","code","ps")) {
                if ((Test-DictHasKey -Obj $Payload -Key $ak) -and -not [string]::IsNullOrWhiteSpace([string]$Payload[$ak])) { $Payload["command"] = $Payload[$ak]; break }
            }
        }
        if ($action -in @("web_search","search_docs") -and [string]::IsNullOrWhiteSpace([string](Get-DictValue -Obj $Payload -Key "query"))) {
            foreach ($ak in @("q","search","text","term")) {
                if ((Test-DictHasKey -Obj $Payload -Key $ak) -and -not [string]::IsNullOrWhiteSpace([string]$Payload[$ak])) { $Payload["query"] = $Payload[$ak]; break }
            }
        }
        if ($action -in @("grep_search","glob_files") -and [string]::IsNullOrWhiteSpace([string](Get-DictValue -Obj $Payload -Key "pattern"))) {
            foreach ($ak in @("query","regex","glob","search","term")) {
                if ((Test-DictHasKey -Obj $Payload -Key $ak) -and -not [string]::IsNullOrWhiteSpace([string]$Payload[$ak])) { $Payload["pattern"] = $Payload[$ak]; break }
            }
        }
        if ($action -eq "fetch_webpage" -and [string]::IsNullOrWhiteSpace([string](Get-DictValue -Obj $Payload -Key "url"))) {
            foreach ($ak in @("link","uri","href","address")) {
                if ((Test-DictHasKey -Obj $Payload -Key $ak) -and -not [string]::IsNullOrWhiteSpace([string]$Payload[$ak])) { $Payload["url"] = $Payload[$ak]; break }
            }
        }
        if ($action -eq "patch_file") {
            if (-not (Test-DictHasKey -Obj $Payload -Key "target")) {
                foreach ($ak in @("old_string","old_text","search","find","old")) {
                    if ((Test-DictHasKey -Obj $Payload -Key $ak) -and $null -ne $Payload[$ak]) { $Payload["target"] = $Payload[$ak]; break }
                }
            }
            if (-not (Test-DictHasKey -Obj $Payload -Key "replacement")) {
                foreach ($ak in @("new_string","new_text","replace","new")) {
                    if ((Test-DictHasKey -Obj $Payload -Key $ak) -and $null -ne $Payload[$ak]) { $Payload["replacement"] = $Payload[$ak]; break }
                }
            }
        }
        if ($action -eq "move_file") {
            if (-not (Test-DictHasKey -Obj $Payload -Key "source") -or [string]::IsNullOrWhiteSpace([string]$Payload["source"])) {
                foreach ($ak in @("src","from","old_path","source_path","oldPath","sourcePath")) {
                    if ((Test-DictHasKey -Obj $Payload -Key $ak) -and -not [string]::IsNullOrWhiteSpace([string]$Payload[$ak])) { $Payload["source"] = $Payload[$ak]; break }
                }
            }
            if (-not (Test-DictHasKey -Obj $Payload -Key "destination") -or [string]::IsNullOrWhiteSpace([string]$Payload["destination"])) {
                foreach ($ak in @("dst","dest","to","new_path","dest_path","newPath","destPath","target")) {
                    if ((Test-DictHasKey -Obj $Payload -Key $ak) -and -not [string]::IsNullOrWhiteSpace([string]$Payload[$ak])) { $Payload["destination"] = $Payload[$ak]; break }
                }
            }
        }
        if (Test-DictHasKey -Obj $Payload -Key "__json_parse_error") {
            return @{ ok = $false; validationError = $true; output = "Tool call JSON parse error for '$action': $($Payload['__json_parse_error']) Re-emit valid JSON with doubled backslashes (\\\\) in Windows paths." }
        }
    }
    $modeNorm = ($AgentMode -replace '\s+', '').ToLowerInvariant()
    $baseWorkDir = ""
    $lockWorkDir = $false
    if ($RunContext -and $RunContext.WorkDir -and (Test-Path -LiteralPath ([string]$RunContext.WorkDir) -PathType Container)) {
        $baseWorkDir = [System.IO.Path]::GetFullPath([string]$RunContext.WorkDir)
        $lockWorkDir = [bool]$RunContext.LockToWorkDir
    }
    $effDefaultDir = if ($baseWorkDir) { $baseWorkDir }
                     elseif ($State.RootDir -and (Test-Path -LiteralPath $State.RootDir)) { $State.RootDir }
                     else { [Environment]::GetFolderPath("Desktop") }
    $targetDesc = if ($Payload.command) { [string]$Payload.command } elseif ($Payload.path) { [string]$Payload.path } elseif ($Payload.source) { [string]$Payload.source } elseif ($Payload.query) { [string]$Payload.query } else { $action }

    # Enforce active tool-group toggles when running inside an agent loop (prevents disabled tools via text fallback)
    if ($RunContext -and $RunContext.AllowedToolNames -and (-not $RunContext.AllowedToolNames.Contains($action))) {
        return @{ ok = $false; blockedBySetting = $true; output = "Tool '$action' is currently disabled (Settings -> General -> Agent Tools). Use the enabled tools instead or ask the user to enable its group." }
    }

    # Plan Mode safety enforcement (strict read-only!)
    if ($modeNorm -eq "plan") {
        if ($action -in @("write_file","patch_file","multi_edit","append_to_file","move_file","delete_file","undo_last_edit","export_pdf","open_path","start_background","stop_job","git_checkpoint","save_memory","delete_memory") -or $action.StartsWith("mcp_")) {
            return @{ ok = $false; blockedByPlan = $true; output = "Plan mode (read-only) blocked '$action'. Continue investigating with read-only tools and record the planned edit in update_plan." }
        }
        if ($action -eq "run_powershell" -and (-not (Test-IsReadOnlyPowerShell -CommandText ([string]$Payload.command)))) {
            return @{ ok = $false; blockedByPlan = $true; output = "Plan mode (read-only) blocked this shell command because it may modify system state. Do not bypass it via wrappers; keep investigating read-only and include it in update_plan." }
        }
    }

    function Test-FenceOrError([string]$CheckPath, [string]$ActName) {
        if ($lockWorkDir -and $baseWorkDir -and (-not (Test-PathWithinWorkDir -TargetPath $CheckPath -WorkDir $baseWorkDir))) {
            Write-AgentAuditLog -State $State -RemoteIp $RemoteIp -Action "FOLDER_LOCK_BLOCKED" -Target "$ActName -> $CheckPath" -Ok $false
            return "Folder lock blocked '$ActName': '$CheckPath' is outside the chat's working folder '$baseWorkDir'. Use a path inside that folder or turn off 'Lock edits to folder'."
        }
        return ""
    }

    $snapId = ""
    $res = $null
    try {
        if ($action.StartsWith("mcp_")) {
            $effMap = if ($McpToolMap) { $McpToolMap } else { (Get-McpActiveToolMap -State $State).Map }
            if ($effMap -and $effMap.ContainsKey($action)) {
                $res = Invoke-McpCallTool -State $State -Entry $effMap[$action] -Payload $Payload
                Write-AgentAuditLog -State $State -RemoteIp $RemoteIp -Action $action -Target $effMap[$action].Server.name -Ok ([bool]$res.ok)
            } else {
                $res = @{ ok = $false; output = "MCP tool not found or server offline: $action" }
            }
        }
        elseif ($action -eq "update_notes") {
            $nc = if ($null -ne $Payload.content) { [string]$Payload.content } else { "" }
            $nm = if ($Payload.mode -eq "append") { "append" } else { "replace" }
            $res = Save-AgentNotesText -State $State -ChatId $ChatId -Content $nc -Mode $nm
            Write-AgentAuditLog -State $State -RemoteIp $RemoteIp -Action $action -Target "$ChatId ($nm)" -Ok ([bool]$res.ok)
        }
        elseif ($action -eq "save_memory") {
            $mt = if ($Payload.text) { [string]$Payload.text } else { "" }
            $mc = if ($Payload.category) { [string]$Payload.category } else { "note" }
            if (Get-Command Add-UserMemory -ErrorAction SilentlyContinue) {
                $mr = Add-UserMemory -State $State -OwnerScope "local" -Text $mt -Category $mc -Source "agent"
                $res = if ($mr.ok) { @{ ok = $true; output = "Saved memory: $mt" } } else { @{ ok = $false; output = [string]$mr.error } }
            } else {
                $res = @{ ok = $false; output = "Memory module unavailable." }
            }
        }
        elseif ($action -eq "delete_memory") {
            $mid = if ($Payload.id) { [string]$Payload.id } else { "" }
            $mtx = if ($Payload.text) { [string]$Payload.text } else { "" }
            if (Get-Command Remove-UserMemory -ErrorAction SilentlyContinue) {
                $dr = Remove-UserMemory -State $State -OwnerScope "local" -Id $mid -MatchText $mtx
                $res = @{ ok = $true; output = "Removed $($dr.removed) matching memory entry(ies)." }
            } else {
                $res = @{ ok = $false; output = "Memory module unavailable." }
            }
        }
        elseif ($action -eq "start_background") {
            $cwdArg = if ($Payload.cwd) { Resolve-AgentToolPath -RawPath ([string]$Payload.cwd) -BaseDir $effDefaultDir } else { $effDefaultDir }
            $res = Start-BackgroundAgentJob -State $State -Command ([string]$Payload.command) -Label ([string]$Payload.label) -WorkDir $cwdArg -ChatId $ChatId
            Write-AgentAuditLog -State $State -RemoteIp $RemoteIp -Action $action -Target ([string]$Payload.command) -Ok ([bool]$res.ok)
        }
        elseif ($action -eq "list_jobs") {
            $jobs = @(Get-BackgroundAgentJobsList -State $State)
            if ($jobs.Count -eq 0) { $res = @{ ok = $true; output = "No background jobs tracked." } }
            else {
                $lines = @("Background jobs ($($jobs.Count)):")
                foreach ($jb in $jobs) {
                    $ec = if ($null -ne $jb.exitCode) { " exit=$($jb.exitCode)" } else { "" }
                    $lines += "- $($jb.id) | $($jb.status)$ec | PID=$($jb.pid) | $($jb.uptimeSec)s | $($jb.logBytes) B | $($jb.label)"
                }
                $res = @{ ok = $true; jobs = $jobs; output = ($lines -join "`n") }
            }
        }
        elseif ($action -eq "read_job_log") {
            $tl = if ($Payload.tail_lines) { [int]$Payload.tail_lines } else { 60 }
            $res = Read-BackgroundAgentJobLog -State $State -JobId ([string]$Payload.job_id) -TailLines $tl
        }
        elseif ($action -eq "stop_job") {
            $res = Stop-BackgroundAgentJob -State $State -JobId ([string]$Payload.job_id)
            Write-AgentAuditLog -State $State -RemoteIp $RemoteIp -Action $action -Target ([string]$Payload.job_id) -Ok ([bool]$res.ok)
        }
        elseif ($action -eq "git_status") {
            $gd = if ($Payload.path) { Resolve-AgentToolPath -RawPath ([string]$Payload.path) -BaseDir $effDefaultDir } else { $effDefaultDir }
            $res = Invoke-GitStatusTool -Dir $gd
        }
        elseif ($action -eq "git_diff") {
            $gd = if ($Payload.path) { Resolve-AgentToolPath -RawPath ([string]$Payload.path) -BaseDir $effDefaultDir } else { $effDefaultDir }
            $res = Invoke-GitDiffTool -Dir $gd -Staged ([bool]$Payload.staged) -File ([string]$Payload.file)
        }
        elseif ($action -eq "git_checkpoint") {
            $gd = if ($Payload.path) { Resolve-AgentToolPath -RawPath ([string]$Payload.path) -BaseDir $effDefaultDir } else { $effDefaultDir }
            $gcOp = if ($Payload.op) { [string]$Payload.op } elseif ($Payload.action_type) { [string]$Payload.action_type } elseif ($Payload._arg_action) { [string]$Payload._arg_action } else { "" }
            if ($lockWorkDir -and $baseWorkDir -and ($gcOp -eq "restore")) {
                $fErr = Test-FenceOrError -CheckPath $gd -ActName $action
                if ($fErr) { return @{ ok = $false; output = $fErr } }
            }
            $res = Invoke-GitCheckpointTool -Dir $gd -Action $gcOp -Message ([string]$Payload.message) -Ref ([string]$Payload.ref)
        }
        elseif ($action -eq "index_docs") {
            $rd = if ($Payload.path) { Resolve-AgentToolPath -RawPath ([string]$Payload.path) -BaseDir $effDefaultDir } else { $effDefaultDir }
            $res = Invoke-RagIndexDocs -State $State -FolderPath $rd -PreferredModel ([string]$Payload.model) -Force ([bool]$Payload.force)
            Write-AgentAuditLog -State $State -RemoteIp $RemoteIp -Action $action -Target "$rd ($($res.mode))" -Ok ([bool]$res.ok)
        }
        elseif ($action -eq "search_docs") {
            $rd = if ($Payload.path) { Resolve-AgentToolPath -RawPath ([string]$Payload.path) -BaseDir $effDefaultDir } else { $effDefaultDir }
            $tk = if ($Payload.top_k) { [int]$Payload.top_k } else { 5 }
            $res = Invoke-RagSearchDocs -State $State -FolderPath $rd -Query ([string]$Payload.query) -TopK $tk
        }
        elseif ($action -eq "glob_files") {
            $rp = if ($Payload.path) { Resolve-AgentToolPath -RawPath ([string]$Payload.path) -BaseDir $effDefaultDir } else { $effDefaultDir }
            $res = Invoke-GlobFiles -RootPath $rp -Pattern ([string]$Payload.pattern) -MaxResults $(if ($Payload.max_results) { [int]$Payload.max_results } else { 80 })
            Write-AgentAuditLog -State $State -RemoteIp $RemoteIp -Action $action -Target "$rp | $($Payload.pattern)" -Ok $res.ok
        }
        elseif ($action -eq "grep_search") {
            $rp = if ($Payload.path) { Resolve-AgentToolPath -RawPath ([string]$Payload.path) -BaseDir $effDefaultDir } else { $effDefaultDir }
            $flt = if ($Payload.filter) { [string]$Payload.filter } else { "*" }
            $maxR = if ($Payload.max_results) { [int]$Payload.max_results } else { 60 }
            $res = Invoke-GrepSearch -RootPath $rp -Pattern ([string]$Payload.pattern) -Filter $flt -CaseSensitive ([bool]$Payload.case_sensitive) -Literal ([bool]$Payload.literal) -MaxResults $maxR -State $State
            Write-AgentAuditLog -State $State -RemoteIp $RemoteIp -Action $action -Target "$rp | $($Payload.pattern)" -Ok $res.ok
        }
        elseif ($action -eq "load_skill") {
            $res = Invoke-LoadSkill -State $State -SkillName ([string]$Payload.name)
            Write-AgentAuditLog -State $State -RemoteIp $RemoteIp -Action $action -Target ([string]$Payload.name) -Ok $res.ok
        }
        elseif ($action -eq "update_plan") {
            $steps = @()
            if ($Payload.steps) {
                foreach ($s in @($Payload.steps)) {
                    $st = ([string]$s.status).ToLowerInvariant()
                    if ($st -notin @("pending","in_progress","done","failed")) { $st = "pending" }
                    $steps += @{ title = ([string]$s.title).Trim(); status = $st }
                }
            }
            $doneCnt = @($steps | Where-Object { $_.status -eq "done" }).Count
            $res = @{ ok = $true; planSteps = $steps; output = "Plan updated ($doneCnt/$($steps.Count) done)." }
        }
        elseif ($action -eq "read_file") {
            $p = Resolve-AgentToolPath -RawPath ([string]$Payload.path) -BaseDir $effDefaultDir
            if ([string]::IsNullOrWhiteSpace($p)) { return @{ ok = $false; validationError = $true; output = "Missing required 'path' parameter for read_file." } }
            $effP = @{ action = "read_file"; path = $p }
            if ($null -ne $Payload.start_line) { $effP.start_line = $Payload.start_line }
            if ($null -ne $Payload.end_line) { $effP.end_line = $Payload.end_line }
            $res = Invoke-AgentTool -State $State -Payload $effP -IsLocal $IsLocal -RemoteIp $RemoteIp -IsSessionAuthenticated $true
        }
        elseif ($action -eq "write_file") {
            $p = Resolve-AgentToolPath -RawPath ([string]$Payload.path) -BaseDir $effDefaultDir
            $hasContent = ($Payload -is [System.Collections.IDictionary] -and $Payload.ContainsKey("content")) -or ($null -ne $Payload.PSObject.Properties["content"])
            if ([string]::IsNullOrWhiteSpace($p)) {
                $gotKeys = if ($Payload -is [System.Collections.IDictionary]) { (@($Payload.Keys | Where-Object { $_ -ne "action" }) -join ", ") } else { "" }
                $gotNote = if ($gotKeys) { " (received: $gotKeys)" } else { " (received empty arguments)" }
                return @{ ok = $false; validationError = $true; output = "Missing required 'path' parameter$gotNote. Call write_file with {`"path`":`"...`",`"content`":`"...`"}." }
            }
            $fErr = Test-FenceOrError -CheckPath $p -ActName $action; if ($fErr) { return @{ ok = $false; output = $fErr } }
            if (-not $hasContent -or $null -eq $Payload.content) { return @{ ok = $false; validationError = $true; output = "Missing required 'content' parameter for write_file (refusing to overwrite with empty content)." } }
            $snapId = Save-AgentSnapshot -State $State -ChatId $ChatId -Action $action -TargetPath $p
            $contentStr = [string]$Payload.content
            Write-FileAtomicSafe -FilePath $p -Content $contentStr -PreserveExistingBom $true
            if ($State.RepoMapCache -and $baseWorkDir) { $State.RepoMapCache.Remove($baseWorkDir.ToLowerInvariant()) | Out-Null }
            $fi = Get-Item -LiteralPath $p
            $lineCnt = 1 + ([regex]::Matches($contentStr, "`n")).Count
            $lint = Test-CodeSyntaxAfterEdit -FilePath $p
            Write-AgentAuditLog -State $State -RemoteIp $RemoteIp -Action $action -Target $p -Ok $true
            $res = @{ ok = $true; snapshotId = $snapId; path = $p; diffTruncated = $false; output = "Saved: $p ($lineCnt lines, $($fi.Length) bytes).$lint" }
        }
        elseif ($action -eq "patch_file") {
            $p = Resolve-AgentToolPath -RawPath ([string](Get-DictValue -Obj $Payload -Key "path")) -BaseDir $effDefaultDir
            $hasTgt = Test-DictHasKey -Obj $Payload -Key "target"
            $hasRep = Test-DictHasKey -Obj $Payload -Key "replacement"
            $rawTgt = Get-DictValue -Obj $Payload -Key "target"
            $rawRep = Get-DictValue -Obj $Payload -Key "replacement"
            if ([string]::IsNullOrWhiteSpace($p)) { return @{ ok = $false; validationError = $true; output = "Missing required 'path' parameter for patch_file." } }
            $fErr = Test-FenceOrError -CheckPath $p -ActName $action; if ($fErr) { return @{ ok = $false; output = $fErr } }
            if (-not (Test-Path -LiteralPath $p -PathType Leaf)) { return @{ ok = $false; output = "File not found: $p" } }
            if (-not $hasTgt -or -not (Test-IsScalarStringValue -Val $rawTgt) -or [string]::IsNullOrEmpty([string]$rawTgt)) { return @{ ok = $false; validationError = $true; output = "Missing or invalid non-empty string 'target' parameter for patch_file." } }
            if (-not $hasRep -or -not (Test-IsScalarStringValue -Val $rawRep)) { return @{ ok = $false; validationError = $true; output = "Missing or invalid string 'replacement' parameter for patch_file (pass empty string explicitly to delete)." } }
            $tgt = [string]$rawTgt; $rep = [string]$rawRep
            $origRaw = [System.IO.File]::ReadAllText($p, [System.Text.Encoding]::UTF8)
            $orig = if ($null -eq $origRaw) { "" } else { [string]$origRaw }
            $eol = if ($orig.IndexOf("`r`n", [System.StringComparison]::Ordinal) -ge 0) { "`r`n" } else { "`n" }
            $m = Find-TextBlockMatch -Original $orig -Target $tgt -Replacement $rep
            if (-not $m.Found) {
                Write-AgentAuditLog -State $State -RemoteIp $RemoteIp -Action $action -Target "$p (NOT FOUND)" -Ok $false
                return @{ ok = $false; alreadyApplied = [bool]$m.AlreadyApplied; ambiguous = [bool]$m.Ambiguous; output = $m.Reason }
            }
            $snapId = Save-AgentSnapshot -State $State -ChatId $ChatId -Action $action -TargetPath $p
            $adjRep = if ($m.Strategy -in @("trim_both","relative_indent")) { Apply-ReindentedReplacement -Replacement $rep -ActualIndent $m.LeadingIndent -PatternIndent $m.PatternIndent -Eol $eol }
                      else { $nr = ($rep -replace "`r`n", "`n" -replace "`r", "`n"); if ($eol -eq "`r`n") { $nr.Replace("`n", "`r`n") } else { $nr } }
            $updated = $orig.Substring(0, $m.Start) + $adjRep + $orig.Substring($m.Start + $m.Length)
            Write-FileAtomicSafe -FilePath $p -Content $updated -PreserveExistingBom $true
            $fi = Get-Item -LiteralPath $p
            $lint = Test-CodeSyntaxAfterEdit -FilePath $p
            $dupWarn = Test-EditIntroducedDuplication -Before $orig -After $updated
            $diff = Format-CompactEditDiff -Before $orig -After $updated
            Write-AgentAuditLog -State $State -RemoteIp $RemoteIp -Action $action -Target "$p ($($m.Strategy))" -Ok $true
            $res = @{ ok = $true; snapshotId = $snapId; path = $p; diffTruncated = [bool]$diff.Truncated; output = "Patched [$($m.Strategy)] in $p ($($fi.Length) bytes).$lint$dupWarn`n$($diff.Text)" }
        }
        elseif ($action -eq "multi_edit") {
            $p = Resolve-AgentToolPath -RawPath ([string](Get-DictValue -Obj $Payload -Key "path")) -BaseDir $effDefaultDir
            $rawEdits = $null
            if (Test-DictHasKey -Obj $Payload -Key "edits") {
                if ($Payload -is [System.Collections.IDictionary]) { $rawEdits = $Payload["edits"] }
                else { $rawEdits = $Payload.PSObject.Properties["edits"].Value }
            }
            if ([string]::IsNullOrWhiteSpace($p)) { return @{ ok = $false; validationError = $true; output = "Missing required 'path' parameter for multi_edit." } }
            $fErr = Test-FenceOrError -CheckPath $p -ActName $action; if ($fErr) { return @{ ok = $false; output = $fErr } }
            if (-not (Test-Path -LiteralPath $p -PathType Leaf)) { return @{ ok = $false; output = "File not found: $p" } }
            if ($null -eq $rawEdits -or ($rawEdits -is [string]) -or ($rawEdits -is [System.Collections.IDictionary])) {
                return @{ ok = $false; validationError = $true; output = "Missing non-empty 'edits' array." }
            }
            $edits = @($rawEdits)
            if ($edits.Count -eq 0) { return @{ ok = $false; validationError = $true; output = "Missing non-empty 'edits' array." } }
            $origRaw = [System.IO.File]::ReadAllText($p, [System.Text.Encoding]::UTF8)
            $orig = if ($null -eq $origRaw) { "" } else { [string]$origRaw }
            $eol = if ($orig.IndexOf("`r`n", [System.StringComparison]::Ordinal) -ge 0) { "`r`n" } else { "`n" }
            # Single-pass atomic validation on a working copy before touching disk
            $working = $orig; $strategies = @()
            for ($ei = 0; $ei -lt $edits.Count; $ei++) {
                $ed = $edits[$ei]
                if ($null -eq $ed -or (Test-IsScalarStringValue -Val $ed) -or ($ed -is [System.Array])) {
                    return @{ ok = $false; validationError = $true; output = "multi_edit aborted (no files modified): edit #$($ei + 1) must be an object with 'target' and 'replacement'." }
                }
                $tgtVal = $null
                if (Test-DictHasKey -Obj $ed -Key "target") { $tgtVal = Get-DictValue -Obj $ed -Key "target" }
                if ($null -eq $tgtVal) {
                    foreach ($ak in @("old_string","old_text","search","find","old")) {
                        if (Test-DictHasKey -Obj $ed -Key $ak) {
                            $cand = Get-DictValue -Obj $ed -Key $ak
                            if ($null -ne $cand) { $tgtVal = $cand; break }
                        }
                    }
                }
                $repVal = $null
                $hasRepVal = $false
                if (Test-DictHasKey -Obj $ed -Key "replacement") {
                    $candR = Get-DictValue -Obj $ed -Key "replacement"
                    if ($null -ne $candR) { $repVal = $candR; $hasRepVal = $true }
                }
                if (-not $hasRepVal) {
                    foreach ($ak in @("new_string","new_text","replace","new")) {
                        if (Test-DictHasKey -Obj $ed -Key $ak) {
                            $candR = Get-DictValue -Obj $ed -Key $ak
                            if ($null -ne $candR) { $repVal = $candR; $hasRepVal = $true; break }
                        }
                    }
                }
                if (-not (Test-IsScalarStringValue -Val $tgtVal) -or [string]::IsNullOrEmpty([string]$tgtVal)) {
                    return @{ ok = $false; validationError = $true; output = "multi_edit aborted (no files modified): edit #$($ei + 1) requires a non-empty string 'target' (or 'old_string')." }
                }
                if (-not $hasRepVal -or -not (Test-IsScalarStringValue -Val $repVal)) {
                    return @{ ok = $false; validationError = $true; output = "multi_edit aborted (no files modified): edit #$($ei + 1) requires a string 'replacement' (or 'new_string'; pass empty string '' to delete)." }
                }
                if ($working.Length -eq 0) {
                    return @{ ok = $false; output = "multi_edit aborted (no files modified) at edit #$($ei + 1): file '$p' is empty; use write_file or append_to_file instead." }
                }
                $tgtS = [string]$tgtVal
                $repS = [string]$repVal
                $m = Find-TextBlockMatch -Original $working -Target $tgtS -Replacement $repS
                if (-not $m.Found) {
                    return @{ ok = $false; ambiguous = [bool]$m.Ambiguous; output = "multi_edit aborted (no files modified) at edit #$($ei + 1): $($m.Reason)" }
                }
                $adj = if ($m.Strategy -in @("trim_both","relative_indent")) { Apply-ReindentedReplacement -Replacement $repS -ActualIndent $m.LeadingIndent -PatternIndent $m.PatternIndent -Eol $eol }
                       else { $nr = ($repS -replace "`r`n", "`n" -replace "`r", "`n"); if ($eol -eq "`r`n") { $nr.Replace("`n", "`r`n") } else { $nr } }
                $working = $working.Substring(0, $m.Start) + $adj + $working.Substring($m.Start + $m.Length)
                $strategies += $m.Strategy
            }
            $snapId = Save-AgentSnapshot -State $State -ChatId $ChatId -Action $action -TargetPath $p
            Write-FileAtomicSafe -FilePath $p -Content $working -PreserveExistingBom $true
            $fi = Get-Item -LiteralPath $p
            $lint = Test-CodeSyntaxAfterEdit -FilePath $p
            $dupWarn = Test-EditIntroducedDuplication -Before $orig -After $working
            $diff = Format-CompactEditDiff -Before $orig -After $working
            Write-AgentAuditLog -State $State -RemoteIp $RemoteIp -Action $action -Target "$p ($($edits.Count) edits)" -Ok $true
            $res = @{ ok = $true; snapshotId = $snapId; path = $p; diffTruncated = [bool]$diff.Truncated; output = "Applied $($edits.Count) edits atomically [$($strategies -join ', ')] in $p ($($fi.Length) bytes).$lint$dupWarn`n$($diff.Text)" }
        }
        elseif ($action -eq "append_to_file") {
            $p = Resolve-AgentToolPath -RawPath ([string]$Payload.path) -BaseDir $effDefaultDir
            $hasContent = ($Payload -is [System.Collections.IDictionary] -and $Payload.ContainsKey("content")) -or ($null -ne $Payload.PSObject.Properties["content"])
            if ([string]::IsNullOrWhiteSpace($p)) { return @{ ok = $false; validationError = $true; output = "Missing 'path' parameter." } }
            $fErr = Test-FenceOrError -CheckPath $p -ActName $action; if ($fErr) { return @{ ok = $false; output = $fErr } }
            if (-not $hasContent -or $null -eq $Payload.content) { return @{ ok = $false; validationError = $true; output = "Missing 'content' parameter." } }
            $snapId = Save-AgentSnapshot -State $State -ChatId $ChatId -Action $action -TargetPath $p
            $existing = if (Test-Path -LiteralPath $p -PathType Leaf) { [System.IO.File]::ReadAllText($p, [System.Text.Encoding]::UTF8) } else { "" }
            $c = [string]$Payload.content
            Write-FileAtomicSafe -FilePath $p -Content ($existing + $c) -PreserveExistingBom $true
            $fi = Get-Item -LiteralPath $p
            $lint = Test-CodeSyntaxAfterEdit -FilePath $p
            Write-AgentAuditLog -State $State -RemoteIp $RemoteIp -Action $action -Target $p -Ok $true
            $res = @{ ok = $true; snapshotId = $snapId; path = $p; output = "Appended +$($c.Length) chars to $p (total $($fi.Length) bytes).$lint" }
        }
        elseif ($action -eq "move_file") {
            $src = Resolve-AgentToolPath -RawPath ([string]$Payload.source) -BaseDir $effDefaultDir
            $dst = Resolve-AgentToolPath -RawPath ([string]$Payload.destination) -BaseDir $effDefaultDir
            if ([string]::IsNullOrWhiteSpace($src) -or -not (Test-Path -LiteralPath $src -PathType Leaf)) { return @{ ok = $false; output = "Source file not found: $src" } }
            if ([string]::IsNullOrWhiteSpace($dst)) { return @{ ok = $false; validationError = $true; output = "Missing 'destination' parameter." } }
            $fErr1 = Test-FenceOrError -CheckPath $src -ActName $action; if ($fErr1) { return @{ ok = $false; output = $fErr1 } }
            $fErr2 = Test-FenceOrError -CheckPath $dst -ActName $action; if ($fErr2) { return @{ ok = $false; output = $fErr2 } }
            # If destination is an existing directory, resolve exact leaf file path so Undo never moves the whole folder!
            if (Test-Path -LiteralPath $dst -PathType Container) {
                $dst = Join-Path $dst (Split-Path -Leaf $src)
            }
            $snapId = Save-AgentSnapshot -State $State -ChatId $ChatId -Action $action -TargetPath $src -DestPath $dst
            $parent = Split-Path -Parent $dst
            if ($parent -and -not (Test-Path -LiteralPath $parent)) { New-Item -ItemType Directory -Force -Path $parent | Out-Null }
            Move-Item -LiteralPath $src -Destination $dst -Force
            if ($State.RepoMapCache -and $baseWorkDir) { $State.RepoMapCache.Remove($baseWorkDir.ToLowerInvariant()) | Out-Null }
            Write-AgentAuditLog -State $State -RemoteIp $RemoteIp -Action $action -Target "$src -> $dst" -Ok $true
            $res = @{ ok = $true; snapshotId = $snapId; path = $src; output = "Moved: $src -> $dst" }
        }
        elseif ($action -eq "delete_file") {
            $p = Resolve-AgentToolPath -RawPath ([string]$Payload.path) -BaseDir $effDefaultDir
            if ([string]::IsNullOrWhiteSpace($p) -or -not (Test-Path -LiteralPath $p -PathType Leaf)) { return @{ ok = $false; output = "File not found: $p" } }
            $fErr = Test-FenceOrError -CheckPath $p -ActName $action; if ($fErr) { return @{ ok = $false; output = $fErr } }
            $snapId = Save-AgentSnapshot -State $State -ChatId $ChatId -Action $action -TargetPath $p
            Remove-Item -LiteralPath $p -Force
            if ($State.RepoMapCache -and $baseWorkDir) { $State.RepoMapCache.Remove($baseWorkDir.ToLowerInvariant()) | Out-Null }
            Write-AgentAuditLog -State $State -RemoteIp $RemoteIp -Action $action -Target $p -Ok $true
            $res = @{ ok = $true; snapshotId = $snapId; path = $p; output = "Deleted (undo snapshot saved): $p" }
        }
        elseif ($action -eq "undo_last_edit") {
            $reqSnap = if ($Payload.snapshot_id) { ([string]$Payload.snapshot_id).Trim() } elseif ($Payload.snapshotId) { ([string]$Payload.snapshotId).Trim() } else { "" }
            if ($lockWorkDir -and $baseWorkDir) {
                $snaps = @(Get-AgentSnapshots -State $State -ChatId $ChatId -Limit 40)
                $targetSnap = if ($reqSnap) { $snaps | Where-Object { $_.snapshotId -eq $reqSnap } | Select-Object -First 1 } else { $snaps | Where-Object { -not $_.undone } | Select-Object -First 1 }
                if ($targetSnap -and $targetSnap.path) {
                    $fErr = Test-FenceOrError -CheckPath ([string]$targetSnap.path) -ActName $action; if ($fErr) { return @{ ok = $false; output = $fErr } }
                }
            }
            $ur = Restore-AgentSnapshot -State $State -ChatId $ChatId -SnapshotId $reqSnap
            Write-AgentAuditLog -State $State -RemoteIp $RemoteIp -Action $action -Target "$($ur.snapshotId) ($($ur.path))" -Ok ([bool]$ur.ok)
            $res = @{ ok = [bool]$ur.ok; output = $(if ($ur.ok) { [string]$ur.message } else { [string]$ur.error }) }
        }
        elseif ($action -eq "run_powershell") {
            $cmd = [string]$Payload.command
            if ([string]::IsNullOrWhiteSpace($cmd)) {
                $gotKeys = if ($Payload -is [System.Collections.IDictionary]) { (@($Payload.Keys | Where-Object { $_ -ne "action" }) -join ", ") } else { "" }
                $gotNote = if ($gotKeys) { " (received: $gotKeys)" } else { " (received empty arguments)" }
                return @{ ok = $false; validationError = $true; output = "Missing 'command' parameter$gotNote. Call run_powershell with {`"command`":`"...`"}." }
            }
            $policyBlock = Test-DangerousAgentCommand -State $State -CommandText $cmd
            if ($policyBlock) {
                Write-AgentAuditLog -State $State -RemoteIp $RemoteIp -Action "POLICY_BLOCKED_SHELL" -Target $cmd -Ok $false
                return @{ ok = $false; output = $policyBlock }
            }
            $timeoutSec = 60
            if ($null -ne $Payload.timeout_sec) { $tVal = [int]$Payload.timeout_sec; if ($tVal -ge 5 -and $tVal -le 120) { $timeoutSec = $tVal } }
            $defaultDir = $effDefaultDir
            $sessId = if ($Payload.session_id) { ([string]$Payload.session_id).Trim() } else { "" }
            if ($sessId -and [bool]$Payload.reset) { Save-ShellSessionCwd -State $State -SessionId $sessId -Cwd $defaultDir }
            $workDir = if ($sessId) { Get-ShellSessionCwd -State $State -SessionId $sessId -DefaultDir $defaultDir } else { $defaultDir }

            $marker = "__ONYX_CWD__"
            $utf8Boot = "[Console]::InputEncoding = [Text.UTF8Encoding]::new(`$false); [Console]::OutputEncoding = [Text.UTF8Encoding]::new(`$false); `$OutputEncoding = [Console]::OutputEncoding; `$ProgressPreference = 'SilentlyContinue'; if (`$PSVersionTable.PSVersion.Major -lt 6) { `$PSDefaultParameterValues = @{ 'Get-Content:Encoding'='UTF8'; 'Set-Content:Encoding'='UTF8'; 'Add-Content:Encoding'='UTF8'; 'Out-File:Encoding'='UTF8' } }"
            # Place command on its own lines inside try/catch/finally so trailing # comments, errors, or early exit NEVER hide failures or break CWD persistence!
            $fullScript = if ($sessId) {
                "$utf8Boot`n`$__ok = `$true; `$LASTEXITCODE = `$null`ntry {`n$cmd`n`$__ok = `$?`n} catch {`n`$__ok = `$false`n[Console]::Error.WriteLine(`$_.Exception.Message)`n} finally {`n`$__ec = if (`$null -ne `$LASTEXITCODE -and `$LASTEXITCODE -ne 0) { [int]`$LASTEXITCODE } elseif (`$null -eq `$LASTEXITCODE -and -not `$__ok) { 1 } else { 0 }`nWrite-Output (`"`n$marker`" + (Get-Location).Path)`n}`nexit `$__ec"
            } else {
                "$utf8Boot`n$cmd"
            }
            $encodedCmd = [Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes($fullScript))

            $psi = New-Object System.Diagnostics.ProcessStartInfo
            $psi.FileName = "powershell.exe"
            $psi.Arguments = "-NoProfile -NonInteractive -ExecutionPolicy Bypass -EncodedCommand $encodedCmd"
            $psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true
            $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true
            $psi.StandardOutputEncoding = [System.Text.Encoding]::UTF8; $psi.StandardErrorEncoding = [System.Text.Encoding]::UTF8
            $psi.WorkingDirectory = $workDir

            $proc = $null
            $jobObj = $null
            $liveToolId = if ($CallId) { $CallId } else { "ps_" + [guid]::NewGuid().ToString("N").Substring(0, 6) }
            $startedMs = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
            try {
                $proc = [System.Diagnostics.Process]::Start($psi)
                # Supervise child + ALL grandchildren via Win32 Job Object (kill-on-close + 2 GB memory cap)
                if ('OnyxWinJobObject' -as [type]) {
                    $jobObj = [OnyxWinJobObject]::new([uint64]2147483648)
                    [void]$jobObj.AssignProcess($proc)
                }
                # Live incremental CLR async readers stream output safely without touching StreamReader from 2 threads
                $hasLive = ('OnyxLiveStreamReader' -as [type]) -ne $null
                $outLive = if ($hasLive) { [OnyxLiveStreamReader]::new($proc.StandardOutput, 4194304) } else { $null }
                $errLive = if ($hasLive) { [OnyxLiveStreamReader]::new($proc.StandardError, 1048576) } else { $null }
                $outTask = if ($hasLive) { $outLive.Task } elseif ('OnyxBoundedStreamReader' -as [type]) { [OnyxBoundedStreamReader]::ReadAsync($proc.StandardOutput, 4194304) } else { $proc.StandardOutput.ReadToEndAsync() }
                $errTask = if ($hasLive) { $errLive.Task } elseif ('OnyxBoundedStreamReader' -as [type]) { [OnyxBoundedStreamReader]::ReadAsync($proc.StandardError, 1048576) } else { $proc.StandardError.ReadToEndAsync() }

                $deadline = [DateTime]::UtcNow.AddSeconds($timeoutSec)
                $cancelledMidRun = $false
                $exited = $false
                $lastLivePush = [DateTime]::MinValue
                while ([DateTime]::UtcNow -lt $deadline) {
                    if ($proc.WaitForExit(140)) { $exited = $true; break }
                    if ($RunContext -and $RunContext.CancelRequested) { $cancelledMidRun = $true; break }
                    if ($RunContext -and $hasLive -and (([DateTime]::UtcNow - $lastLivePush).TotalMilliseconds -ge 160)) {
                        $lastLivePush = [DateTime]::UtcNow
                        $tailOut = $outLive.SnapshotTail(3600)
                        $tailErr = $errLive.SnapshotTail(1200)
                        $liveCombined = $tailOut
                        if ($tailErr) {
                            $ceLive = if (Get-Command Format-StderrText -ErrorAction SilentlyContinue) { Format-StderrText -ErrText $tailErr } else { $tailErr }
                            if ($ceLive) { $liveCombined = ($liveCombined + "`n[STDERR]:`n" + $ceLive).Trim() }
                        }
                        if ($liveCombined -or (([DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds() - $startedMs) -ge 450)) {
                            $RunContext.LiveToolOutput = @{ id = $liveToolId; action = "run_powershell"; command = $cmd; output = $liveCombined; startedMs = $startedMs }
                        }
                    }
                }
                if ($RunContext) { $RunContext.LiveToolOutput = $null }

                if ($cancelledMidRun) {
                    if ($jobObj) { $jobObj.Terminate(1) }
                    Stop-ProcessTree -Process $proc
                    Write-AgentAuditLog -State $State -RemoteIp $RemoteIp -Action $action -Target "$cmd (CANCELLED)" -Ok $false
                    $res = @{ ok = $false; exitCode = -1; cancelled = $true; output = "[Cancelled by user — process tree terminated]" }
                } elseif (-not $exited) {
                    if ($jobObj) { $jobObj.Terminate(1) }
                    Stop-ProcessTree -Process $proc
                    $partialOut = if ($outTask.Wait(400)) { $outTask.Result } elseif ($outLive) { $outLive.SnapshotTail(8000) } else { "" }
                    Write-AgentAuditLog -State $State -RemoteIp $RemoteIp -Action $action -Target $cmd -Ok $false
                    $res = @{ ok = $false; exitCode = -1; output = ($partialOut + "`n[TIMEOUT after ${timeoutSec}s — process tree terminated]").Trim() }
                } else {
                    [void]$outTask.Wait(2000); [void]$errTask.Wait(2000)
                    $rawOut = if ($outTask.IsCompleted) { $outTask.Result } else { "" }
                    $errStr = if ($errTask.IsCompleted) { $errTask.Result } else { "" }
                    if ($sessId -and $rawOut -match "(?s)(.*)$marker([^\r\n]+)\s*$") {
                        $newCwd = $Matches[2].Trim(); $rawOut = $Matches[1]
                        if ($newCwd -and (Test-Path -LiteralPath $newCwd -PathType Container)) { Save-ShellSessionCwd -State $State -SessionId $sessId -Cwd $newCwd }
                    }
                    $combined = $rawOut
                    $cleanErr = if (Get-Command Format-StderrText -ErrorAction SilentlyContinue) { Format-StderrText -ErrText $errStr } else { $errStr }
                    $hasStderr = (-not [string]::IsNullOrWhiteSpace($cleanErr))
                    if ($hasStderr) {
                        $cleanErr = Compress-RepeatedStderrBlocks -Text $cleanErr
                        $combined += "`n[STDERR]:`n" + $cleanErr
                    }
                    if ([string]::IsNullOrWhiteSpace($combined)) {
                        $combined = if ($proc.ExitCode -eq 0) { "(Executed cleanly with no output. ExitCode: 0)" } else { "(Command failed with no output. ExitCode: $($proc.ExitCode))" }
                    }
                    $ok = ($proc.ExitCode -eq 0)
                    $hdr = if ($proc.ExitCode -eq 0 -and $hasStderr) {
                        "EXITCODE=0 (WARNING: STDERR is non-empty — inspect errors below before claiming success!)"
                    } else {
                        "EXITCODE=$($proc.ExitCode)"
                    }
                    Write-AgentAuditLog -State $State -RemoteIp $RemoteIp -Action $action -Target $cmd -Ok $ok
                    $res = @{ ok = $ok; exitCode = $proc.ExitCode; hasStderr = $hasStderr; output = "$hdr`n$($combined.Trim())" }
                }
            } finally {
                if ($RunContext) { $RunContext.LiveToolOutput = $null }
                if ($jobObj) { try { $jobObj.Dispose() } catch {} }
                if ($proc) { try { $proc.Dispose() } catch {} }
            }
        }
        elseif ($action -eq "screenshot") {
            # Reuse legacy capture, then offload JPEG bytes to content-addressed blob storage
            $res = Invoke-AgentTool -State $State -Payload $Payload -IsLocal $IsLocal -RemoteIp $RemoteIp -IsSessionAuthenticated $true
            if ($res.ok -and $res.imageBase64) {
                try {
                    $jpegBytes = [Convert]::FromBase64String([string]$res.imageBase64)
                    $blob = Save-BlobImage -State $State -Bytes $jpegBytes -Ext "jpg"
                    if ($blob) { $res.imageUrl = $blob.url; $res.imageHash = $blob.hash }
                } catch {}
            }
        }
        else {
            # Resolve relative paths for list_dir/export_pdf/open_path & enforce folder lock on export_pdf output!
            $effDel = @{ action = $action }
            if ($Payload -is [System.Collections.IDictionary]) {
                foreach ($pk in $Payload.Keys) { $effDel[[string]$pk] = $Payload[$pk] }
            } elseif ($Payload) {
                foreach ($pp in $Payload.PSObject.Properties) { $effDel[$pp.Name] = $pp.Value }
            }
            if ($action -eq "list_dir") {
                $lp = if ($effDel.path) { Resolve-AgentToolPath -RawPath ([string]$effDel.path) -BaseDir $effDefaultDir } else { $effDefaultDir }
                $effDel.path = $lp
            } elseif ($action -eq "export_pdf") {
                if ($effDel.html_path) { $effDel.html_path = Resolve-AgentToolPath -RawPath ([string]$effDel.html_path) -BaseDir $effDefaultDir }
                if ($effDel.pdf_path) { $effDel.pdf_path = Resolve-AgentToolPath -RawPath ([string]$effDel.pdf_path) -BaseDir $effDefaultDir }
                elseif ($effDel.html_path) { $effDel.pdf_path = [System.IO.Path]::ChangeExtension([string]$effDel.html_path, ".pdf") }
                if ($effDel.pdf_path) {
                    $fErr = Test-FenceOrError -CheckPath ([string]$effDel.pdf_path) -ActName $action
                    if ($fErr) { return @{ ok = $false; output = $fErr } }
                }
            } elseif ($action -eq "open_path" -and $effDel.path -and ($effDel.path -notmatch '^https?://')) {
                $effDel.path = Resolve-AgentToolPath -RawPath ([string]$effDel.path) -BaseDir $effDefaultDir
            }
            $res = Invoke-AgentTool -State $State -Payload $effDel -IsLocal $IsLocal -RemoteIp $RemoteIp -IsSessionAuthenticated $true
        }
    } catch {
        Write-AgentAuditLog -State $State -RemoteIp $RemoteIp -Action $action -Target $targetDesc -Ok $false
        $res = @{ ok = $false; output = "Tool error ($action): $($_.Exception.Message)" }
    }

    if ($res -and $null -ne $res.output) {
        $srcPath = if ($action -eq "read_file" -and $Payload.path) { [string]$Payload.path } else { "" }
        $res.output = Format-ToolResultBounded -State $State -ToolName $action -Text ([string]$res.output) -ContextLimit $ContextLimit -SourcePath $srcPath
    }
    return $res
}

# ==============================================================================
# LOOP / OSCILLATION DETECTION & BOUNDARY-ALIGNED COMPACTION
# ==============================================================================
function global:Get-ToolInteractionHash {
    param([string]$Action, [string]$ArgsJson, [string]$OutcomeSnippet)
    $normOut = if ($OutcomeSnippet -and $OutcomeSnippet.Length -gt 240) { $OutcomeSnippet.Substring(0, 240) } else { [string]$OutcomeSnippet }
    return (Get-Sha256Hex -Text "$Action`0$ArgsJson`0$normOut").Substring(0, 16)
}

function global:Get-FoldedFileSignatures {
    param([array]$Messages, [int]$MaxChars = 1800)
    $sigs = New-Object System.Collections.ArrayList
    $seen = New-Object 'System.Collections.Generic.HashSet[string]'
    $total = 0
    foreach ($m in $Messages) {
        if ($m.role -ne "tool" -or -not $m.content) { continue }
        $txt = [string]$m.content
        if ($txt -match '(?m)^\[RESULT read_file\]|File:\s+([^\r\n]+)') {
            $hdr = if ($txt -match 'File:\s+([^\r\n(]+)') { $Matches[1].Trim() } else { "file" }
            $fnLines = [regex]::Matches($txt, '(?m)^\s*(?:\d+:\s*)?(?:export\s+)?(?:async\s+)?(?:function\s+[\w.:$-]+|class\s+[\w]+|def\s+[\w]+|func\s+(?:\([^)]*\)\s*)?[\w]+|pub\s+fn\s+[\w]+|const\s+[\w]+\s*=\s*(?:async\s*)?\([^)]*\)\s*=>)')
            foreach ($fm in $fnLines) {
                $sig = "$hdr -> " + ($fm.Value -replace '^\s*\d+:\s*', '').Trim()
                if ($sig.Length -gt 120) { $sig = $sig.Substring(0, 120) }
                if ($seen.Add($sig) -and ($total + $sig.Length) -le $MaxChars) {
                    [void]$sigs.Add($sig); $total += $sig.Length + 1
                }
            }
        }
    }
    return ($sigs -join "`n")
}

function global:Invoke-CompactAgentMessages {
    param([array]$Messages, [int]$ContextLimit = 12288, [int]$ReserveTokens = 2000, [ref]$CompactionInfo = $null)
    $list = @($Messages)
    if ($list.Count -le 8) {
        if ($CompactionInfo) { $CompactionInfo.Value = @{ compacted = $false; clearedTools = 0; droppedMessages = 0; beforeTokens = 0; afterTokens = 0 } }
        return $list
    }
    $budgetChars = [int][Math]::Max(4500, (($ContextLimit - $ReserveTokens) * 3.1))

    # Strip heavy base64 images beyond last 2 messages
    $cloned = New-Object System.Collections.ArrayList
    for ($i = 0; $i -lt $list.Count; $i++) {
        $m = $list[$i]
        $item = @{ role = [string]$m.role; content = [string]$m.content }
        if ($m.tool_name) { $item.tool_name = [string]$m.tool_name }
        if ($m.tool_call_id) { $item.tool_call_id = [string]$m.tool_call_id }
        if ($m.tool_calls) { $item.tool_calls = @($m.tool_calls) }
        if ($m.images -and @($m.images).Count -gt 0 -and $i -ge ($list.Count - 2)) { $item.images = @($m.images) }
        [void]$cloned.Add($item)
    }

    function Get-MessageWeightChars($msg) {
        $len = ([string]$msg.content).Length
        if ($msg.tool_calls -and @($msg.tool_calls).Count -gt 0) {
            try { $len += (ConvertTo-JsonLarge -InputObject $msg.tool_calls).Length } catch { $len += 256 }
        }
        return $len
    }

    $beforeTotalChars = 0; foreach ($x in $cloned) { $beforeTotalChars += (Get-MessageWeightChars $x) }
    $totalChars = $beforeTotalChars
    if ($totalChars -le $budgetChars) {
        if ($CompactionInfo) { $CompactionInfo.Value = @{ compacted = $false; clearedTools = 0; droppedMessages = 0; beforeTokens = [int][Math]::Ceiling($beforeTotalChars / 3.4); afterTokens = [int][Math]::Ceiling($totalChars / 3.4) } }
        return @($cloned.ToArray())
    }

    # Phase 1: Tool-result clearing (strips bulky old re-fetchable tool payloads before dropping whole turns!)
    $keepRecentCount = 6
    $clearEnd = $cloned.Count - $keepRecentCount
    $clearedToolCount = 0
    if ($clearEnd -gt 1) {
        $clearedAny = $false
        for ($ci = 1; $ci -lt $clearEnd; $ci++) {
            $cm = $cloned[$ci]
            $cTxt = [string]$cm.content
            if ($cTxt.Length -gt 650) {
                $isToolRes = ($cm.role -eq "tool") -or ($cm.role -eq "user" -and $cTxt.StartsWith("[RESULT "))
                if ($isToolRes) {
                    $tLabel = if ($cm.tool_name) { [string]$cm.tool_name } elseif ($cTxt -match '^\[RESULT\s+([^\]:]+)') { $Matches[1].Trim() } else { "tool" }
                    $okNote = if ($cTxt -match 'ok=(True|False)') { " ok=$($Matches[1])" } else { "" }
                    $firstLine = ($cTxt -replace '\s+', ' ').Trim()
                    if ($firstLine.Length -gt 140) { $firstLine = $firstLine.Substring(0, 140) + "..." }
                    $cm.content = "[Cleared earlier $tLabel output ($($cTxt.Length) chars$okNote) to save context: $firstLine]"
                    $clearedAny = $true
                    $clearedToolCount++
                }
            }
        }
        if ($clearedAny) {
            $totalChars = 0; foreach ($x in $cloned) { $totalChars += (Get-MessageWeightChars $x) }
            if ($totalChars -le $budgetChars) {
                if ($CompactionInfo) { $CompactionInfo.Value = @{ compacted = $true; clearedTools = $clearedToolCount; droppedMessages = 0; beforeTokens = [int][Math]::Ceiling($beforeTotalChars / 3.4); afterTokens = [int][Math]::Ceiling($totalChars / 3.4) } }
                return @($cloned.ToArray())
            }
        }
    }

    # Preserve leading system prompt(s) + find the LATEST real user question (not message #0 from an hour ago!)
    $headEnd = 0
    while ($headEnd -lt $cloned.Count -and $cloned[$headEnd].role -eq "system") { $headEnd++ }
    $origTaskText = ""
    for ($ui = $cloned.Count - 1; $ui -ge $headEnd; $ui--) {
        if ($cloned[$ui].role -eq "user") {
            $uCand = ([string]$cloned[$ui].content -replace '\s+', ' ').Trim()
            if ($uCand -and $uCand -notmatch '^\[(?:RESULT |Tool |Ollama tool parser|Before concluding:|Your step)') {
                $origTaskText = if ($uCand.Length -gt 320) { $uCand.Substring(0, 320) + "..." } else { $uCand }
                break
            }
        }
    }
    if ($headEnd -lt $cloned.Count -and $cloned[$headEnd].role -eq "user") {
        $headEnd++
    }

    # Find truncation cut strictly on an ASSISTANT boundary so tool results are NEVER orphaned from tool_calls!
    $keepBudget = [int][Math]::Max(2500, ($budgetChars * 0.52))
    $cut = $cloned.Count
    $kept = 0
    $assistantIdx = @()
    for ($i = $headEnd; $i -lt $cloned.Count; $i++) {
        if ($cloned[$i].role -eq "assistant") { $assistantIdx += $i }
    }
    if ($assistantIdx.Count -eq 0) { return @($cloned.ToArray()) }
    $cut = $assistantIdx[$assistantIdx.Count - 1]
    for ($i = $cut; $i -lt $cloned.Count; $i++) { $kept += (Get-MessageWeightChars $cloned[$i]) }
    for ($ai = $assistantIdx.Count - 2; $ai -ge 0; $ai--) {
        $prev = $assistantIdx[$ai]; $curr = $assistantIdx[$ai + 1]
        $segLen = 0; for ($k = $prev; $k -lt $curr; $k++) { $segLen += (Get-MessageWeightChars $cloned[$k]) }
        if (($kept + $segLen) -gt $keepBudget) { break }
        $kept += $segLen; $cut = $prev
    }
    if ($cut -le $headEnd) {
        # Fallback when a single giant turn exceeds budgetChars: trim oversized non-system tool/result bodies so system prompt never gets dropped!
        $perMsgCap = [int][Math]::Max(1800, [Math]::Floor($budgetChars / [Math]::Max(2, ($cloned.Count - $headEnd))))
        $trimmedAny = $false
        for ($ti = $headEnd; $ti -lt $cloned.Count; $ti++) {
            $tc = [string]$cloned[$ti].content
            if ($tc.Length -gt $perMsgCap -and $cloned[$ti].role -in @("tool","user")) {
                $cloned[$ti].content = $tc.Substring(0, $perMsgCap) + "`n...[trimmed for context limit]..."
                $trimmedAny = $true
            }
        }
        $afterTrimChars = 0; foreach ($ox in $cloned) { $afterTrimChars += (Get-MessageWeightChars $ox) }
        if ($CompactionInfo) {
            $CompactionInfo.Value = @{
                compacted       = [bool]($trimmedAny -or $clearedToolCount -gt 0)
                clearedTools    = $clearedToolCount
                droppedMessages = 0
                beforeTokens    = [int][Math]::Ceiling($beforeTotalChars / 3.4)
                afterTokens     = [int][Math]::Ceiling($afterTrimChars / 3.4)
            }
        }
        return @($cloned.ToArray())
    }

    # Build structured 8-section summary keeping the MOST RECENT errors/outputs/decisions (not frozen on oldest turns!)
    $older = @($cloned[$headEnd..($cut - 1)])
    $filesMod = New-Object 'System.Collections.Generic.HashSet[string]'
    $errsSeen = New-Object System.Collections.ArrayList
    $keyOuts = New-Object System.Collections.ArrayList
    $decisions = New-Object System.Collections.ArrayList
    $planSnap = ""
    foreach ($om in $older) {
        $txt = [string]$om.content
        if ($txt -match '(?m)(?:Saved|Patched|Applied|Deleted|Moved).*?:\s*([A-Za-z]:\\[^\r\n(]+)') { [void]$filesMod.Add($Matches[1].Trim()) }
        if ($txt -match 'ok=False|SYNTAX ERROR|TIMEOUT|Exception|ERROR') {
            $eLine = ($txt -replace '\s+', ' ').Trim(); if ($eLine.Length -gt 160) { $eLine = $eLine.Substring(0, 160) + "..." }
            if ($errsSeen -notcontains $eLine) {
                if ($errsSeen.Count -ge 5) { $errsSeen.RemoveAt(0) }
                [void]$errsSeen.Add($eLine)
            }
        }
        if ($om.tool_name -eq "update_plan") { $planSnap = $txt }
        elseif ($om.role -eq "assistant" -and $txt.Length -ge 20) {
            $dl = ($txt -replace '\s+', ' ').Trim(); if ($dl.Length -gt 140) { $dl = $dl.Substring(0, 140) + "..." }
            if ($decisions.Count -ge 3) { $decisions.RemoveAt(0) }
            [void]$decisions.Add($dl)
        }
        elseif ($om.role -eq "tool" -and $txt.Length -gt 0) {
            $ko = ($txt -replace '\s+', ' ').Trim(); if ($ko.Length -gt 140) { $ko = $ko.Substring(0, 140) + "..." }
            if ($keyOuts.Count -ge 5) { $keyOuts.RemoveAt(0) }
            [void]$keyOuts.Add("[$($om.tool_name)] $ko")
        }
    }
    $folded = Get-FoldedFileSignatures -Messages $older -MaxChars 1200
    $sumParts = @("[CONTEXT COMPACTION SUMMARY — earlier turns condensed cleanly]")
    if ($origTaskText) { $sumParts += "Current Task (latest user question): $origTaskText" }
    if ($planSnap) { $sumParts += "Plan / Approach: $planSnap" }
    if ($decisions.Count -gt 0) { $sumParts += "Decisions:`n- " + ($decisions -join "`n- ") }
    if ($filesMod.Count -gt 0) { $sumParts += "Files Modified: " + (($filesMod | Select-Object -First 12) -join ", ") }
    if ($folded) { $sumParts += "Code Signatures Seen:`n$folded" }
    if ($keyOuts.Count -gt 0) { $sumParts += "Key Tool Outputs:`n- " + ($keyOuts -join "`n- ") }
    if ($errsSeen.Count -gt 0) { $sumParts += "Errors Encountered:`n- " + ($errsSeen -join "`n- ") }
    $sumParts += "Next Steps: Continue from the remaining messages below without repeating completed steps."
    $summaryBlock = $sumParts -join "`n"

    # Merge summary into leading system prompt (never inject mid-conversation role='system' which breaks Gemma/Mistral templates!)
    $out = New-Object System.Collections.ArrayList
    $mergedIntoSys = $false
    for ($i = 0; $i -lt $headEnd; $i++) {
        $hc = $cloned[$i]
        if ((-not $mergedIntoSys) -and $hc.role -eq "system") {
            $copySys = @{ role = "system"; content = (([string]$hc.content) + "`n`n" + $summaryBlock).Trim() }
            [void]$out.Add($copySys)
            $mergedIntoSys = $true
        } else {
            [void]$out.Add($hc)
        }
    }
    if (-not $mergedIntoSys) {
        $out.Insert(0, @{ role = "system"; content = $summaryBlock })
    }
    for ($i = $cut; $i -lt $cloned.Count; $i++) { [void]$out.Add($cloned[$i]) }
    $afterCharsFinal = 0; foreach ($ox in $out) { $afterCharsFinal += (Get-MessageWeightChars $ox) }
    if ($CompactionInfo) {
        $CompactionInfo.Value = @{
            compacted       = $true
            clearedTools    = $clearedToolCount
            droppedMessages = $older.Count
            beforeTokens    = [int][Math]::Ceiling($beforeTotalChars / 3.4)
            afterTokens     = [int][Math]::Ceiling($afterCharsFinal / 3.4)
        }
    }
    return @($out.ToArray())
}

# ==============================================================================
# DURABLE SERVER-SIDE AGENT RUNNER (SURVIVES PHONE LOCK / TAB RELOAD!)
# ==============================================================================
function global:Add-AgentRunEvent {
    param($State, $Run, [string]$Type, $Data = @{})
    [System.Threading.Monitor]::Enter($State.AgentRunsLock)
    try {
        # Store live thinking/content directly on $Run (O(1) RAM!) instead of appending O(N^2) delta arrays
        if ($Type -eq "delta") {
            $Run.FinalThinking = [string]$Data.thinking
            $Run.FinalContent = [string]$Data.content
            $Run.LiveStep = [int]$Data.step
            $Run.UpdatedUtc = [DateTime]::UtcNow
            return
        }
        if ($Type -eq "step_start") {
            $Run.FinalThinking = ""
            $Run.FinalContent = ""
            $Run.LiveStep = [int]$Data.step
        }
        $ev = @{ seq = $Run.Events.Count; type = $Type; ts = [DateTime]::UtcNow.ToString("o"); data = $Data }
        [void]$Run.Events.Add($ev)
        $Run.UpdatedUtc = [DateTime]::UtcNow
    } finally { [System.Threading.Monitor]::Exit($State.AgentRunsLock) }
}

function global:Invoke-ExtractTextToolCalls {
    param([string]$Text, [bool]$NativeToolsEnabled = $false)
    if ([string]::IsNullOrWhiteSpace($Text)) { return $null }
    # Always allow explicit <agent_tool>...</agent_tool> tags
    if ($Text -match '<agent_tool>([\s\S]*?)(?:</agent_tool>|$)' -and $Matches[1].Contains('{')) { return $Matches[1].Trim() }
    # When native tools are supported, only extract fenced/raw JSON if the whole response is predominantly a JSON tool block (avoid prose examples!)
    $trimmed = $Text.Trim()
    if ($NativeToolsEnabled -and (-not ($trimmed.StartsWith('{') -or $trimmed.StartsWith('```')))) { return $null }
    $toolNamesRe = '(?:list_dir|glob_files|grep_search|read_file|write_file|patch_file|multi_edit|append_to_file|move_file|delete_file|undo_last_edit|run_powershell|update_plan|update_notes|save_memory|delete_memory|start_background|list_jobs|read_job_log|stop_job|git_status|git_diff|git_checkpoint|index_docs|search_docs|load_skill|export_pdf|web_search|fetch_webpage|open_path|screenshot|mcp_[a-zA-Z0-9_-]+)'
    $fencePat = '```(?:json)?\s*(\{\s*"action"\s*:\s*"' + $toolNamesRe + '"[\s\S]*?\})\s*```'
    if ($Text -match $fencePat) { return $Matches[1].Trim() }
    # Balanced-brace extraction prevents greedy [\s\S]*\} from swallowing trailing prose braces
    $startPat = '\{\s*"action"\s*:\s*"' + $toolNamesRe + '"'
    $m = [regex]::Match($Text, $startPat)
    if ($m.Success) {
        $start = $m.Index; $depth = 0; $inStr = $false; $esc = $false
        for ($i = $start; $i -lt $Text.Length; $i++) {
            $ch = $Text[$i]
            if ($inStr) {
                if ($esc) { $esc = $false } elseif ($ch -eq '\') { $esc = $true } elseif ($ch -eq '"') { $inStr = $false }
            } else {
                if ($ch -eq '"') { $inStr = $true }
                elseif ($ch -eq '{') { $depth++ }
                elseif ($ch -eq '}') {
                    $depth--
                    if ($depth -eq 0) { return $Text.Substring($start, $i - $start + 1).Trim() }
                }
            }
        }
    }
    return $null
}

function global:Test-TextChunkRepetitionLoop {
    param([string]$Text)
    if ([string]::IsNullOrWhiteSpace($Text) -or $Text.Length -lt 320) { return $false }
    $tail = if ($Text.Length -gt 1600) { $Text.Substring($Text.Length - 1600) } else { $Text }
    # Period-agnostic repetition check: test 48-char anchor windows near the tail (catches ANY loop period!)
    foreach ($offsetFromEnd in @(48, 96, 160)) {
        if ($tail.Length -lt ($offsetFromEnd + 48)) { continue }
        $needle = $tail.Substring($tail.Length - $offsetFromEnd, 48)
        if ([string]::IsNullOrWhiteSpace($needle)) { continue }
        $hits = 0; $pos = 0
        while ($pos -le ($tail.Length - 48)) {
            $idx = $tail.IndexOf($needle, $pos, [System.StringComparison]::Ordinal)
            if ($idx -lt 0) { break }
            $hits++; if ($hits -ge 4) { return $true }
            $pos = $idx + 48
        }
    }
    return $false
}

function global:Get-ErrorSignatureLine {
    param([string]$OutputText)
    if ([string]::IsNullOrWhiteSpace($OutputText)) { return "" }
    $lines = $OutputText -split "`r?`n"
    $meaningful = New-Object System.Collections.Generic.List[string]
    $strongHits = New-Object System.Collections.Generic.List[string]
    foreach ($rawLn in $lines) {
        $ln = $rawLn.Trim()
        if (-not $ln) { continue }
        # Skip PowerShell/Python wrapper boilerplate so real root-cause errors don't collide on prefix
        if ($ln -match '^(?:EXITCODE=\d+|\[STDERR\]:?|At line:\d+\s+char:\d+|\+\s*~+|\+\s*CategoryInfo\s*:|\+\s*FullyQualifiedErrorId\s*:|python(?:\.exe)?\s*:\s*Traceback \(most recent call last\):|Traceback \(most recent call last\):|File\s+"[^"]+",\s+line\s+\d+|\.\.\.|~\+)$') { continue }
        if ($ln -match '^\+\s+\S') { continue }
        # Strip leading "python : " or "node : " wrapper prefix from PS 2>&1
        $clean = $ln -replace '^(?:python|python3|node|npm|git|pwsh|powershell)(?:\.exe)?\s*:\s*', ''
        if (-not $clean) { continue }
        [void]$meaningful.Add($clean)
        if ($clean -match '(?i)\b(?:[A-Za-z_]*Error|[A-Za-z_]*Exception|ENOENT|EACCES|EPERM|EADDRINUSE|fatal:|SYNTAX ERROR|FAIL(?:ED)?):') {
            [void]$strongHits.Add($clean)
        }
    }
    $picked = if ($strongHits.Count -gt 0) { $strongHits[$strongHits.Count - 1] }
              elseif ($meaningful.Count -gt 0) { $meaningful[$meaningful.Count - 1] }
              else { ($OutputText -replace '\s+', ' ').Trim() }
    $norm = ($picked -replace '\s+', ' ' -replace '\b\d{4,}\b', '#' -replace '[a-f0-9]{12,}', '<hex>').Trim()
    if ($norm.Length -gt 120) { $norm = $norm.Substring(0, 120) }
    return $norm
}

function global:Invoke-FinalAgentWrapUp {
    param($State, $Run, [array]$Messages, [string]$ModelName, [int]$ContextLimit, $RuntimeOpts, [string]$StopReason)
    if ($Run.CancelRequested) { return "" }
    try {
        Add-AgentRunEvent -State $State -Run $Run -Type "notice" -Data @{ message = "Summarizing findings and answering your question..." }
        $wrapMsgs = New-Object System.Collections.ArrayList
        foreach ($wm in @($Messages)) { [void]$wrapMsgs.Add($wm) }
        $repaired = Repair-ConversationToolSequence -Messages $wrapMsgs.ToArray()
        $compacted = @(Invoke-CompactAgentMessages -Messages $repaired -ContextLimit $ContextLimit -ReserveTokens ([int]($ContextLimit * 0.25)))
        $finalArr = New-Object System.Collections.ArrayList
        foreach ($cm in $compacted) { [void]$finalArr.Add($cm) }
        $wrapGoal = ""
        for ($gi = $compacted.Count - 1; $gi -ge 0; $gi--) {
            if ($compacted[$gi].role -eq "user") {
                $gc = ([string]$compacted[$gi].content -replace '\s+', ' ').Trim()
                if ($gc -and $gc -notmatch '^\[(?:RESULT |Tool |Ollama tool parser|Before concluding:|Step \d+/|Goal check)') {
                    $wrapGoal = if ($gc.Length -gt 500) { $gc.Substring(0, 500) + "..." } else { $gc }
                    break
                }
            }
        }
        $goalLine = if ($wrapGoal) { "`nOriginal latest question to answer: `"$wrapGoal`"" } else { "" }
        [void]$finalArr.Add(@{
            role = "user"
            content = "STOP calling tools now ($StopReason). Do NOT output JSON or tool calls.$goalLine`nWrite a direct answer to the user's question based strictly on what you actually observed or completed above. Start with the answer first, then briefly list what succeeded and what failed or stayed unfinished."
        })
        if ($ModelName -match '^provider:([^:]+):(.+)$' -and (Get-Command Get-ProviderById -ErrorAction SilentlyContinue) -and (Get-Command Invoke-CloudProviderSseCore -ErrorAction SilentlyContinue)) {
            $wpId = $Matches[1]; $wpModel = $Matches[2]
            $wpProv = Get-ProviderById -State $State -ProviderId $wpId -MaskSecrets $false
            if ($wpProv -and $wpProv.enabled) {
                $wpRes = Invoke-CloudProviderSseCore -State $State -Provider $wpProv -ModelId $wpModel -Messages @($finalArr.ToArray()) -Temperature 0.3 -ThinkEnabled $false -OwnerScope "admin" -Run $Run -RuntimeOpts $RuntimeOpts
                if ($wpRes -and $wpRes.Content) { return ([string]$wpRes.Content).Trim() }
            }
            return ""
        }
        $wOpts = @{ num_ctx = $ContextLimit; num_predict = 1200; temperature = 0.3 }
        if ($RuntimeOpts) {
            if ($RuntimeOpts.numGpu -ge 0) { $wOpts.num_gpu = [int]$RuntimeOpts.numGpu }
            if ($RuntimeOpts.numThread -gt 0) { $wOpts.num_thread = [int]$RuntimeOpts.numThread }
        }
        $wPay = @{ model = $ModelName; messages = @($finalArr.ToArray()); options = $wOpts; stream = $false }
        if ($ModelName -match 'qwen3|deepseek-r1|gemma4|think|qwq|magistral') { $wPay.think = $false }
        if ($RuntimeOpts -and $RuntimeOpts.keepAlive) {
            if ($RuntimeOpts.keepAlive -eq "-1") { $wPay.keep_alive = -1 }
            elseif ($RuntimeOpts.keepAlive -eq "0") { $wPay.keep_alive = 0 }
            else { $wPay.keep_alive = [string]$RuntimeOpts.keepAlive }
        }
        $olBaseW = if (Get-Command Get-OllamaBaseUrl -ErrorAction SilentlyContinue) { Get-OllamaBaseUrl -State $State } else { "http://127.0.0.1:11434" }
        $pb = [System.Text.Encoding]::UTF8.GetBytes((ConvertTo-JsonLarge -InputObject $wPay))
        $req = [System.Net.HttpWebRequest]::Create("$olBaseW/api/chat")
        $req.Method = "POST"; $req.ContentType = "application/json; charset=utf-8"
        $req.Timeout = 90000; $req.ReadWriteTimeout = 60000
        $rs = $req.GetRequestStream(); $rs.Write($pb, 0, $pb.Length); $rs.Close()
        $resp = $req.GetResponse()
        $rdr = New-Object System.IO.StreamReader($resp.GetResponseStream(), [System.Text.Encoding]::UTF8)
        try {
            $raw = $rdr.ReadToEnd()
            $j = ConvertFrom-JsonLarge -JsonText $raw
            if ($j -and $j["message"] -and $j["message"]["content"]) {
                return ([string]$j["message"]["content"]).Trim()
            }
        } finally { $rdr.Close(); $resp.Close() }
    } catch {}
    return ""
}

function global:Invoke-ExecuteServerAgentLoop {
    param($State, $Run)
    $modelName = [string]$Run.Model
    $modeNorm = ([string]$Run.AgentMode -replace '\s+', '').ToLowerInvariant()
    if ($modeNorm -notin @("plan","confirm","turbo")) { $modeNorm = "confirm" }
    $rawMaxSteps = if ($null -ne $Run.MaxSteps) { [int]$Run.MaxSteps } else { 150 }
    $isUnlimited = ($rawMaxSteps -eq 0)
    $maxSteps = if ($isUnlimited) { 0 } else { [Math]::Max(5, [Math]::Min(300, $rawMaxSteps)) }
    if ($isUnlimited -and (Get-Command Test-IsBillableCloudModelId -ErrorAction SilentlyContinue) -and (Test-IsBillableCloudModelId -ModelId $modelName)) {
        $isUnlimited = $false
        $maxSteps = 50
        $Run.MaxSteps = 50
        $Run.CloudAutoCapped = $true
        Add-AgentRunEvent -State $State -Run $Run -Type "notice" -Data @{ message = "Unlimited mode auto-capped to 50 steps for billable cloud model ($modelName) to protect API credits." }
    }
    $hardSafetyCap = 1000
    $noProgressSteps = 0
    $noProgressLimit = 18
    $chatId = if ($Run.ChatId) { [string]$Run.ChatId } else { "default" }
    $remoteIp = if ($Run.RemoteIp) { [string]$Run.RemoteIp } else { "127.0.0.1" }
    $isLocal = [bool]$Run.IsLocal

    $sysProf = Get-SystemHardwareProfile -State $State
    # Reuse cached /api/tags + digest-keyed /api/show metadata so modelMaxCtx, supportsThink, supportsTools & vision are exact!
    $availAll = if (Get-Command Get-AvailableModels -ErrorAction SilentlyContinue) { Get-AvailableModels -State $State -AllowUncensored $true } else { $null }
    $activeMeta = if ($availAll -and $availAll.models) { $availAll.models | Where-Object { $_.id -eq $modelName } | Select-Object -First 1 } else { $null }
    $modelCtxLimit = if ($activeMeta -and $activeMeta.ctx -gt 0) { [int]$activeMeta.ctx }
                     elseif ($sysProf.defaultCtx) { [int]$sysProf.defaultCtx } else { 12288 }
    if ($modelName -match '^provider:local-llama-server:' -and (Get-Command Get-LlamaServerRuntimeInfo -ErrorAction SilentlyContinue)) {
        try {
            $lsCtx = Get-LlamaServerRuntimeInfo -State $State
            if ($lsCtx -and $lsCtx.actualCtxSize -ge 2048) { $modelCtxLimit = [int]$lsCtx.actualCtxSize }
        } catch {}
    } elseif ($modelName -match '^provider:local-llama-server:' -and (Get-Command Get-LlamaServerStatus -ErrorAction SilentlyContinue)) {
        try {
            $lsCtx = Get-LlamaServerStatus -State $State
            if ($lsCtx -and $lsCtx.actualCtxSize -ge 2048) { $modelCtxLimit = [int]$lsCtx.actualCtxSize }
        } catch {}
    }
    if ($Run.RequestedNumCtx -gt 0) {
        $hardMax = if ($activeMeta -and $activeMeta.modelMaxCtx -gt 0) { [Math]::Min([int]$activeMeta.modelMaxCtx, 131072) } else { 65536 }
        $adminMaxCtx = [Math]::Max($modelCtxLimit, $hardMax)
        $modelCtxLimit = [Math]::Max(2048, [Math]::Min($adminMaxCtx, [int]$Run.RequestedNumCtx))
    }

    $nativeToolsSupported = if ($activeMeta -and $null -ne $activeMeta.supportsTools) { [bool]$activeMeta.supportsTools } else { $true }
    $supportsThink = if ($activeMeta -and $null -ne $activeMeta.supportsThink) { [bool]$activeMeta.supportsThink }
                     else { ($modelName -match 'qwen3|deepseek-r1|gpt-oss|gemma4|think|qwq|magistral') -and ($modelName -notmatch 'qwen2\.5-coder|qwen25-coder|ministral') }
    $targetHasVision = if ($activeMeta -and $null -ne $activeMeta.vision) { [bool]$activeMeta.vision }
                       else { ($modelName -match 'vl|vision|gemma3:(4|12|27)b|gemma4|llava|minicpm-v|pixtral|qwen3\.5|moondream|llama4') }
    $isGptOss = ($modelName -match 'gpt-oss')
    $wantThink = ($supportsThink -and ($Run.ThinkMode -in @("on","expanded","deep") -or [bool]$Run.ThinkEnabled))

    $messages = New-Object System.Collections.ArrayList
    foreach ($im in @($Run.InitialMessages)) {
        if ($im -and $im.role) {
            $item = @{ role = [string]$im.role; content = [string]$im.content }
            if ($im.tool_name) { $item.tool_name = [string]$im.tool_name }
            if ($im.tool_call_id) { $item.tool_call_id = [string]$im.tool_call_id }
            if ($im.tool_calls) { $item.tool_calls = @($im.tool_calls) }
            if ($im.images -and @($im.images).Count -gt 0) { $item.images = @($im.images) }
            [void]$messages.Add($item)
        }
    }

    $recentHashes = New-Object System.Collections.Generic.List[string]
    $recentErrorSigs = New-Object System.Collections.Generic.List[string]
    $readFileCache = @{}
    $latestUserGoal = ""
    for ($ugi = $messages.Count - 1; $ugi -ge 0; $ugi--) {
        if ($messages[$ugi].role -eq "user") {
            $ugc = ([string]$messages[$ugi].content -replace '\s+', ' ').Trim()
            if ($ugc -and $ugc -notmatch '^\[(?:RESULT |Tool |Ollama tool parser)') {
                $latestUserGoal = if ($ugc.Length -gt 280) { $ugc.Substring(0, 280) + "..." } else { $ugc }
                break
            }
        }
    }
    $consecutiveMistakes = 0
    $maxConsecutiveMistakes = 4
    $truncationRetries = 0
    $validationRetries = 0
    $nudgedOnce = $false
    $editedCleanFiles = @{}
    $dirtyExecFiles = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
    $verifyNudged = $false
    $forceTextToolsOnce = $false
    $escalateThinkOnce = $false
    $escalateThinkCooldown = 0
    $skipThinkThisStep = $false
    $allowInSession = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
    $lastCtxWarnPct = -100

    # Load optional enabled HTTP MCP servers once per run (never hangs if offline)
    $mcpBundle = Get-McpActiveToolMap -State $State
    $mcpToolMap = $mcpBundle.Map
    $combinedTools = @($global:AgentToolsSchemaV2)
    if ($mcpBundle.Schemas -and $mcpBundle.Schemas.Count -gt 0) { $combinedTools += @($mcpBundle.Schemas) }
    foreach ($mn in @($mcpBundle.Notices)) {
        Add-AgentRunEvent -State $State -Run $Run -Type "notice" -Data @{ message = [string]$mn }
    }

    try {
        for ($step = 1; ($isUnlimited -and $step -le $hardSafetyCap) -or ((-not $isUnlimited) -and $step -le $maxSteps); $step++) {
            if ($Run.CancelRequested) {
                $Run.Status = "cancelled"
                Add-AgentRunEvent -State $State -Run $Run -Type "status" -Data @{ status = "cancelled"; message = "Cancelled by user." }
                return
            }

            Add-AgentRunEvent -State $State -Run $Run -Type "step_start" -Data @{ step = $step; maxSteps = $maxSteps }

            # Vision auto-routing if images/screenshots are present in recent turns and active model lacks vision
            $stepModel = $modelName
            $stepToolsOk = $nativeToolsSupported
            $stepThinkOk = $supportsThink
            $stepHasImgs = $false
            foreach ($mm in $messages) { if ($mm.images -and @($mm.images).Count -gt 0) { $stepHasImgs = $true; break } }
            if ($stepHasImgs -and (-not $targetHasVision) -and $availAll -and $availAll.models) {
                $vm = $availAll.models | Where-Object { $_.vision -eq $true } | Select-Object -First 1
                if ($vm -and $vm.id) {
                    $stepModel = [string]$vm.id
                    $stepToolsOk = [bool]$vm.supportsTools
                    $stepThinkOk = [bool]$vm.supportsThink
                }
            }
            if ($forceTextToolsOnce) {
                $stepToolsOk = $false
                $forceTextToolsOnce = $false
            }

            # Scope active tools per step (Turn Contract Smart Auto / All On / Custom) to prevent bloat on smaller local models!
            $scoped = Get-ScopedAgentToolsBundle -State $State -WorkDir ([string]$Run.WorkDir) -Messages $messages.ToArray() -McpSchemas $mcpBundle.Schemas -ModelName ([string]$Run.Model) -CtxLimit ([int]$modelCtxLimit)
            $stepToolSchemas = $scoped.Schemas
            $Run.AllowedToolNames = $scoped.AllowedNames
            $Run.TurnContract = @{
                profile        = [string]$scoped.Profile
                activeGroups   = @($scoped.ActiveGroups)
                toolCount      = [int]$scoped.Schemas.Count
                estTokens      = [int]$scoped.EstTokens
                compactApplied = [bool]$scoped.CompactApplied
            }

            # Build per-step dynamic system prompt + boundary-aligned compaction
            $dynPrompt = Get-DynamicAgentSystemPromptV2 -State $State -AgentMode $modeNorm -UseNativeTools $stepToolsOk -Step $step -MaxSteps $maxSteps -WorkDirOverride ([string]$Run.WorkDir) -LockToWorkDir ([bool]$Run.LockToWorkDir) -ChatId $chatId -ActiveToolNames $scoped.Names
            $reqMsgs = New-Object System.Collections.ArrayList
            $userSys = if ($Run.UserSystemPrompt) { [string]$Run.UserSystemPrompt } else { "" }
            $fullSys = if ($userSys) { "$userSys`n`n$dynPrompt" } else { $dynPrompt }
            [void]$reqMsgs.Add(@{ role = "system"; content = $fullSys })
            foreach ($mm in $messages) { if ($mm.role -ne "system") { [void]$reqMsgs.Add($mm) } }
            $repairedForStep = @(Repair-ConversationToolSequence -Messages $reqMsgs.ToArray())
            $agentCompInfo = $null
            $preCtxBd = $null
            if (Get-Command Get-PromptContextBreakdown -ErrorAction SilentlyContinue) {
                $preCtxBd = Get-PromptContextBreakdown -Messages $repairedForStep -ToolSchemas $(if ($stepToolsOk) { $stepToolSchemas } else { @() }) -ContextLimit $modelCtxLimit -ToolTokensOverride $(if ($stepToolsOk) { [int]$scoped.EstTokens } else { 0 })
            }
            $preparedMsgs = @(Invoke-CompactAgentMessages -Messages $repairedForStep -ContextLimit $modelCtxLimit -ReserveTokens ([int]($modelCtxLimit * 0.20)) -CompactionInfo ([ref]$agentCompInfo))
            $stepWasCompacted = [bool]($agentCompInfo -and $agentCompInfo.compacted)
            $stepPrePct = if ($preCtxBd) { [int]$preCtxBd.pct } else { 0 }
            if ($stepWasCompacted -or ($stepPrePct -ge 80 -and ($stepPrePct - $lastCtxWarnPct) -ge 10)) {
                $lastCtxWarnPct = $stepPrePct
                $sevA = if ($stepWasCompacted -or $stepPrePct -ge 95) { "critical" } else { "warning" }
                $bdA = if ($preCtxBd) {
                    @{ system = [int]$preCtxBd.systemTokens; history = [int]$preCtxBd.historyTokens; rag = [int]$preCtxBd.ragTokens; tools = [int]$preCtxBd.toolTokens }
                } else {
                    @{ system = 0; history = 0; rag = 0; tools = $(if ($stepToolsOk) { [int]$scoped.EstTokens } else { 0 }) }
                }
                Add-AgentRunEvent -State $State -Run $Run -Type "context_warning" -Data @{
                    severity        = $sevA
                    compacted       = $stepWasCompacted
                    clearedTools    = if ($agentCompInfo) { [int]$agentCompInfo.clearedTools } else { 0 }
                    droppedMessages = if ($agentCompInfo) { [int]$agentCompInfo.droppedMessages } else { 0 }
                    estTokens       = if ($preCtxBd) { [int]$preCtxBd.totalTokens } elseif ($agentCompInfo) { [int]$agentCompInfo.beforeTokens } else { 0 }
                    afterTokens     = if ($agentCompInfo -and $agentCompInfo.afterTokens -gt 0) { [int]$agentCompInfo.afterTokens } else { 0 }
                    contextLimit    = [int]$modelCtxLimit
                    pct             = $stepPrePct
                    breakdown       = $bdA
                    step            = $step
                }
            }

            # Transient recency-anchored reminder (never persisted in $messages -> zero bloat!):
            # - Final-stretch countdown lets the model finish cleanly with its own answer before hard stop
            # - Periodic goal anchor prevents attention drift on 10+ step runs
            if ($latestUserGoal) {
                $anchorText = ""
                if ($isUnlimited) {
                    if ($step -ge 10 -and (($step % 8) -eq 0)) {
                        $anchorText = "[Goal check at step $step (Unlimited): stay focused on the user's latest question: $latestUserGoal]"
                    }
                } else {
                    $stepsLeft = $maxSteps - $step
                    if ($maxSteps -ge 6 -and $stepsLeft -le 1) {
                        $anchorText = "[Step $step/${maxSteps}: final stretch. Wrap up now, avoid starting new exploration, and answer this user question directly: $latestUserGoal]"
                    } elseif ($step -ge 10 -and (($step % 8) -eq 0)) {
                        $anchorText = "[Goal check at step $step/${maxSteps}: stay focused on the user's latest question: $latestUserGoal]"
                    }
                }
                if ($anchorText) {
                    $prepList = New-Object System.Collections.ArrayList
                    foreach ($pmItem in $preparedMsgs) { [void]$prepList.Add($pmItem) }
                    [void]$prepList.Add(@{ role = "user"; content = $anchorText })
                    $preparedMsgs = @($prepList.ToArray())
                }
            }

            # Auto-escalate thinking mode for 1 retry step after 2 consecutive failures (unless previous step just broke a think loop)
            $stepWantThink = ($stepThinkOk -and (-not $skipThinkThisStep) -and ($wantThink -or $escalateThinkOnce))
            $skipThinkThisStep = $false
            $usedEscalationThisStep = $escalateThinkOnce
            $escalateThinkOnce = $false

            # Build Ollama /api/chat streaming payload (counting both content & tool_calls JSON in prompt estimate!)
            $promptChars = 0
            foreach ($pm in $preparedMsgs) {
                $promptChars += ([string]$pm.content).Length
                if ($pm.tool_calls) { try { $promptChars += (ConvertTo-JsonLarge -InputObject $pm.tool_calls).Length } catch { $promptChars += 256 } }
            }
            $estTok = [int][Math]::Ceiling($promptChars / 3.4) + $(if ($stepToolsOk) { $scoped.EstTokens } else { 400 })
            $safeNumPred = [Math]::Max(1024, [Math]::Min($(if ($modelCtxLimit -le 12288) { 6144 } else { 8192 }), $modelCtxLimit - $estTok - 256))
            $opts = @{ num_ctx = $modelCtxLimit; num_predict = $safeNumPred }
            if ((-not $stepWantThink) -and ($stepModel -match 'qwen3')) { $opts.temperature = 0.7; $opts.top_p = 0.8; $opts.top_k = 20; $opts.repeat_penalty = 1.0 }
            $rtCfgA = if (Get-Command Get-ServerSettings -ErrorAction SilentlyContinue) { (Get-ServerSettings -State $State).runtimeOpts } else { $null }
            if ($rtCfgA) {
                if ($rtCfgA.numGpu -ge 0) { $opts.num_gpu = [int]$rtCfgA.numGpu }
                if ($rtCfgA.numThread -gt 0) { $opts.num_thread = [int]$rtCfgA.numThread }
                if ($null -ne $rtCfgA.topP) { $opts.top_p = [double]$rtCfgA.topP }
                if ($null -ne $rtCfgA.topK) { $opts.top_k = [int]$rtCfgA.topK }
                if ($null -ne $rtCfgA.repeatPenalty) { $opts.repeat_penalty = [double]$rtCfgA.repeatPenalty }
                if ($null -ne $rtCfgA.minP) { $opts.min_p = [double]$rtCfgA.minP }
                if ($null -ne $rtCfgA.seed) { $opts.seed = [int]$rtCfgA.seed }
            }
            if ($Run.Temperature -ne $null) { $opts.temperature = [double]$Run.Temperature }

            $olPayload = @{ model = $stepModel; messages = $preparedMsgs; options = $opts; stream = $true }
            if ($rtCfgA -and $rtCfgA.keepAlive) {
                if ($rtCfgA.keepAlive -eq "-1") { $olPayload.keep_alive = -1 }
                elseif ($rtCfgA.keepAlive -eq "0") { $olPayload.keep_alive = 0 }
                else { $olPayload.keep_alive = [string]$rtCfgA.keepAlive }
            }
            if ($stepThinkOk) { $olPayload.think = if ($stepModel -match 'gpt-oss') { if ($stepWantThink) { $true } else { "low" } } else { $stepWantThink } }
            if ($stepToolsOk -and $stepToolSchemas.Count -gt 0) { $olPayload.tools = $stepToolSchemas }

            $reqId = "run_$($Run.Id)_s$step"
            $cancelledBeforeStart = $false
            [System.Threading.Monitor]::Enter($State.AgentRunsLock)
            try {
                if ($Run.CancelRequested) { $cancelledBeforeStart = $true } else { $Run.ActiveRequestId = $reqId }
            } finally { [System.Threading.Monitor]::Exit($State.AgentRunsLock) }
            if ($cancelledBeforeStart) {
                $Run.Status = "cancelled"
                Add-AgentRunEvent -State $State -Run $Run -Type "status" -Data @{ status = "cancelled"; message = "Cancelled by user." }
                return
            }

            $partialThink = New-Object System.Text.StringBuilder
            $partialText = New-Object System.Text.StringBuilder
            $partialToolCalls = New-Object System.Collections.ArrayList
            $doneReason = ""
            $evalCount = 0; $evalDur = 0
            $thinkChunks = 0; $textChunks = 0; $brokeThinkLoop = $false; $brokeThinkReason = ""; $brokeTextLoop = $false
            $thinkCharCap = if ($modelCtxLimit -le 8192) { 8000 } else { 16000 }
            $thinkChunkCap = if ($modelCtxLimit -le 8192) { 2000 } else { 4000 }
            $httpReq = $null; $resp = $null; $rdr = $null
            $toolParseRecover = $false
            $toolParseErrMsg = ""
            $stepAttempts = 0; $stepCtxCur = $modelCtxLimit; $stepToolsCur = $stepToolsOk; $stepDoneHttp = $false

            # Cloud / multi-provider routing when model ID is provider:<id>:<model>
            if ($stepModel -match '^provider:([^:]+):(.+)$' -and (Get-Command Invoke-CloudAgentTurn -ErrorAction SilentlyContinue)) {
                $cProvId = $Matches[1]; $cModelId = $Matches[2]
                $cProv = Get-ProviderById -State $State -ProviderId $cProvId -MaskSecrets $false
                if (-not $cProv -or -not $cProv.enabled) {
                    throw [System.Exception]::new("Cloud provider '$cProvId' not found or disabled.")
                }
                try {
                    $cRes = Invoke-CloudAgentTurn -State $State -Provider $cProv -ModelId $cModelId -Messages $preparedMsgs -ToolSchemas $(if ($stepToolsOk) { $stepToolSchemas } else { @() }) -Temperature $Run.Temperature -ThinkEnabled $stepWantThink -RequestId $reqId -Run $Run -Step $step
                    if ($cRes.Thinking) { [void]$partialThink.Append([string]$cRes.Thinking) }
                    if ($cRes.Content) { [void]$partialText.Append([string]$cRes.Content) }
                    foreach ($tc in @($cRes.ToolCalls)) { [void]$partialToolCalls.Add($tc) }
                    $doneReason = [string]$cRes.DoneReason
                    $evalCount = [int]$cRes.EvalCount
                    $evalDur = [int64]$cRes.EvalDur
                    if ($cRes.PromptEvalCount -gt 0) { $Run.PromptEvalCount = [int]$cRes.PromptEvalCount }
                    if ($cRes.CacheTokens -gt 0) { $Run.CacheTokens = [int]$cRes.CacheTokens }
                    $stepDoneHttp = $true
                } catch {
                    if ($Run.CancelRequested) {
                        $Run.Status = "cancelled"
                        Add-AgentRunEvent -State $State -Run $Run -Type "status" -Data @{ status = "cancelled"; message = "Cancelled by user." }
                        return
                    }
                    throw
                }
            }

            $pb = if (-not $stepDoneHttp) { [System.Text.Encoding]::UTF8.GetBytes((ConvertTo-JsonLarge -InputObject $olPayload)) } else { [byte[]]@() }
            while (-not $stepDoneHttp) {
                $stepAttempts++
                $httpReq = $null; $resp = $null; $rdr = $null
                $gotAnyChunk = $false
                try {
                    if ($stepAttempts -gt 1) {
                        $estTokR = [int][Math]::Ceiling($promptChars / 3.4) + $(if ($stepToolsCur) { $scoped.EstTokens } else { 400 })
                        $safePredR = [Math]::Max(512, [Math]::Min($(if ($stepCtxCur -le 12288) { 4096 } else { 6144 }), $stepCtxCur - $estTokR - 256))
                        $optsR = @{ num_ctx = $stepCtxCur; num_predict = $safePredR }
                        if ((-not $stepWantThink) -and ($stepModel -match 'qwen3')) { $optsR.temperature = 0.7; $optsR.top_p = 0.8; $optsR.top_k = 20; $optsR.repeat_penalty = 1.0 }
                        if ($Run.Temperature -ne $null) { $optsR.temperature = [double]$Run.Temperature }
                        $olPayloadR = @{ model = $stepModel; messages = $preparedMsgs; options = $optsR; stream = $true }
                        if ($stepThinkOk) { $olPayloadR.think = if ($stepModel -match 'gpt-oss') { if ($stepWantThink) { $true } else { "low" } } else { $stepWantThink } }
                        if ($stepToolsCur -and $stepToolSchemas.Count -gt 0) { $olPayloadR.tools = $stepToolSchemas }
                        $pb = [System.Text.Encoding]::UTF8.GetBytes((ConvertTo-JsonLarge -InputObject $olPayloadR))
                    }
                    $olBaseAg = if (Get-Command Get-OllamaBaseUrl -ErrorAction SilentlyContinue) { Get-OllamaBaseUrl -State $State } else { "http://127.0.0.1:11434" }
                    $httpReq = [System.Net.HttpWebRequest]::Create("$olBaseAg/api/chat")
                    $httpReq.Method = "POST"; $httpReq.ContentType = "application/json; charset=utf-8"
                    $httpReq.Timeout = 240000; $httpReq.ReadWriteTimeout = 180000
                    if (-not (Register-ActiveChatStream -State $State -RequestId $reqId -HttpRequest $httpReq)) {
                        throw [System.OperationCanceledException]::new("Cancelled.")
                    }
                    $rs = $httpReq.GetRequestStream(); $rs.Write($pb, 0, $pb.Length); $rs.Close()
                    $resp = $httpReq.GetResponse()
                    Record-ModelLoadOutcome -State $State -ModelName $stepModel -Status "loaded" -ErrorText ""
                    $rdr = New-Object System.IO.StreamReader($resp.GetResponseStream(), [System.Text.Encoding]::UTF8)

                    $lastEmit = [DateTime]::UtcNow
                    while (-not $rdr.EndOfStream) {
                        if ($Run.CancelRequested) { try { $httpReq.Abort() } catch {}; break }
                        $ln = $rdr.ReadLine()
                        if ([string]::IsNullOrWhiteSpace($ln)) { continue }
                        # Use ConvertFrom-JsonLarge (plain Dictionary/object[]) so nested tool args NEVER wrap in PSCustomObject (fixes C1 circular-ref crash!)
                        $ck = $null; try { $ck = ConvertFrom-JsonLarge -JsonText $ln } catch { continue }
                        if ($null -eq $ck) { continue }
                        if ($ck["error"]) { throw [System.Exception]::new([string]$ck["error"]) }
                        $gotAnyChunk = $true
                        $tDelta = ""; $cDelta = ""
                        $msgDict = $ck["message"]
                        if ($msgDict -is [System.Collections.IDictionary]) {
                            if ($msgDict["thinking"]) { $tDelta = [string]$msgDict["thinking"]; [void]$partialThink.Append($tDelta); $thinkChunks++ }
                            if ($msgDict["content"]) { $cDelta = [string]$msgDict["content"]; [void]$partialText.Append($cDelta); $textChunks++ }
                            if ($msgDict["tool_calls"] -and @($msgDict["tool_calls"]).Count -gt 0) {
                                foreach ($tc in @($msgDict["tool_calls"])) { [void]$partialToolCalls.Add($tc) }
                            }
                        }
                        # Thinking repetition loop breaker + scaled thinking budget cap (distinguishes budget cap vs actual repetition!)
                        if ($tDelta -and $partialText.Length -eq 0 -and $partialToolCalls.Count -eq 0) {
                            if (($thinkChunks -ge $thinkChunkCap) -or ($partialThink.Length -ge $thinkCharCap)) {
                                $brokeThinkLoop = $true; $brokeThinkReason = "cap"; try { $httpReq.Abort() } catch {}; break
                            }
                            if (($thinkChunks % 24 -eq 0) -and (Test-ThinkingRepetitionLoop -ThinkText $partialThink.ToString())) {
                                $brokeThinkLoop = $true; $brokeThinkReason = "repeat"; try { $httpReq.Abort() } catch {}; break
                            }
                        }
                        if ($cDelta -and ($textChunks % 20 -eq 0) -and (Test-TextChunkRepetitionLoop -Text $partialText.ToString())) {
                            $brokeTextLoop = $true; try { $httpReq.Abort() } catch {}; break
                        }

                        $isDone = [bool]$ck["done"]
                        if ($isDone) {
                            $doneReason = [string]$ck["done_reason"]
                            if ($null -ne $ck["eval_count"]) { $evalCount = [int]$ck["eval_count"] }
                            if ($null -ne $ck["eval_duration"]) { $evalDur = [int64]$ck["eval_duration"] }
                            if ($null -ne $ck["prompt_eval_count"] -and [int]$ck["prompt_eval_count"] -gt 0) { $Run.PromptEvalCount = [int]$ck["prompt_eval_count"] }
                        }
                        if ($tDelta -or $cDelta -or $isDone) {
                            $nowE = [DateTime]::UtcNow
                            if ($isDone -or ($nowE - $lastEmit).TotalMilliseconds -ge 65) {
                                $lastEmit = $nowE
                                Add-AgentRunEvent -State $State -Run $Run -Type "delta" -Data @{ thinking = $partialThink.ToString(); content = $partialText.ToString(); step = $step }
                            }
                        }
                    }
                    $stepDoneHttp = $true
                } catch {
                    if ($brokeThinkLoop -or $brokeTextLoop) {
                        $stepDoneHttp = $true
                    } else {
                        $isCanc = $Run.CancelRequested
                        $curEx = $_.Exception; $d = 0
                        while (-not $isCanc -and $curEx -and $d -lt 8) {
                            if ($curEx -is [System.OperationCanceledException]) { $isCanc = $true; break }
                            if ($curEx -is [System.Net.WebException] -and $curEx.Status -eq [System.Net.WebExceptionStatus]::RequestCanceled) { $isCanc = $true; break }
                            $curEx = $curEx.InnerException; $d++
                        }
                        if ($isCanc) {
                            $Run.Status = "cancelled"
                            Add-AgentRunEvent -State $State -Run $Run -Type "status" -Data @{ status = "cancelled"; message = "Cancelled by user." }
                            return
                        }
                        $ei = Get-WebExceptionDetails -Exception $_.Exception
                        # Self-heal mid-stream Ollama tool-call JSON parse errors (e.g. gpt-oss / qwen3 malformed quote) instead of killing the run!
                        if ($ei.Message -match 'error parsing tool call|invalid character .* after object key|invalid character .* in string|unexpected end of JSON|cannot unmarshal .* tool') {
                            $toolParseRecover = $true
                            $toolParseErrMsg = $ei.Message
                            $stepDoneHttp = $true
                            Start-Sleep -Milliseconds 450
                            break
                        }
                        # Self-heal transient Ollama HTTP 500/502/503 or slow prompt-eval ReadLine/transport timeouts before emitting real output
                        $isTransientTimeout = ($ei.StatusCode -eq 0 -and $ei.Message -match '(?i)timeout|timed out|ReadLine|transport|ligação de transporte|não respondeu|forcibly closed|connection reset')
                        if ($partialToolCalls.Count -eq 0 -and $partialText.Length -eq 0 -and $stepAttempts -le 2 -and ($ei.StatusCode -in @(500, 502, 503) -or $ei.Message -match '500|503|runner|terminated|busy' -or $isTransientTimeout)) {
                            $waitMs = if ($stepAttempts -eq 1) { 1500 } else { 2500 }
                            $stepCtxCur = [Math]::Max(4096, [int]($stepCtxCur * $(if ($isTransientTimeout) { 0.80 } else { 0.72 })))
                            if ($stepAttempts -eq 2 -and $stepToolsCur) { $stepToolsCur = $false }
                            $modelCtxLimit = $stepCtxCur
                            $retryWhy = if ($isTransientTimeout) { "Ollama stream timed out" } else { "Ollama returned HTTP $($ei.StatusCode)" }
                            Add-AgentRunEvent -State $State -Run $Run -Type "notice" -Data @{ message = "$retryWhy, retrying with safer context ($stepCtxCur)..." }
                            Start-Sleep -Milliseconds $waitMs
                            continue
                        }
                        Record-ModelLoadOutcome -State $State -ModelName $stepModel -Status "failed" -ErrorText $ei.Message
                        throw [System.Exception]::new("Ollama error (HTTP $($ei.StatusCode)): $($ei.Message)")
                    }
                } finally {
                    Unregister-ActiveChatStream -State $State -RequestId $reqId
                    if ($httpReq) { try { $httpReq.Abort() } catch {} }
                    if ($rdr) { try { $rdr.Close() } catch {} }
                    if ($resp) { try { $resp.Close() } catch {} }
                }
            }

            if ($Run.CancelRequested) {
                $Run.Status = "cancelled"
                Add-AgentRunEvent -State $State -Run $Run -Type "status" -Data @{ status = "cancelled"; message = "Cancelled by user." }
                return
            }

            if ($toolParseRecover) {
                $validationRetries++
                $forceTextToolsOnce = $true
                Add-AgentRunEvent -State $State -Run $Run -Type "notice" -Data @{ message = "Malformed tool call JSON from model — falling back to tolerant tool mode ($validationRetries/3)..." }
                if ($validationRetries -ge 3) {
                    $Run.FinalContent = "$($partialText.ToString().Trim())`n`n*(Stopped: model repeatedly emitted invalid tool call JSON — $toolParseErrMsg)*".Trim()
                    $Run.Status = "done"
                    break
                }
                [void]$messages.Add(@{ role = "user"; content = "[Ollama tool parser rejected your tool call JSON: $toolParseErrMsg. Retry now using <agent_tool>{`"action`":`"...`",...}</agent_tool> with properly escaped quotes/backslashes (or split large writes into smaller pieces).]" })
                continue
            }

            if ($brokeThinkLoop) {
                # Skip thinking ONLY for this retry step (do NOT permanently disable thinking for the whole run!)
                $skipThinkThisStep = $true
                # Let llama-server cleanly release slot 0 after HTTP Abort before next step
                Start-Sleep -Milliseconds 650
                $thinkNotice = if ($brokeThinkReason -eq "cap") {
                    "Thinking budget reached ($thinkCharCap chars), switching this step to direct execution."
                } else {
                    "Repetitive thinking detected, switching this step to direct execution."
                }
                Add-AgentRunEvent -State $State -Run $Run -Type "notice" -Data @{ message = $thinkNotice }
                continue
            }
            if ($brokeTextLoop) {
                $Run.FinalContent = ($partialText.ToString() + "`n`n*(Stopped automatically: repetitive text loop detected.)*").Trim()
                $Run.Status = "done"
                Add-AgentRunEvent -State $State -Run $Run -Type "notice" -Data @{ message = "Repetitive text loop stopped automatically." }
                break
            }

            $thinkStr = $partialThink.ToString()
            $replyStr = $partialText.ToString()
            $speedStr = if ($evalDur -gt 0) { ([Math]::Round(($evalCount / ($evalDur / 1e9)), 1)).ToString([System.Globalization.CultureInfo]::InvariantCulture) } else { "" }
            if ($speedStr) { $Run.LastSpeed = $speedStr }
            $Run.FinalThinking = $thinkStr
            $Run.FinalContent = $replyStr

            # Guard against truncated finish_reason === "length" for BOTH native and fallback text tool calls (OpenCode pattern)
            $looksTruncatedTextTool = ($doneReason -eq "length" -and $partialToolCalls.Count -eq 0 -and ($replyStr -match '<agent_tool>|\{\s*"action"\s*:'))
            if (($doneReason -eq "length" -and $partialToolCalls.Count -gt 0) -or $looksTruncatedTextTool) {
                $truncationRetries++
                $msg = if ($truncationRetries -ge 2) { $global:AgentRetryDirectives.TruncationLoop } else { "[Tool call truncated due to token limit. Split your write/edit into smaller calls.]" }
                [void]$messages.Add(@{ role = "user"; content = $msg })
                Add-AgentRunEvent -State $State -Run $Run -Type "notice" -Data @{ message = "Truncated tool call rejected — instructing model to split payload." }
                if ($truncationRetries -ge 3) {
                    $Run.FinalContent = "$replyStr`n`n*(Stopped: repeated truncated tool calls.)*".Trim()
                    break
                }
                continue
            }

            # Parse native tool calls (preserving IDs + malformed JSON feedback) or fallback text tool call
            $parsedCalls = New-Object System.Collections.ArrayList
            $usedNative = $false
            $parseErrors = New-Object System.Collections.ArrayList
            if ($partialToolCalls.Count -gt 0) {
                $usedNative = $true
                for ($ti = 0; $ti -lt $partialToolCalls.Count; $ti++) {
                    $tc = $partialToolCalls[$ti]
                    $fnDict = if ($tc -is [System.Collections.IDictionary]) { $tc["function"] } elseif ($tc) { $tc.function } else { $null }
                    $fnNameRaw = if ($fnDict -is [System.Collections.IDictionary]) { $fnDict["name"] } elseif ($fnDict) { $fnDict.name } else { "" }
                    if (-not $fnNameRaw) { continue }
                    $tcId = if ($tc -is [System.Collections.IDictionary] -and $tc["id"]) { [string]$tc["id"] } elseif ($tc.id) { [string]$tc.id } else { "call_${step}_${ti}" }
                    $fnName = ([string]$fnNameRaw).Trim()
                    $argsObj = if ($fnDict -is [System.Collections.IDictionary]) { $fnDict["arguments"] } else { $fnDict.arguments }
                    if ($argsObj -is [string]) {
                        try { $argsObj = ConvertFrom-JsonLarge -JsonText (Repair-AgentJsonString -RawText $argsObj) } catch {
                            [void]$parseErrors.Add(@{ id = $tcId; name = $fnName; error = "Invalid JSON arguments: $($_.Exception.Message)"; rawTc = $tc })
                            continue
                        }
                    }
                    $pay = @{ action = $fnName }
                    if ($argsObj -is [System.Collections.IDictionary]) {
                        foreach ($ak in $argsObj.Keys) {
                            $kStr = [string]$ak
                            if ($kStr -eq "action") { $pay["_arg_action"] = $argsObj[$ak] } else { $pay[$kStr] = $argsObj[$ak] }
                        }
                    } elseif ($argsObj) {
                        foreach ($prop in $argsObj.PSObject.Properties) {
                            if ($prop.Name -eq "action") { $pay["_arg_action"] = $prop.Value } else { $pay[$prop.Name] = $prop.Value }
                        }
                    }
                    [void]$parsedCalls.Add(@{ id = $tcId; payload = $pay; rawTc = $tc })
                }
            } else {
                $txtCall = Invoke-ExtractTextToolCalls -Text $replyStr -NativeToolsEnabled $stepToolsOk
                if ($txtCall) {
                    try {
                        $obj = ConvertFrom-JsonLarge -JsonText (Repair-AgentJsonString -RawText $txtCall)
                        if ($obj -and $obj["action"]) {
                            [void]$parsedCalls.Add(@{ id = "txt_${step}_0"; payload = $obj; rawTc = $null })
                        } else {
                            [void]$parseErrors.Add(@{ id = "txt_${step}_0"; name = "tool"; error = "Missing 'action' property."; rawTc = $null })
                        }
                    } catch {
                        # Nudge once if model wrote malformed tool call text (Crush textToolCallNudge pattern)
                        if (-not $nudgedOnce) {
                            $nudgedOnce = $true
                            [void]$messages.Add(@{ role = "assistant"; content = $replyStr })
                            [void]$messages.Add(@{ role = "user"; content = $global:AgentRetryDirectives.TextNudge })
                            Add-AgentRunEvent -State $State -Run $Run -Type "notice" -Data @{ message = "Plain-text tool call detected — nudging model to invoke tool directly." }
                            continue
                        }
                        [void]$parseErrors.Add(@{ id = "txt_${step}_0"; name = "tool"; error = "Invalid JSON: $($_.Exception.Message)"; rawTc = $null })
                    }
                }
            }

            # Feed validation/JSON parse errors back to model bound to tool_call_id (OpenCode + Qwen Code pattern)
            if ($parsedCalls.Count -eq 0 -and $parseErrors.Count -gt 0) {
                $validationRetries++
                $errSummary = ($parseErrors | ForEach-Object { "$($_.name): $($_.error)" }) -join "; "
                $directive = if ($validationRetries -ge 2) { $global:AgentRetryDirectives.IncompleteArgs } else { "[Tool JSON error: $errSummary. Fix and retry.]" }
                if ($usedNative) {
                    [void]$messages.Add(@{ role = "assistant"; content = $replyStr; tool_calls = @($parseErrors | Where-Object { $_.rawTc } | ForEach-Object { $_.rawTc }) })
                    foreach ($pe in $parseErrors) {
                        [void]$messages.Add(@{ role = "tool"; tool_name = $pe.name; tool_call_id = $pe.id; content = $directive })
                    }
                } else {
                    [void]$messages.Add(@{ role = "assistant"; content = $replyStr })
                    [void]$messages.Add(@{ role = "user"; content = $directive })
                }
                if ($validationRetries -ge 3) {
                    $Run.FinalContent = "$replyStr`n`n*(Stopped: repeated invalid tool JSON — $errSummary)*".Trim()
                    break
                }
                continue
            }

            # No tool calls -> check post-edit verification gate once, and guard against blank thinking-only replies!
            if ($parsedCalls.Count -eq 0) {
                if ([string]::IsNullOrWhiteSpace($replyStr)) {
                    $wrapEmpty = Invoke-FinalAgentWrapUp -State $State -Run $Run -Messages $messages.ToArray() -ModelName $stepModel -ContextLimit $modelCtxLimit -RuntimeOpts $rtCfgA -StopReason "model finished reasoning without writing a final answer"
                    $Run.FinalContent = if ($wrapEmpty) { $wrapEmpty } else { "*(Model finished reasoning without outputting a final answer. Try sending Continue or turning thinking off.)*" }
                    $Run.Status = "done"
                    break
                }
                if ($dirtyExecFiles.Count -gt 0 -and (-not $verifyNudged) -and ($isUnlimited -or ($maxSteps - $step) -ge 2)) {
                    $verifyNudged = $true
                    $dirtyList = ($dirtyExecFiles | Select-Object -First 4) -join ", "
                    [void]$messages.Add(@{ role = "assistant"; content = $replyStr })
                    [void]$messages.Add(@{ role = "user"; content = "Before concluding: you modified ($dirtyList) since your last verification run. Run/verify it now (check EXITCODE, zero unexpected STDERR, and that the expected output file exists), then report only what the actual output shows." })
                    Add-AgentRunEvent -State $State -Run $Run -Type "notice" -Data @{ message = "Prompting agent to verify edited file(s) before finishing..." }
                    continue
                }
                $Run.Status = "done"
                break
            }

            $truncationRetries = 0
            # Build assistant message with tool_calls for clean pairing
            $asstMsg = if ($usedNative) {
                @{ role = "assistant"; content = $replyStr; tool_calls = @($parsedCalls | Where-Object { $_.rawTc } | ForEach-Object { $_.rawTc }) }
            } else {
                @{ role = "assistant"; content = $replyStr }
            }
            [void]$messages.Add($asstMsg)

            # Execute tool calls (parallelize consecutive pure read-only batches of 2+ on $State.ToolPool!)
            $batchResults = New-Object System.Collections.Generic.List[object]
            $pci = 0
            while ($pci -lt $parsedCalls.Count) {
                if ($Run.CancelRequested) { break }
                $curPc = $parsedCalls[$pci]
                $curName = [string]$curPc.payload.action
                $canParallelBatch = ($State.ToolPool -ne $null) -and $global:ParallelSafeReadTools.Contains($curName)
                if ($canParallelBatch) {
                    $runEnd = $pci
                    while (($runEnd + 1) -lt $parsedCalls.Count -and $global:ParallelSafeReadTools.Contains([string]$parsedCalls[$runEnd + 1].payload.action)) {
                        $runEnd++
                    }
                    $batchLen = ($runEnd - $pci + 1)
                    if ($batchLen -ge 2) {
                        $subTasks = New-Object System.Collections.Generic.List[object]
                        for ($bi = $pci; $bi -le $runEnd; $bi++) {
                            $bPc = $parsedCalls[$bi]
                            $psW = [powershell]::Create()
                            $psW.RunspacePool = $State.ToolPool
                            [void]$psW.AddScript({
                                param($St, $Pay, [bool]$IsLoc, [string]$Ip, [string]$Mode, [string]$CId, [int]$CtxLim, $Rn, $McpMap)
                                if (-not $global:_toolWorkerLoaded) {
                                    Add-Type -AssemblyName System.Web.Extensions -ErrorAction SilentlyContinue
                                    . $St.LibPath
                                    . $St.AgentEnginePath
                                    $global:_toolWorkerLoaded = $true
                                }
                                return (Invoke-AgentToolV2 -State $St -Payload $Pay -IsLocal $IsLoc -RemoteIp $Ip -IsSessionAuthenticated $true -AgentMode $Mode -ChatId $CId -ContextLimit $CtxLim -RunContext $Rn -McpToolMap $McpMap)
                            }).AddArgument($State).AddArgument($bPc.payload).AddArgument($isLocal).AddArgument($remoteIp).AddArgument($modeNorm).AddArgument($chatId).AddArgument($modelCtxLimit).AddArgument($Run).AddArgument($mcpToolMap)
                            $hW = $psW.BeginInvoke()
                            $subTasks.Add(@{ PC = $bPc; PS = $psW; Handle = $hW })
                        }
                        # Wait cleanly in bounded loop respecting cancel
                        foreach ($st in $subTasks) {
                            while (-not $st.Handle.IsCompleted) {
                                if ($Run.CancelRequested) { break }
                                Start-Sleep -Milliseconds 30
                            }
                        }
                        foreach ($st in $subTasks) {
                            $erOut = $null
                            try {
                                if ($st.Handle.IsCompleted) {
                                    $arr = $st.PS.EndInvoke($st.Handle)
                                    $erOut = if ($arr -and $arr.Count -gt 0) { $arr[$arr.Count - 1] } else { @{ ok = $false; output = "Empty parallel tool result." } }
                                } else {
                                    $st.PS.Stop()
                                    $erOut = @{ ok = $false; cancelled = $true; output = "[Cancelled by user]" }
                                }
                            } catch {
                                $erOut = @{ ok = $false; output = "Parallel tool error: $($_.Exception.Message)" }
                            } finally {
                                try { $st.PS.Dispose() } catch {}
                            }
                            $batchResults.Add(@{ PC = $st.PC; Exec = $erOut; Parallel = $true })
                        }
                        $pci = $runEnd + 1
                        continue
                    }
                }
                $batchResults.Add(@{ PC = $curPc; Exec = $null; Parallel = $false })
                $pci++
            }

            $stepMadeProgress = $false
            foreach ($br in $batchResults) {
                if ($Run.CancelRequested) { break }
                $pc = $br.PC
                $tp = $pc.payload
                $tName = [string]$tp.action
                $execData = $br.Exec
                if ($null -eq $execData) {
                    $needsConfirm = ($modeNorm -eq "confirm") -and (-not (Test-IsReadOnlyTool -ToolName $tName)) -and (-not $allowInSession.Contains($tName))
                    if ($needsConfirm) {
                        [System.Threading.Monitor]::Enter($State.AgentRunsLock)
                        try {
                            $Run.ConfirmDecision = ""
                            $Run.PendingConfirm = @{ id = $pc.id; action = $tName; payload = $tp }
                            $Run.Status = "waiting_confirm"
                        } finally { [System.Threading.Monitor]::Exit($State.AgentRunsLock) }
                        Add-AgentRunEvent -State $State -Run $Run -Type "confirm_request" -Data @{ id = $pc.id; action = $tName; payload = $tp; step = $step }
                        # Wait up to 10 minutes for user decision (Run / Allow in session / Cancel)
                        $deadline = [DateTime]::UtcNow.AddMinutes(10)
                        while ([DateTime]::UtcNow -lt $deadline -and (-not $Run.CancelRequested) -and (-not $Run.ConfirmDecision)) {
                            Start-Sleep -Milliseconds 150
                        }
                        $dec = ""
                        [System.Threading.Monitor]::Enter($State.AgentRunsLock)
                        try {
                            $dec = [string]$Run.ConfirmDecision
                            $Run.PendingConfirm = $null
                            $Run.ConfirmDecision = ""
                        } finally { [System.Threading.Monitor]::Exit($State.AgentRunsLock) }
                        if ($Run.CancelRequested -or $dec -eq "cancel" -or -not $dec) {
                            $Run.Status = "cancelled"
                            Add-AgentRunEvent -State $State -Run $Run -Type "tool_result" -Data @{ id = $pc.id; action = $tName; ok = $false; output = "Cancelled by user."; payload = $tp }
                            Add-AgentRunEvent -State $State -Run $Run -Type "status" -Data @{ status = "cancelled"; message = "Cancelled at confirmation prompt." }
                            return
                        }
                        if ($dec -eq "allow_session") { [void]$allowInSession.Add($tName) }
                        $Run.Status = "running"
                    }

                    $execData = $null
                    # Unchanged read_file deduplication (skip redundant full re-reads within 5 steps)
                    if ($tName -eq "read_file" -and $tp.path) {
                        try {
                            $rcPath = Resolve-AgentToolPath -RawPath ([string]$tp.path) -BaseDir $(if ($Run.WorkDir) { [string]$Run.WorkDir } else { $State.RootDir })
                            if ($rcPath -and (Test-Path -LiteralPath $rcPath -PathType Leaf)) {
                                $rcFi = Get-Item -LiteralPath $rcPath
                                $rcSL = if ($null -ne $tp.start_line) { [int]$tp.start_line } else { 1 }
                                $rcEL = if ($null -ne $tp.end_line) { [int]$tp.end_line } else { 0 }
                                $rcKey = "$($rcPath.ToLowerInvariant())|$rcSL|$rcEL"
                                if ($readFileCache.ContainsKey($rcKey)) {
                                    $rcPrev = $readFileCache[$rcKey]
                                    # Short-circuit ONLY ONCE so if the model insists on re-reading, we serve real content instead of causing a 4x [Cached:] doom-loop!
                                    if ($rcPrev.MtimeTicks -eq $rcFi.LastWriteTimeUtc.Ticks -and $rcPrev.Size -eq $rcFi.Length -and ($step - $rcPrev.Step) -le 5 -and $rcPrev.Hits -eq 0) {
                                        $rcPrev.Hits = 1
                                        $execData = @{ ok = $true; cached = $true; output = "[Cached: '$rcPath' (lines $rcSL-$(if($rcEL -gt 0){$rcEL}else{'end'})) is unchanged since step $($rcPrev.Step) ($($rcFi.Length) bytes). Reuse the content already in context; call read_file again only if you need a fresh copy.]" }
                                    }
                                }
                            }
                        } catch {}
                    }
                    if ($null -eq $execData) {
                        $execData = Invoke-AgentToolV2 -State $State -Payload $tp -IsLocal $isLocal -RemoteIp $remoteIp -IsSessionAuthenticated $true -AgentMode $modeNorm -ChatId $chatId -ContextLimit $modelCtxLimit -RunContext $Run -McpToolMap $mcpToolMap -CallId ([string]$pc.id)
                    }
                }
                if ($execData.cancelled -or $Run.CancelRequested) {
                    $Run.Status = "cancelled"
                    Add-AgentRunEvent -State $State -Run $Run -Type "status" -Data @{ status = "cancelled"; message = "Cancelled by user." }
                    return
                }
                if ($execData.planSteps) { $Run.PlanSteps = @($execData.planSteps) }

                # Compute SHA-256 interaction signature for oscillation / doom-loop detection (Crush pattern)
                $argsCanon = try { ConvertTo-JsonLarge -InputObject $tp } catch { "$tName" }
                $sigHash = Get-ToolInteractionHash -Action $tName -ArgsJson $argsCanon -OutcomeSnippet ([string]$execData.output)
                $recentHashes.Add($sigHash)
                if ($recentHashes.Count -gt 10) { $recentHashes.RemoveAt(0) }
                $repeats = @($recentHashes | Where-Object { $_ -eq $sigHash }).Count

                $errRepeats = 0
                if (-not $execData.ok) {
                    $consecutiveMistakes++
                    if ($execData.validationError) { $validationRetries++ }
                    # Broad / semantic loop signature using the root-cause error line (not prefix wrapper noise!)
                    if ($tName -notin @("fetch_webpage","web_search")) {
                        $errNorm = Get-ErrorSignatureLine -OutputText ([string]$execData.output)
                        if ($errNorm) {
                            $errSig = "$tName|$errNorm"
                            $recentErrorSigs.Add($errSig)
                            if ($recentErrorSigs.Count -gt 8) { $recentErrorSigs.RemoveAt(0) }
                            $errRepeats = @($recentErrorSigs | Where-Object { $_ -eq $errSig }).Count
                        }
                    }
                    if ($escalateThinkCooldown -gt 0) { $escalateThinkCooldown-- }
                    if ($consecutiveMistakes -ge 2 -and $stepThinkOk -and (-not $wantThink) -and (-not $usedEscalationThisStep) -and $escalateThinkCooldown -eq 0) {
                        $escalateThinkOnce = $true
                        $escalateThinkCooldown = 2
                        Add-AgentRunEvent -State $State -Run $Run -Type "notice" -Data @{ message = "2 consecutive tool errors — enabling thinking mode for 1 retry step..." }
                    }
                } else {
                    $consecutiveMistakes = 0
                    $validationRetries = 0
                    $escalateThinkOnce = $false
                    $escalateThinkCooldown = 0
                    # Clear previous error signatures for this tool once it succeeds cleanly
                    for ($ei = $recentErrorSigs.Count - 1; $ei -ge 0; $ei--) {
                        if ($recentErrorSigs[$ei].StartsWith("$tName|")) { $recentErrorSigs.RemoveAt($ei) }
                    }
                }

                $loopHint = ""
                if ($execData.validationError -and $validationRetries -ge 2) { $loopHint = "`n`n" + $global:AgentRetryDirectives.ValidationLoop }
                elseif ($repeats -ge 2) { $loopHint = "`n`n" + $global:AgentRetryDirectives.RepeatWarning }
                elseif ($errRepeats -ge 2) { $loopHint = "`n[Warning: '$tName' hit this same error $errRepeats times even with changed arguments. Stop tweaking the same call — inspect the root cause or switch strategy.]" }
                if ($execData.alreadyApplied) { $loopHint = "`n[Note: this edit is already present — continue to the next step.]" }

                # Track freshly edited files so redundant post-edit read_file gets nudged and unverified scripts trigger a 1-time check
                if ($execData.ok) {
                    if ($tName -in @("write_file","patch_file","multi_edit","append_to_file","move_file","delete_file","undo_last_edit","git_checkpoint","update_plan","save_memory","update_notes")) {
                        $stepMadeProgress = $true
                    }
                    $normPath = if ($tp.path) { ([string]$tp.path).Trim().ToLowerInvariant() } else { "" }
                    if ($tName -in @("write_file","patch_file","multi_edit","append_to_file") -and $normPath) {
                        $editedCleanFiles[$normPath] = @{ Action = $tName; DiffTruncated = [bool]$execData.diffTruncated }
                        $readFileCache.Clear()
                        $extDirty = [System.IO.Path]::GetExtension($normPath)
                        if ($extDirty -in @(".ps1",".psm1",".py",".js",".mjs",".cjs",".bat",".cmd")) {
                            [void]$dirtyExecFiles.Add([string]$tp.path)
                            $verifyNudged = $false
                        }
                    } elseif ($tName -eq "read_file" -and $normPath -and (-not $execData.cached)) {
                        try {
                            $rcPathS = Resolve-AgentToolPath -RawPath ([string]$tp.path) -BaseDir $(if ($Run.WorkDir) { [string]$Run.WorkDir } else { $State.RootDir })
                            if ($rcPathS -and (Test-Path -LiteralPath $rcPathS -PathType Leaf)) {
                                $rcFiS = Get-Item -LiteralPath $rcPathS
                                $rcSLS = if ($null -ne $tp.start_line) { [int]$tp.start_line } else { 1 }
                                $rcELS = if ($null -ne $tp.end_line) { [int]$tp.end_line } else { 0 }
                                $readFileCache["$($rcPathS.ToLowerInvariant())|$rcSLS|$rcELS"] = @{ MtimeTicks = $rcFiS.LastWriteTimeUtc.Ticks; Size = $rcFiS.Length; Step = $step; Hits = 0 }
                            }
                        } catch {}
                        if ($editedCleanFiles.ContainsKey($normPath)) {
                            $ef = $editedCleanFiles[$normPath]
                            $hasRange = ($null -ne $tp.start_line -and [int]$tp.start_line -gt 1) -or ($null -ne $tp.end_line -and [int]$tp.end_line -gt 0)
                            if (-not $ef.DiffTruncated -and (-not $hasRange)) {
                                $loopHint += "`n[Hint: This file has not changed since the complete diff returned by $($ef.Action) above. Trust the diff snippet to save steps.]"
                            }
                        }
                    } elseif ($tName -in @("undo_last_edit","delete_file","move_file")) {
                        $editedCleanFiles.Clear()
                        $readFileCache.Clear()
                    } elseif ($tName -eq "run_powershell") {
                        $editedCleanFiles.Clear()
                        $readFileCache.Clear()
                        $dirtyExecFiles.Clear()
                    } elseif ($tName -eq "export_pdf") {
                        $dirtyExecFiles.Clear()
                    }
                } elseif ($tName -eq "run_powershell") {
                    # Clear read cache (command may have modified disk), but KEEP $dirtyExecFiles so unverified/failing scripts still trigger verification nudge!
                    $editedCleanFiles.Clear()
                    $readFileCache.Clear()
                }

                # Keep Run.Events bounded on 100+ step runs (never mutates $tp passed to tool execution!)
                $evOut = [string]$execData.output
                if ($evOut.Length -gt 12000) { $evOut = $evOut.Substring(0, 12000) + "`n...[event log trimmed for memory]..." }
                $evPayload = @{}
                if ($tp -is [System.Collections.IDictionary]) {
                    foreach ($pk in $tp.Keys) {
                        $pv = $tp[$pk]
                        if ($pk -in @("content","target","replacement","command","script") -and ($pv -is [string]) -and $pv.Length -gt 1200) {
                            $evPayload[$pk] = $pv.Substring(0, 1200) + "...[trimmed]"
                        } else {
                            $evPayload[$pk] = $pv
                        }
                    }
                } else { $evPayload = $tp }

                Add-AgentRunEvent -State $State -Run $Run -Type "tool_result" -Data @{
                    id = $pc.id; action = $tName; ok = [bool]$execData.ok
                    output = $evOut
                    payload = $evPayload
                    snapshotId = [string]$execData.snapshotId
                    imageUrl = [string]$execData.imageUrl
                    imageHash = [string]$execData.imageHash
                    planSteps = $execData.planSteps
                    parallel = [bool]$br.Parallel
                    step = $step
                }
                Save-AgentRunCheckpoint -State $State -Run $Run

                $toolMsg = if ($usedNative) {
                    @{ role = "tool"; tool_name = $tName; tool_call_id = $pc.id; content = "[RESULT $tName]: ok=$($execData.ok)`n$($execData.output)$loopHint" }
                } else {
                    @{ role = "user"; content = "[RESULT $tName]: ok=$($execData.ok)`n$($execData.output)$loopHint" }
                }
                if ($execData.imageBase64) { $toolMsg.images = @([string]$execData.imageBase64) }
                [void]$messages.Add($toolMsg)

                # Hard exact OR semantic doom-loop / mistake-limit stop (runs tool-free wrap-up synthesis so user gets a real answer!)
                if ($repeats -ge 4 -or $errRepeats -ge 3) {
                    $whyLoop = if ($repeats -ge 4) { "doom-loop: '$tName' repeated $repeats times with identical outcome" } else { "broad loop: '$tName' hit the same error $errRepeats times" }
                    $wrapTxt = Invoke-FinalAgentWrapUp -State $State -Run $Run -Messages $messages.ToArray() -ModelName $stepModel -ContextLimit $modelCtxLimit -RuntimeOpts $rtCfgA -StopReason $whyLoop
                    $bodyFinal = if ($wrapTxt) { $wrapTxt } else { $replyStr }
                    $Run.FinalContent = "$bodyFinal`n`n*(Stopped automatically: $whyLoop.)*".Trim()
                    $Run.Status = "done"
                    Add-AgentRunEvent -State $State -Run $Run -Type "notice" -Data @{ message = "Loop stopped automatically ($whyLoop)." }
                    return
                }
                if ($consecutiveMistakes -ge $maxConsecutiveMistakes) {
                    $wrapTxt = Invoke-FinalAgentWrapUp -State $State -Run $Run -Messages $messages.ToArray() -ModelName $stepModel -ContextLimit $modelCtxLimit -RuntimeOpts $rtCfgA -StopReason "$consecutiveMistakes consecutive tool errors reached mistake limit"
                    $bodyFinal = if ($wrapTxt) { $wrapTxt } else { $replyStr }
                    $Run.FinalContent = "$bodyFinal`n`n*(Stopped automatically: $consecutiveMistakes consecutive tool errors reached mistake limit.)*".Trim()
                    $Run.Status = "done"
                    Add-AgentRunEvent -State $State -Run $Run -Type "notice" -Data @{ message = "Mistake limit reached ($consecutiveMistakes consecutive errors)." }
                    return
                }
            }

            if ($stepMadeProgress) {
                $noProgressSteps = 0
            } else {
                $noProgressSteps++
                if ($noProgressSteps -ge $noProgressLimit) {
                    $wrapTxt = Invoke-FinalAgentWrapUp -State $State -Run $Run -Messages $messages.ToArray() -ModelName $stepModel -ContextLimit $modelCtxLimit -RuntimeOpts $rtCfgA -StopReason "paused after $noProgressSteps consecutive steps with no file changes or plan updates"
                    $bodyFinal = if ($wrapTxt) { $wrapTxt } else { $replyStr }
                    $Run.PauseReason = "no_progress"
                    $Run.PausedAtStep = $step
                    $Run.FinalContent = "$bodyFinal`n`n*(Paused automatically after $noProgressSteps consecutive steps with no file changes or plan updates. Click Continue below to resume.)*".Trim()
                    $Run.Status = "done"
                    Add-AgentRunEvent -State $State -Run $Run -Type "notice" -Data @{ message = "No-progress guard paused run at step $step ($noProgressSteps steps without file or plan changes)." }
                    break
                }
            }

            if ((-not $isUnlimited) -and $step -eq $maxSteps) {
                $wrapTxt = Invoke-FinalAgentWrapUp -State $State -Run $Run -Messages $messages.ToArray() -ModelName $stepModel -ContextLimit $modelCtxLimit -RuntimeOpts $rtCfgA -StopReason "reached maximum step budget ($maxSteps steps)"
                $bodyFinal = if ($wrapTxt) { $wrapTxt } else { $replyStr }
                $Run.PauseReason = "max_steps"
                $Run.PausedAtStep = $step
                $Run.FinalContent = "$bodyFinal`n`n*(Reached agent step limit: $maxSteps steps. Click Continue below to keep going.)*".Trim()
                $Run.Status = "done"
            } elseif ($isUnlimited -and $step -eq $hardSafetyCap) {
                $wrapTxt = Invoke-FinalAgentWrapUp -State $State -Run $Run -Messages $messages.ToArray() -ModelName $stepModel -ContextLimit $modelCtxLimit -RuntimeOpts $rtCfgA -StopReason "reached safety ceiling ($hardSafetyCap steps)"
                $bodyFinal = if ($wrapTxt) { $wrapTxt } else { $replyStr }
                $Run.PauseReason = "max_steps"
                $Run.PausedAtStep = $step
                $Run.FinalContent = "$bodyFinal`n`n*(Reached safety step ceiling: $hardSafetyCap steps. Click Continue below to keep going.)*".Trim()
                $Run.Status = "done"
            }
        }
    } catch {
        $Run.Status = "error"
        $Run.Error = $_.Exception.Message
        Add-AgentRunEvent -State $State -Run $Run -Type "error" -Data @{ error = $Run.Error }
    } finally {
        if ($Run.Status -in @("running","waiting_confirm")) { $Run.Status = "done" }
        $Run.CompletedUtc = [DateTime]::UtcNow
        Add-AgentRunEvent -State $State -Run $Run -Type "done" -Data @{
            status = $Run.Status
            thinking = $Run.FinalThinking
            content = $Run.FinalContent
            speed = $Run.LastSpeed
            planSteps = $Run.PlanSteps
            maxSteps = [int]$Run.MaxSteps
            pauseReason = [string]$Run.PauseReason
            pausedAtStep = [int]$Run.PausedAtStep
            cloudAutoCapped = [bool]$Run.CloudAutoCapped
            error = $Run.Error
        }
        Save-AgentRunCheckpoint -State $State -Run $Run
    }
}

function global:Save-AgentRunCheckpoint {
    param($State, $Run)
    if (-not $State -or -not $State.AgentRunsDir -or -not $Run -or -not $Run.Id) { return }
    try {
        if (-not (Test-Path -LiteralPath $State.AgentRunsDir)) {
            New-Item -ItemType Directory -Path $State.AgentRunsDir -Force | Out-Null
        }
        $safeId = ([string]$Run.Id) -replace '[^a-zA-Z0-9._-]', ''
        if (-not $safeId) { return }
        $ckptPath = Join-Path $State.AgentRunsDir "$safeId.json"
        $evsKeep = @()
        [System.Threading.Monitor]::Enter($State.AgentRunsLock)
        try {
            $cnt = $Run.Events.Count
            $start = if ($cnt -gt 150) { $cnt - 150 } else { 0 }
            for ($i = $start; $i -lt $cnt; $i++) { $evsKeep += $Run.Events[$i] }
            $snapObj = @{
                ok = $true; runId = [string]$Run.Id; chatId = [string]$Run.ChatId; status = [string]$Run.Status
                planSteps = @($Run.PlanSteps); nextSeq = $cnt; events = $evsKeep
                liveStep = [int]$Run.LiveStep; maxSteps = [int]$Run.MaxSteps
                pauseReason = [string]$Run.PauseReason; pausedAtStep = [int]$Run.PausedAtStep
                cloudAutoCapped = [bool]$Run.CloudAutoCapped
                thinking = [string]$Run.FinalThinking
                content = [string]$Run.FinalContent; speed = [string]$Run.LastSpeed; error = [string]$Run.Error
                updatedUtc = [DateTime]::UtcNow.ToString("o")
            }
        } finally { [System.Threading.Monitor]::Exit($State.AgentRunsLock) }
        $tmp = "$ckptPath.tmp.$([System.Threading.Thread]::CurrentThread.ManagedThreadId)"
        $json = ConvertTo-JsonLarge -InputObject $snapObj
        [System.IO.File]::WriteAllText($tmp, $json, (New-Object System.Text.UTF8Encoding($false)))
        Move-Item -LiteralPath $tmp -Destination $ckptPath -Force
    } catch {}
}

function global:Start-ServerAgentRun {
    param($State, $Payload, [bool]$IsLocal, [string]$RemoteIp)
    # Cap concurrent active runs at 3 to prevent GPU/RAM exhaustion (H1)
    [System.Threading.Monitor]::Enter($State.AgentRunsLock)
    try {
        $activeCount = 0
        $oldKeys = @()
        foreach ($rk in $State.AgentRuns.Keys) {
            $rv = $State.AgentRuns[$rk]
            if ($rv.Status -in @("running","waiting_confirm")) { $activeCount++ }
            elseif ($rv.CompletedUtc -gt [DateTime]::MinValue -and ([DateTime]::UtcNow - $rv.CompletedUtc).TotalMinutes -gt 30) { $oldKeys += $rk }
        }
        foreach ($ok in $oldKeys) { $State.AgentRuns.Remove($ok) | Out-Null }
        if ($activeCount -ge 3) {
            return @{ Busy = $true; Error = "Too many active agent runs ($activeCount/3). Wait for one to finish or cancel it." }
        }
    } finally { [System.Threading.Monitor]::Exit($State.AgentRunsLock) }

    $runId = "ar_" + [DateTime]::UtcNow.ToString("yyyyMMddHHmmss") + "_" + [guid]::NewGuid().ToString("N").Substring(0, 8)
    $reqCtx = 0
    if ($Payload.options -and $null -ne $Payload.options.num_ctx) {
        try { $reqCtx = [int]$Payload.options.num_ctx } catch { $reqCtx = 0 }
    }
    $parsedMaxSteps = 150
    if ((Test-DictHasKey -Obj $Payload -Key "maxSteps")) {
        $msRawVal = Get-DictValue -Obj $Payload -Key "maxSteps"
        if ($null -ne $msRawVal -and -not [string]::IsNullOrWhiteSpace([string]$msRawVal)) {
            try {
                $msInt = [int]$msRawVal
                if ($msInt -eq 0) { $parsedMaxSteps = 0 }
                else { $parsedMaxSteps = [Math]::Max(5, [Math]::Min(300, $msInt)) }
            } catch { $parsedMaxSteps = 150 }
        }
    }
    $resolvedWorkDir = ""
    if ($Payload.workDir -and -not [string]::IsNullOrWhiteSpace([string]$Payload.workDir)) {
        try {
            $candWd = [System.IO.Path]::GetFullPath(([string]$Payload.workDir).Trim())
            if (Test-Path -LiteralPath $candWd -PathType Container) { $resolvedWorkDir = $candWd }
        } catch {}
    }
    $run = [hashtable]::Synchronized(@{
        Id = $runId
        ChatId = if ($Payload.chatId) { [string]$Payload.chatId } else { "default" }
        Model = [string]$Payload.model
        AgentMode = if ($Payload.agentMode) { [string]$Payload.agentMode } else { "confirm" }
        WorkDir = $resolvedWorkDir
        LockToWorkDir = ($resolvedWorkDir -ne "" -and [bool]$Payload.lockToWorkDir)
        ThinkMode = if ($Payload.thinkMode) { [string]$Payload.thinkMode } else { "off" }
        ThinkEnabled = [bool]$Payload.thinkEnabled
        Temperature = if ($Payload.options -and $null -ne $Payload.options.temperature) { [double]$Payload.options.temperature } else { $null }
        RequestedNumCtx = $reqCtx
        UserSystemPrompt = if ($Payload.userSystemPrompt) { [string]$Payload.userSystemPrompt } else { "" }
        MaxSteps = $parsedMaxSteps
        PauseReason = ""
        PausedAtStep = 0
        CloudAutoCapped = $false
        InitialMessages = @($Payload.messages)
        IsLocal = $IsLocal
        RemoteIp = $RemoteIp
        Status = "running"
        CancelRequested = $false
        ActiveRequestId = ""
        LiveToolOutput = $null
        PendingConfirm = $null
        ConfirmDecision = ""
        Events = [System.Collections.ArrayList]::Synchronized((New-Object System.Collections.ArrayList))
        PlanSteps = @()
        FinalThinking = ""
        FinalContent = ""
        LastSpeed = ""
        PromptEvalCount = 0
        CacheTokens = 0
        Error = ""
        CreatedUtc = [DateTime]::UtcNow
        UpdatedUtc = [DateTime]::UtcNow
        CompletedUtc = [DateTime]::MinValue
    })

    [System.Threading.Monitor]::Enter($State.AgentRunsLock)
    try {
        $State.AgentRuns[$runId] = $run
    } finally { [System.Threading.Monitor]::Exit($State.AgentRunsLock) }
    Save-AgentRunCheckpoint -State $State -Run $run
    if ($State.AgentRunsDir -and (Test-Path -LiteralPath $State.AgentRunsDir)) {
        try {
            $cutUtc = [DateTime]::UtcNow.AddHours(-24)
            Get-ChildItem -LiteralPath $State.AgentRunsDir -Filter "*.json" -File -ErrorAction SilentlyContinue |
                Where-Object { $_.LastWriteTimeUtc -lt $cutUtc } |
                Remove-Item -Force -ErrorAction SilentlyContinue
        } catch {}
    }

    # Dispatch onto bounded AgentPool (reaped by serve-ui.ps1 -> zero handle leaks!)
    $ps = [powershell]::Create()
    $useDedicatedRs = $false
    $rs = $null
    if ($State.AgentPool) {
        $ps.RunspacePool = $State.AgentPool
    } else {
        $rs = [System.Management.Automation.Runspaces.RunspaceFactory]::CreateRunspace()
        $rs.Open()
        $ps.Runspace = $rs
        $useDedicatedRs = $true
    }
    [void]$ps.AddScript({
        param($St, $Rn, [bool]$CloseOwnRs)
        try {
            if (-not $global:_agentWorkerLoaded) {
                Add-Type -AssemblyName System.Windows.Forms -ErrorAction SilentlyContinue
                Add-Type -AssemblyName System.Drawing -ErrorAction SilentlyContinue
                Add-Type -AssemblyName System.Web.Extensions -ErrorAction SilentlyContinue
                . $St.LibPath
                . $St.AgentEnginePath
                if ($St.ProvidersLibPath -and (Test-Path $St.ProvidersLibPath)) { . $St.ProvidersLibPath }
                if ($St.DocsRagLibPath -and (Test-Path $St.DocsRagLibPath)) { . $St.DocsRagLibPath }
                if ($St.UsersLibPath -and (Test-Path $St.UsersLibPath)) { . $St.UsersLibPath }
                if ($St.WorkspaceIntelLibPath -and (Test-Path $St.WorkspaceIntelLibPath)) { . $St.WorkspaceIntelLibPath }
                if ($St.LlamaGgufLibPath -and (Test-Path $St.LlamaGgufLibPath)) { . $St.LlamaGgufLibPath }
                $global:_agentWorkerLoaded = $true
            }
            Invoke-ExecuteServerAgentLoop -State $St -Run $Rn
        } catch {
            $Rn.Status = "error"; $Rn.Error = $_.Exception.Message
            try { Add-AgentRunEvent -State $St -Run $Rn -Type "error" -Data @{ error = $Rn.Error } } catch {}
        } finally {
            if ($CloseOwnRs) { try { $rsSelf = [runspace]::DefaultRunspace; if ($rsSelf) { $rsSelf.CloseAsync() } } catch {} }
        }
    }).AddArgument($State).AddArgument($run).AddArgument($useDedicatedRs)
    $handle = $ps.BeginInvoke()
    if ($State.ActiveAgentWorkers) {
        [System.Threading.Monitor]::Enter($State.AgentRunsLock)
        try {
            [void]$State.ActiveAgentWorkers.Add([PSCustomObject]@{ PS = $ps; Handle = $handle })
        } finally { [System.Threading.Monitor]::Exit($State.AgentRunsLock) }
    }
    return $run
}

function global:Get-ServerAgentRunSnapshot {
    param($State, [string]$RunId, [int]$Since = 0)
    $run = $null
    [System.Threading.Monitor]::Enter($State.AgentRunsLock)
    try {
        if ($State.AgentRuns.ContainsKey($RunId)) { $run = $State.AgentRuns[$RunId] }
        else {
            $safeId = ([string]$RunId) -replace '[^a-zA-Z0-9._-]', ''
            if ($safeId -and $State.AgentRunsDir) {
                $ckptPath = Join-Path $State.AgentRunsDir "$safeId.json"
                if (Test-Path -LiteralPath $ckptPath -PathType Leaf) {
                    try {
                        $saved = ConvertFrom-JsonLarge -JsonText ([System.IO.File]::ReadAllText($ckptPath, [System.Text.Encoding]::UTF8))
                        if ($saved -is [System.Collections.IDictionary]) {
                            $stSaved = [string]$saved["status"]
                            if ($stSaved -in @("running","waiting_confirm")) {
                                $saved["status"] = "error"
                                $saved["error"] = "Server restarted while this run was in progress. Completed steps were preserved above, send Continue to resume."
                            }
                            $evsAll = @($saved["events"])
                            $evsSlice = @($evsAll | Where-Object { $_ -and [int]$_["seq"] -ge $Since })
                            $saved["events"] = $evsSlice
                            return $saved
                        }
                    } catch {}
                }
            }
            return $null
        }
        $evs = @()
        $start = [Math]::Max(0, $Since)
        for ($i = $start; $i -lt $run.Events.Count; $i++) { $evs += $run.Events[$i] }
        return @{
            ok = $true; runId = $run.Id; chatId = $run.ChatId; status = $run.Status
            pendingConfirm = $run.PendingConfirm; planSteps = @($run.PlanSteps)
            nextSeq = $run.Events.Count; events = $evs; liveStep = [int]$run.LiveStep
            maxSteps = [int]$run.MaxSteps; model = [string]$run.Model; agentMode = [string]$run.AgentMode
            pauseReason = [string]$run.PauseReason; pausedAtStep = [int]$run.PausedAtStep
            cloudAutoCapped = [bool]$run.CloudAutoCapped
            liveTool = $run.LiveToolOutput; turnContract = $run.TurnContract
            thinking = $run.FinalThinking; content = $run.FinalContent; speed = $run.LastSpeed
            promptEvalCount = [int]$run.PromptEvalCount; cacheTokens = [int]$run.CacheTokens; error = $run.Error
        }
    } finally { [System.Threading.Monitor]::Exit($State.AgentRunsLock) }
}

function global:Get-ActiveAgentRunForChat {
    param($State, [string]$ChatId, [int]$Since = 0)
    if (-not $State -or [string]::IsNullOrWhiteSpace($ChatId) -or -not $State.AgentRuns) { return $null }
    $hitId = ""
    [System.Threading.Monitor]::Enter($State.AgentRunsLock)
    try {
        $matchesAll = @($State.AgentRuns.Values | Where-Object { $_ -and [string]$_.ChatId -eq $ChatId })
        if ($matchesAll.Count -eq 0) { return $null }
        $active = @($matchesAll | Where-Object { $_.Status -in @("running", "waiting_confirm") } | Sort-Object -Property CreatedUtc -Descending)
        if ($active.Count -gt 0) {
            $hitId = [string]$active[0].Id
        } else {
            $recent = @($matchesAll | Where-Object {
                $_.CompletedUtc -and $_.CompletedUtc -gt [DateTime]::MinValue -and ([DateTime]::UtcNow - [DateTime]$_.CompletedUtc).TotalMinutes -lt 10
            } | Sort-Object -Property CompletedUtc -Descending)
            if ($recent.Count -gt 0) {
                $hitId = [string]$recent[0].Id
            }
        }
    } finally { [System.Threading.Monitor]::Exit($State.AgentRunsLock) }
    if (-not $hitId) { return $null }
    return (Get-ServerAgentRunSnapshot -State $State -RunId $hitId -Since $Since)
}
