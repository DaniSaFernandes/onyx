# Onyx Agent Engine v2 — Hardened Native Multi-Step Agent Harness (PowerShell 5.1 + Ollama)
# Implements P0+P1+P2 upgrades inspired by 20 leading open-source agent repos (zero extra dependencies).

# Native .NET bounded stream reader (safe on CLR ThreadPool threads without a PowerShell Runspace!)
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

$global:ReadOnlyAgentTools = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
foreach ($rt in @("list_dir", "read_file", "grep_search", "glob_files", "web_search", "fetch_webpage", "load_skill", "update_plan", "screenshot")) {
    [void]$global:ReadOnlyAgentTools.Add($rt)
}

$global:MutatingAgentTools = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
foreach ($mt in @("write_file", "patch_file", "multi_edit", "append_to_file", "move_file", "delete_file", "undo_last_edit")) {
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
   - You are already inside PowerShell 5.1 — run cmdlets directly instead of wrapping them in nested powershell -Command "..." (which strips $_).
   - For large apps/reports, write a clean skeleton first, then add sections via patch_file / multi_edit / append_to_file.
4. VERIFICATION IRON LAW:
   - Never claim something works, is fixed, or passes without running fresh verification evidence in this session (EXITCODE=0 with zero unexpected STDERR, syntax check, or actual output file check).
   - Remember: powershell.exe -File can return EXITCODE=0 even when STDERR has errors — always read [STDERR] before claiming success.
   - If write_file / patch_file / multi_edit returns [SYNTAX ERROR], fix it immediately before continuing.
   - Never fabricate file contents, tool output, or URLs.
5. PLANNING & PIVOTING:
   - For multi-step tasks (3+ steps), maintain a short checklist with update_plan and mark steps done as you finish them.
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
    @{ type = "function"; function = @{ name = "load_skill"; description = "Load a built-in Onyx workflow guide (Markdown) on demand for specialized tasks."; parameters = @{ type = "object"; required = @("name"); properties = @{ name = @{ type = "string"; description = "Skill name without .md (e.g. powershell-windows, web-app-builder, pdf-reports, debugging-workflow)" } } } } },
    @{ type = "function"; function = @{ name = "export_pdf"; description = "Convert a styled HTML file into a PDF using headless Chromium (Edge/Chrome)."; parameters = @{ type = "object"; required = @("html_path", "pdf_path"); properties = @{ html_path = @{ type = "string" }; pdf_path = @{ type = "string" } } } } },
    @{ type = "function"; function = @{ name = "web_search"; description = "Search the web in real time and return clean snippets and source URLs."; parameters = @{ type = "object"; required = @("query"); properties = @{ query = @{ type = "string" } } } } },
    @{ type = "function"; function = @{ name = "fetch_webpage"; description = "Download a public http/https webpage (SSRF-guarded) and return clean readable text."; parameters = @{ type = "object"; required = @("url"); properties = @{ url = @{ type = "string" } } } } },
    @{ type = "function"; function = @{ name = "open_path"; description = "Open a file, folder, or app visibly on the Windows PC."; parameters = @{ type = "object"; required = @("path"); properties = @{ path = @{ type = "string" } } } } },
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

function global:Get-DynamicAgentSystemPromptV2 {
    param($State, [string]$AgentMode = "confirm", [bool]$UseNativeTools = $true, [int]$Step = 1, [int]$MaxSteps = 25)
    $workDir = if ($State -and $State.RootDir) { $State.RootDir } else { [Environment]::GetFolderPath("Desktop") }
    $desktopDir = [Environment]::GetFolderPath("Desktop")
    $sys = Get-SystemHardwareProfile -State $State

    $installed = @("PowerShell 5.1")
    $missing = @()
    foreach ($tool in @(
        @{ Name = "Python"; Cmd = "python" }, @{ Name = "Node.js"; Cmd = "node" },
        @{ Name = "Git"; Cmd = "git" }, @{ Name = "winget"; Cmd = "winget" },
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
    $nowStr = (Get-Date).ToString("yyyy-MM-dd HH:mm")
    $envBlock = @"
ENVIRONMENT:
- Current Time: $nowStr
- OS: $($sys.os) (PowerShell 5.1 / .NET Framework 4.8)
- Hardware: $($sys.cpu) ($($sys.cpuCores) threads), $($sys.ramGb) GB RAM, $($sys.shortLabel)
- Desktop: $desktopDir
- Working Directory: $workDir
- Available Tools: $($installed -join ', ')$missingLine$pdfHintLine$skillsLine
"@

    $modeNorm = ($AgentMode -replace '\s+', '').ToLowerInvariant()
    $stateBlock = switch ($modeNorm) {
        "turbo" { "EXECUTION MODE: TURBO AUTONOMOUS. Tools execute immediately without confirmation. Chain calls until built and verified." }
        "plan"  { "EXECUTION MODE: PLAN (READ-ONLY). Mutating file edits and state-modifying shell commands are BLOCKED. Investigate thoroughly with read_file/grep_search/glob_files, build a clear actionable plan using update_plan, and present it for approval." }
        default { "EXECUTION MODE: CONFIRMATION. Read-only tools auto-run; mutating file edits and shell commands ask the user for approval." }
    }

    $remaining = [Math]::Max(0, $MaxSteps - $Step + 1)
    $lowThresh = [Math]::Min(6, [Math]::Max(4, [int][Math]::Ceiling($MaxSteps * 0.15)))
    $budgetNote = if ($remaining -le $lowThresh) {
        "`n<turn-budget>Step $Step/$MaxSteps ($remaining remaining). LOW BUDGET: stop exploring, batch final verification, and conclude clearly with observed results.</turn-budget>"
    } else {
        "`n<turn-budget>Step $Step/$MaxSteps ($remaining remaining).</turn-budget>"
    }

    $formatNote = if (-not $UseNativeTools) {
        "`nFALLBACK FORMAT: Output ONLY <agent_tool>{`"action`": `"name`", ...}</agent_tool> with double-escaped \\\\ paths. Actions: list_dir(path), glob_files(path,pattern), grep_search(path,pattern), read_file(path,start_line,end_line), write_file(path,content), patch_file(path,target,replacement), multi_edit(path,edits), move_file(source,destination), delete_file(path), run_powershell(command,timeout_sec), export_pdf(html_path,pdf_path), update_plan(steps), web_search(query), fetch_webpage(url)."
    } else { "" }

    return "$($global:StrictAgentPromptV2)`n`n$envBlock`n`n$stateBlock$budgetNote$formatNote"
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

function global:Invoke-GrepSearch {
    param([string]$RootPath, [string]$Pattern, [string]$Filter = "*", [bool]$CaseSensitive = $false, [bool]$Literal = $false, [int]$MaxResults = 60)
    if ([string]::IsNullOrWhiteSpace($RootPath) -or -not (Test-Path -LiteralPath $RootPath)) {
        return @{ ok = $false; output = "Path not found: $RootPath" }
    }
    if ([string]::IsNullOrEmpty($Pattern)) { return @{ ok = $false; output = "Missing 'pattern' parameter." } }
    $cap = [Math]::Max(1, [Math]::Min($MaxResults, 120))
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

function global:Invoke-AgentToolV2 {
    param(
        $State, $Payload, [bool]$IsLocal, [string]$RemoteIp,
        [bool]$IsSessionAuthenticated = $false,
        [string]$AgentMode = "confirm",
        [string]$ChatId = "default",
        [int]$ContextLimit = 12288,
        $RunContext = $null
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
    $modeNorm = ($AgentMode -replace '\s+', '').ToLowerInvariant()
    $targetDesc = if ($Payload.command) { [string]$Payload.command } elseif ($Payload.path) { [string]$Payload.path } elseif ($Payload.source) { [string]$Payload.source } elseif ($Payload.query) { [string]$Payload.query } else { $action }

    # Plan Mode safety enforcement (strict read-only!)
    if ($modeNorm -eq "plan") {
        if ($action -in @("write_file","patch_file","multi_edit","append_to_file","move_file","delete_file","undo_last_edit","export_pdf","open_path")) {
            return @{ ok = $false; blockedByPlan = $true; output = "Plan mode (read-only) blocked '$action'. Continue investigating with read-only tools and record the planned edit in update_plan." }
        }
        if ($action -eq "run_powershell" -and (-not (Test-IsReadOnlyPowerShell -CommandText ([string]$Payload.command)))) {
            return @{ ok = $false; blockedByPlan = $true; output = "Plan mode (read-only) blocked this shell command because it may modify system state. Do not bypass it via wrappers; keep investigating read-only and include it in update_plan." }
        }
    }

    $snapId = ""
    $res = $null
    try {
        if ($action -eq "glob_files") {
            $res = Invoke-GlobFiles -RootPath ([string]$Payload.path) -Pattern ([string]$Payload.pattern) -MaxResults $(if ($Payload.max_results) { [int]$Payload.max_results } else { 80 })
            Write-AgentAuditLog -State $State -RemoteIp $RemoteIp -Action $action -Target "$($Payload.path) | $($Payload.pattern)" -Ok $res.ok
        }
        elseif ($action -eq "grep_search") {
            $flt = if ($Payload.filter) { [string]$Payload.filter } else { "*" }
            $maxR = if ($Payload.max_results) { [int]$Payload.max_results } else { 60 }
            $res = Invoke-GrepSearch -RootPath ([string]$Payload.path) -Pattern ([string]$Payload.pattern) -Filter $flt -CaseSensitive ([bool]$Payload.case_sensitive) -Literal ([bool]$Payload.literal) -MaxResults $maxR
            Write-AgentAuditLog -State $State -RemoteIp $RemoteIp -Action $action -Target "$($Payload.path) | $($Payload.pattern)" -Ok $res.ok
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
            $p = [string]$Payload.path
            if ([string]::IsNullOrWhiteSpace($p)) { return @{ ok = $false; validationError = $true; output = "Missing required 'path' parameter for read_file." } }
            $res = Invoke-AgentTool -State $State -Payload $Payload -IsLocal $IsLocal -RemoteIp $RemoteIp -IsSessionAuthenticated $true
        }
        elseif ($action -eq "write_file") {
            $p = [string]$Payload.path
            $hasContent = ($Payload -is [System.Collections.IDictionary] -and $Payload.ContainsKey("content")) -or ($null -ne $Payload.PSObject.Properties["content"])
            if ([string]::IsNullOrWhiteSpace($p)) { return @{ ok = $false; validationError = $true; output = "Missing required 'path' parameter." } }
            if (-not $hasContent -or $null -eq $Payload.content) { return @{ ok = $false; validationError = $true; output = "Missing required 'content' parameter for write_file (refusing to overwrite with empty content)." } }
            $snapId = Save-AgentSnapshot -State $State -ChatId $ChatId -Action $action -TargetPath $p
            $contentStr = [string]$Payload.content
            Write-FileAtomicSafe -FilePath $p -Content $contentStr -PreserveExistingBom $true
            $fi = Get-Item -LiteralPath $p
            $lineCnt = 1 + ([regex]::Matches($contentStr, "`n")).Count
            $lint = Test-CodeSyntaxAfterEdit -FilePath $p
            Write-AgentAuditLog -State $State -RemoteIp $RemoteIp -Action $action -Target $p -Ok $true
            $res = @{ ok = $true; snapshotId = $snapId; path = $p; diffTruncated = $false; output = "Saved: $p ($lineCnt lines, $($fi.Length) bytes).$lint" }
        }
        elseif ($action -eq "patch_file") {
            $p = [string]$Payload.path
            $hasTgt = ($Payload -is [System.Collections.IDictionary] -and $Payload.ContainsKey("target")) -or ($null -ne $Payload.PSObject.Properties["target"])
            $hasRep = ($Payload -is [System.Collections.IDictionary] -and $Payload.ContainsKey("replacement")) -or ($null -ne $Payload.PSObject.Properties["replacement"])
            if ([string]::IsNullOrWhiteSpace($p)) { return @{ ok = $false; validationError = $true; output = "Missing required 'path' parameter for patch_file." } }
            if (-not (Test-Path -LiteralPath $p -PathType Leaf)) { return @{ ok = $false; output = "File not found: $p" } }
            if (-not $hasTgt -or [string]::IsNullOrEmpty([string]$Payload.target)) { return @{ ok = $false; validationError = $true; output = "Missing required 'target' parameter for patch_file." } }
            if (-not $hasRep -or $null -eq $Payload.replacement) { return @{ ok = $false; validationError = $true; output = "Missing required 'replacement' parameter for patch_file (pass empty string explicitly to delete)." } }
            $tgt = [string]$Payload.target; $rep = [string]$Payload.replacement
            $orig = [System.IO.File]::ReadAllText($p, [System.Text.Encoding]::UTF8)
            $eol = if ($orig.Contains("`r`n")) { "`r`n" } else { "`n" }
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
            $p = [string]$Payload.path
            $edits = @($Payload.edits)
            if ([string]::IsNullOrWhiteSpace($p)) { return @{ ok = $false; validationError = $true; output = "Missing required 'path' parameter for multi_edit." } }
            if (-not (Test-Path -LiteralPath $p -PathType Leaf)) { return @{ ok = $false; output = "File not found: $p" } }
            if (-not $edits -or $edits.Count -eq 0) { return @{ ok = $false; validationError = $true; output = "Missing non-empty 'edits' array." } }
            $orig = [System.IO.File]::ReadAllText($p, [System.Text.Encoding]::UTF8)
            $eol = if ($orig.Contains("`r`n")) { "`r`n" } else { "`n" }
            # Single-pass atomic validation on a working copy before touching disk (Continue pattern)
            $working = $orig; $strategies = @()
            for ($ei = 0; $ei -lt $edits.Count; $ei++) {
                $ed = $edits[$ei]
                if ($null -eq $ed -or $null -eq $ed.target -or $null -eq $ed.replacement) {
                    return @{ ok = $false; validationError = $true; output = "multi_edit aborted (no files modified): edit #$($ei + 1) missing 'target' or 'replacement'." }
                }
                $m = Find-TextBlockMatch -Original $working -Target ([string]$ed.target) -Replacement ([string]$ed.replacement)
                if (-not $m.Found) {
                    return @{ ok = $false; ambiguous = [bool]$m.Ambiguous; output = "multi_edit aborted (no files modified) at edit #$($ei + 1): $($m.Reason)" }
                }
                $repS = [string]$ed.replacement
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
            $p = [string]$Payload.path
            $hasContent = ($Payload -is [System.Collections.IDictionary] -and $Payload.ContainsKey("content")) -or ($null -ne $Payload.PSObject.Properties["content"])
            if ([string]::IsNullOrWhiteSpace($p)) { return @{ ok = $false; validationError = $true; output = "Missing 'path' parameter." } }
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
            $src = [string]$Payload.source; $dst = [string]$Payload.destination
            if ([string]::IsNullOrWhiteSpace($src) -or -not (Test-Path -LiteralPath $src -PathType Leaf)) { return @{ ok = $false; output = "Source file not found: $src" } }
            if ([string]::IsNullOrWhiteSpace($dst)) { return @{ ok = $false; validationError = $true; output = "Missing 'destination' parameter." } }
            # If destination is an existing directory, resolve exact leaf file path so Undo never moves the whole folder!
            if (Test-Path -LiteralPath $dst -PathType Container) {
                $dst = Join-Path $dst (Split-Path -Leaf $src)
            }
            $snapId = Save-AgentSnapshot -State $State -ChatId $ChatId -Action $action -TargetPath $src -DestPath $dst
            $parent = Split-Path -Parent $dst
            if ($parent -and -not (Test-Path -LiteralPath $parent)) { New-Item -ItemType Directory -Force -Path $parent | Out-Null }
            Move-Item -LiteralPath $src -Destination $dst -Force
            Write-AgentAuditLog -State $State -RemoteIp $RemoteIp -Action $action -Target "$src -> $dst" -Ok $true
            $res = @{ ok = $true; snapshotId = $snapId; path = $src; output = "Moved: $src -> $dst" }
        }
        elseif ($action -eq "delete_file") {
            $p = [string]$Payload.path
            if ([string]::IsNullOrWhiteSpace($p) -or -not (Test-Path -LiteralPath $p -PathType Leaf)) { return @{ ok = $false; output = "File not found: $p" } }
            $snapId = Save-AgentSnapshot -State $State -ChatId $ChatId -Action $action -TargetPath $p
            Remove-Item -LiteralPath $p -Force
            Write-AgentAuditLog -State $State -RemoteIp $RemoteIp -Action $action -Target $p -Ok $true
            $res = @{ ok = $true; snapshotId = $snapId; path = $p; output = "Deleted (undo snapshot saved): $p" }
        }
        elseif ($action -eq "undo_last_edit") {
            $reqSnap = if ($Payload.snapshot_id) { ([string]$Payload.snapshot_id).Trim() } elseif ($Payload.snapshotId) { ([string]$Payload.snapshotId).Trim() } else { "" }
            $ur = Restore-AgentSnapshot -State $State -ChatId $ChatId -SnapshotId $reqSnap
            Write-AgentAuditLog -State $State -RemoteIp $RemoteIp -Action $action -Target "$($ur.snapshotId) ($($ur.path))" -Ok ([bool]$ur.ok)
            $res = @{ ok = [bool]$ur.ok; output = $(if ($ur.ok) { [string]$ur.message } else { [string]$ur.error }) }
        }
        elseif ($action -eq "run_powershell") {
            $cmd = [string]$Payload.command
            if ([string]::IsNullOrWhiteSpace($cmd)) { return @{ ok = $false; validationError = $true; output = "Missing 'command' parameter." } }
            $policyBlock = Test-DangerousAgentCommand -State $State -CommandText $cmd
            if ($policyBlock) {
                Write-AgentAuditLog -State $State -RemoteIp $RemoteIp -Action "POLICY_BLOCKED_SHELL" -Target $cmd -Ok $false
                return @{ ok = $false; output = $policyBlock }
            }
            $timeoutSec = 60
            if ($null -ne $Payload.timeout_sec) { $tVal = [int]$Payload.timeout_sec; if ($tVal -ge 5 -and $tVal -le 120) { $timeoutSec = $tVal } }
            $defaultDir = if ($State.RootDir -and (Test-Path -LiteralPath $State.RootDir)) { $State.RootDir } else { [Environment]::GetFolderPath("Desktop") }
            $sessId = if ($Payload.session_id) { ([string]$Payload.session_id).Trim() } else { "" }
            if ($sessId -and [bool]$Payload.reset) { Save-ShellSessionCwd -State $State -SessionId $sessId -Cwd $defaultDir }
            $workDir = if ($sessId) { Get-ShellSessionCwd -State $State -SessionId $sessId -DefaultDir $defaultDir } else { $defaultDir }

            $marker = "__ONYX_CWD__"
            $utf8Boot = "[Console]::InputEncoding = [Text.UTF8Encoding]::new(`$false); [Console]::OutputEncoding = [Text.UTF8Encoding]::new(`$false); `$OutputEncoding = [Console]::OutputEncoding; `$ProgressPreference = 'SilentlyContinue'; if (`$PSVersionTable.PSVersion.Major -lt 6) { `$PSDefaultParameterValues = @{ 'Get-Content:Encoding'='UTF8'; 'Set-Content:Encoding'='UTF8'; 'Add-Content:Encoding'='UTF8'; 'Out-File:Encoding'='UTF8' } }"
            # Place command on its own lines inside try/catch/finally so trailing # comments, errors, or early exit NEVER hide failures or break CWD persistence!
            $fullScript = if ($sessId) {
                "$utf8Boot`n`$__ok = `$true; `$LASTEXITCODE = 0`ntry {`n$cmd`n`$__ok = `$?`n} catch {`n`$__ok = `$false`n[Console]::Error.WriteLine(`$_.Exception.Message)`n} finally {`n`$__ec = if (`$LASTEXITCODE -and `$LASTEXITCODE -ne 0) { `$LASTEXITCODE } elseif (-not `$__ok) { 1 } else { 0 }`nWrite-Output (`"`n$marker`" + (Get-Location).Path)`n}`nexit `$__ec"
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
            try {
                $proc = [System.Diagnostics.Process]::Start($psi)
                # Bounded incremental native CLR async readers cap RAM at 4 MB stdout / 1 MB stderr (chatbox pattern)
                $outTask = if ('OnyxBoundedStreamReader' -as [type]) { [OnyxBoundedStreamReader]::ReadAsync($proc.StandardOutput, 4194304) } else { $proc.StandardOutput.ReadToEndAsync() }
                $errTask = if ('OnyxBoundedStreamReader' -as [type]) { [OnyxBoundedStreamReader]::ReadAsync($proc.StandardError, 1048576) } else { $proc.StandardError.ReadToEndAsync() }

                $deadline = [DateTime]::UtcNow.AddSeconds($timeoutSec)
                $cancelledMidRun = $false
                $exited = $false
                while ([DateTime]::UtcNow -lt $deadline) {
                    if ($proc.WaitForExit(200)) { $exited = $true; break }
                    if ($RunContext -and $RunContext.CancelRequested) { $cancelledMidRun = $true; break }
                }

                if ($cancelledMidRun) {
                    Stop-ProcessTree -Process $proc
                    Write-AgentAuditLog -State $State -RemoteIp $RemoteIp -Action $action -Target "$cmd (CANCELLED)" -Ok $false
                    $res = @{ ok = $false; exitCode = -1; cancelled = $true; output = "[Cancelled by user — process tree terminated]" }
                } elseif (-not $exited) {
                    Stop-ProcessTree -Process $proc
                    $partialOut = if ($outTask.Wait(400)) { $outTask.Result } else { "" }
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
            # Delegate remaining read/utility actions (list_dir, read_file, export_pdf, web_search, fetch_webpage, open_path)
            $res = Invoke-AgentTool -State $State -Payload $Payload -IsLocal $IsLocal -RemoteIp $RemoteIp -IsSessionAuthenticated $true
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
    param([array]$Messages, [int]$ContextLimit = 12288, [int]$ReserveTokens = 2000)
    $list = @($Messages)
    if ($list.Count -le 8) { return $list }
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

    $totalChars = 0; foreach ($x in $cloned) { $totalChars += (Get-MessageWeightChars $x) }
    if ($totalChars -le $budgetChars) { return @($cloned.ToArray()) }

    # Preserve leading system prompt(s) + initial user task
    $headEnd = 0
    while ($headEnd -lt $cloned.Count -and $cloned[$headEnd].role -eq "system") { $headEnd++ }
    $origTaskText = ""
    if ($headEnd -lt $cloned.Count -and $cloned[$headEnd].role -eq "user") {
        $origTaskText = ([string]$cloned[$headEnd].content -replace '\s+', ' ').Trim()
        if ($origTaskText.Length -gt 240) { $origTaskText = $origTaskText.Substring(0, 240) + "..." }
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
    if ($cut -le $headEnd) { return @($cloned.ToArray()) }

    # Build structured 8-section summary + folded file signatures (mini-SWE-agent + Roo Code pattern)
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
            if ($errsSeen.Count -lt 5) { [void]$errsSeen.Add($eLine) }
        }
        if ($om.tool_name -eq "update_plan") { $planSnap = $txt }
        elseif ($om.role -eq "assistant" -and $txt.Length -ge 20 -and $decisions.Count -lt 3) {
            $dl = ($txt -replace '\s+', ' ').Trim(); if ($dl.Length -gt 140) { $dl = $dl.Substring(0, 140) + "..." }
            [void]$decisions.Add($dl)
        }
        elseif ($om.role -eq "tool" -and $txt.Length -gt 0 -and $keyOuts.Count -lt 5) {
            $ko = ($txt -replace '\s+', ' ').Trim(); if ($ko.Length -gt 140) { $ko = $ko.Substring(0, 140) + "..." }
            [void]$keyOuts.Add("[$($om.tool_name)] $ko")
        }
    }
    $folded = Get-FoldedFileSignatures -Messages $older -MaxChars 1200
    $sumParts = @("[CONTEXT COMPACTION SUMMARY — earlier turns condensed cleanly]")
    if ($origTaskText) { $sumParts += "Task: $origTaskText" }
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
    $toolNamesRe = '(?:list_dir|glob_files|grep_search|read_file|write_file|patch_file|multi_edit|append_to_file|move_file|delete_file|undo_last_edit|run_powershell|update_plan|load_skill|export_pdf|web_search|fetch_webpage|open_path|screenshot)'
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

function global:Invoke-ExecuteServerAgentLoop {
    param($State, $Run)
    $modelName = [string]$Run.Model
    $modeNorm = ([string]$Run.AgentMode -replace '\s+', '').ToLowerInvariant()
    if ($modeNorm -notin @("plan","confirm","turbo")) { $modeNorm = "confirm" }
    $maxSteps = if ($Run.MaxSteps -gt 0) { [Math]::Max(5, [Math]::Min(150, [int]$Run.MaxSteps)) } else { 25 }
    $chatId = if ($Run.ChatId) { [string]$Run.ChatId } else { "default" }
    $remoteIp = if ($Run.RemoteIp) { [string]$Run.RemoteIp } else { "127.0.0.1" }
    $isLocal = [bool]$Run.IsLocal

    $sysProf = Get-SystemHardwareProfile -State $State
    # Reuse cached /api/tags + digest-keyed /api/show metadata so modelMaxCtx, supportsThink, supportsTools & vision are exact!
    $availAll = if (Get-Command Get-AvailableModels -ErrorAction SilentlyContinue) { Get-AvailableModels -State $State -AllowUncensored $true } else { $null }
    $activeMeta = if ($availAll -and $availAll.models) { $availAll.models | Where-Object { $_.id -eq $modelName } | Select-Object -First 1 } else { $null }
    $modelCtxLimit = if ($activeMeta -and $activeMeta.ctx -gt 0) { [int]$activeMeta.ctx }
                     elseif ($sysProf.defaultCtx) { [int]$sysProf.defaultCtx } else { 12288 }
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
    $consecutiveMistakes = 0
    $maxConsecutiveMistakes = 4
    $truncationRetries = 0
    $validationRetries = 0
    $nudgedOnce = $false
    $editedCleanFiles = @{}
    $dirtyExecFiles = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
    $verifyNudged = $false
    $forceTextToolsOnce = $false
    $allowInSession = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)

    try {
        for ($step = 1; $step -le $maxSteps; $step++) {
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

            # Build per-step dynamic system prompt + boundary-aligned compaction
            $dynPrompt = Get-DynamicAgentSystemPromptV2 -State $State -AgentMode $modeNorm -UseNativeTools $stepToolsOk -Step $step -MaxSteps $maxSteps
            $reqMsgs = New-Object System.Collections.ArrayList
            $userSys = if ($Run.UserSystemPrompt) { [string]$Run.UserSystemPrompt } else { "" }
            $fullSys = if ($userSys) { "$userSys`n`n$dynPrompt" } else { $dynPrompt }
            [void]$reqMsgs.Add(@{ role = "system"; content = $fullSys })
            foreach ($mm in $messages) { if ($mm.role -ne "system") { [void]$reqMsgs.Add($mm) } }
            $preparedMsgs = @(Invoke-CompactAgentMessages -Messages (Repair-ConversationToolSequence -Messages $reqMsgs.ToArray()) -ContextLimit $modelCtxLimit -ReserveTokens ([int]($modelCtxLimit * 0.20)))

            # Build Ollama /api/chat streaming payload (counting both content & tool_calls JSON in prompt estimate!)
            $promptChars = 0
            foreach ($pm in $preparedMsgs) {
                $promptChars += ([string]$pm.content).Length
                if ($pm.tool_calls) { try { $promptChars += (ConvertTo-JsonLarge -InputObject $pm.tool_calls).Length } catch { $promptChars += 256 } }
            }
            $estTok = [int][Math]::Ceiling($promptChars / 3.4) + $(if ($stepToolsOk) { 1900 } else { 400 })
            $safeNumPred = [Math]::Max(1024, [Math]::Min($(if ($modelCtxLimit -le 12288) { 6144 } else { 8192 }), $modelCtxLimit - $estTok - 256))
            $opts = @{ num_ctx = $modelCtxLimit; num_predict = $safeNumPred }
            if ((-not $wantThink) -and ($stepModel -match 'qwen3')) { $opts.temperature = 0.7; $opts.top_p = 0.8; $opts.top_k = 20; $opts.repeat_penalty = 1.0 }
            if ($Run.Temperature -ne $null) { $opts.temperature = [double]$Run.Temperature }

            $olPayload = @{ model = $stepModel; messages = $preparedMsgs; options = $opts; stream = $true }
            if ($stepThinkOk) { $olPayload.think = if ($stepModel -match 'gpt-oss') { if ($wantThink) { $true } else { "low" } } else { $wantThink } }
            if ($stepToolsOk) { $olPayload.tools = $global:AgentToolsSchemaV2 }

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

            $pb = [System.Text.Encoding]::UTF8.GetBytes((ConvertTo-JsonLarge -InputObject $olPayload))
            $partialThink = New-Object System.Text.StringBuilder
            $partialText = New-Object System.Text.StringBuilder
            $partialToolCalls = New-Object System.Collections.ArrayList
            $doneReason = ""
            $evalCount = 0; $evalDur = 0
            $thinkChunks = 0; $textChunks = 0; $brokeThinkLoop = $false; $brokeTextLoop = $false
            $httpReq = $null; $resp = $null; $rdr = $null
            $toolParseRecover = $false
            $toolParseErrMsg = ""
            $stepAttempts = 0; $stepCtxCur = $modelCtxLimit; $stepToolsCur = $stepToolsOk; $stepDoneHttp = $false
            while (-not $stepDoneHttp) {
                $stepAttempts++
                $httpReq = $null; $resp = $null; $rdr = $null
                $gotAnyChunk = $false
                try {
                    if ($stepAttempts -gt 1) {
                        $estTokR = [int][Math]::Ceiling($promptChars / 3.4) + $(if ($stepToolsCur) { 1900 } else { 400 })
                        $safePredR = [Math]::Max(512, [Math]::Min($(if ($stepCtxCur -le 12288) { 4096 } else { 6144 }), $stepCtxCur - $estTokR - 256))
                        $optsR = @{ num_ctx = $stepCtxCur; num_predict = $safePredR }
                        if ((-not $wantThink) -and ($stepModel -match 'qwen3')) { $optsR.temperature = 0.7; $optsR.top_p = 0.8; $optsR.top_k = 20; $optsR.repeat_penalty = 1.0 }
                        if ($Run.Temperature -ne $null) { $optsR.temperature = [double]$Run.Temperature }
                        $olPayloadR = @{ model = $stepModel; messages = $preparedMsgs; options = $optsR; stream = $true }
                        if ($stepThinkOk) { $olPayloadR.think = if ($stepModel -match 'gpt-oss') { if ($wantThink) { $true } else { "low" } } else { $wantThink } }
                        if ($stepToolsCur) { $olPayloadR.tools = $global:AgentToolsSchemaV2 }
                        $pb = [System.Text.Encoding]::UTF8.GetBytes((ConvertTo-JsonLarge -InputObject $olPayloadR))
                    }
                    $httpReq = [System.Net.HttpWebRequest]::Create("http://127.0.0.1:11434/api/chat")
                    $httpReq.Method = "POST"; $httpReq.ContentType = "application/json; charset=utf-8"
                    $httpReq.Timeout = 180000; $httpReq.ReadWriteTimeout = 60000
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
                        # Thinking repetition loop breaker + text chunk repetition loop breaker (Gemini CLI + Onyx stream guard)
                        if ($tDelta -and $partialText.Length -eq 0 -and $partialToolCalls.Count -eq 0) {
                            if (($thinkChunks -ge 1600) -or ($partialThink.Length -ge 6400) -or (($thinkChunks % 24 -eq 0) -and (Test-ThinkingRepetitionLoop -ThinkText $partialThink.ToString()))) {
                                $brokeThinkLoop = $true; try { $httpReq.Abort() } catch {}; break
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
                        # Self-heal transient Ollama HTTP 500/502/503 (slot unwind / VRAM OOM / parser crash) before emitting chunks
                        if ((-not $gotAnyChunk) -and $stepAttempts -le 2 -and ($ei.StatusCode -in @(500, 502, 503) -or $ei.Message -match '500|503|runner|terminated|busy')) {
                            $waitMs = if ($stepAttempts -eq 1) { 1500 } else { 2500 }
                            $stepCtxCur = [Math]::Max(4096, [int]($stepCtxCur * 0.72))
                            if ($stepAttempts -eq 2 -and $stepToolsCur) { $stepToolsCur = $false }
                            $modelCtxLimit = $stepCtxCur
                            Add-AgentRunEvent -State $State -Run $Run -Type "notice" -Data @{ message = "Ollama returned HTTP $($ei.StatusCode) — retrying with safer context ($stepCtxCur)..." }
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
                $wantThink = $false
                # Let llama-server cleanly release slot 0 after HTTP Abort before next step
                Start-Sleep -Milliseconds 650
                Add-AgentRunEvent -State $State -Run $Run -Type "notice" -Data @{ message = "Repetitive thinking detected — switching step to direct execution." }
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
                        foreach ($ak in $argsObj.Keys) { $pay[[string]$ak] = $argsObj[$ak] }
                    } elseif ($argsObj) {
                        foreach ($prop in $argsObj.PSObject.Properties) { $pay[$prop.Name] = $prop.Value }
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

            # No tool calls -> check post-edit verification gate once before concluding!
            if ($parsedCalls.Count -eq 0) {
                if ($dirtyExecFiles.Count -gt 0 -and (-not $verifyNudged) -and ($maxSteps - $step) -ge 2) {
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

            # Execute each tool call (with Confirm-mode confirmId verification, loop hashing, ValidationLoop, and mistake limit)
            foreach ($pc in $parsedCalls) {
                if ($Run.CancelRequested) { break }
                $tp = $pc.payload
                $tName = [string]$tp.action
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

                $execData = Invoke-AgentToolV2 -State $State -Payload $tp -IsLocal $isLocal -RemoteIp $remoteIp -IsSessionAuthenticated $true -AgentMode $modeNorm -ChatId $chatId -ContextLimit $modelCtxLimit -RunContext $Run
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

                if (-not $execData.ok) {
                    $consecutiveMistakes++
                    if ($execData.validationError) { $validationRetries++ }
                } else {
                    $consecutiveMistakes = 0
                    $validationRetries = 0
                }

                $loopHint = ""
                if ($execData.validationError -and $validationRetries -ge 2) { $loopHint = "`n`n" + $global:AgentRetryDirectives.ValidationLoop }
                elseif ($repeats -ge 2) { $loopHint = "`n`n" + $global:AgentRetryDirectives.RepeatWarning }
                if ($execData.alreadyApplied) { $loopHint = "`n[Note: this edit is already present — continue to the next step.]" }

                # Track freshly edited files so redundant post-edit read_file gets nudged and unverified scripts trigger a 1-time check
                if ($execData.ok) {
                    $normPath = if ($tp.path) { ([string]$tp.path).Trim().ToLowerInvariant() } else { "" }
                    if ($tName -in @("write_file","patch_file","multi_edit","append_to_file") -and $normPath) {
                        $editedCleanFiles[$normPath] = @{ Action = $tName; DiffTruncated = [bool]$execData.diffTruncated }
                        $extDirty = [System.IO.Path]::GetExtension($normPath)
                        if ($extDirty -in @(".ps1",".psm1",".py",".js",".mjs",".cjs",".bat",".cmd")) {
                            [void]$dirtyExecFiles.Add([string]$tp.path)
                            $verifyNudged = $false
                        }
                    } elseif ($tName -eq "read_file" -and $normPath -and $editedCleanFiles.ContainsKey($normPath)) {
                        $ef = $editedCleanFiles[$normPath]
                        $hasRange = ($null -ne $tp.start_line -and [int]$tp.start_line -gt 1) -or ($null -ne $tp.end_line -and [int]$tp.end_line -gt 0)
                        if (-not $ef.DiffTruncated -and (-not $hasRange)) {
                            $loopHint += "`n[Hint: This file has not changed since the complete diff returned by $($ef.Action) above. Trust the diff snippet to save steps.]"
                        }
                    } elseif ($tName -in @("undo_last_edit","delete_file","move_file")) {
                        $editedCleanFiles.Clear()
                    } elseif ($tName -eq "run_powershell") {
                        $editedCleanFiles.Clear()
                        $dirtyExecFiles.Clear()
                    } elseif ($tName -eq "export_pdf") {
                        $dirtyExecFiles.Clear()
                    }
                } elseif ($tName -eq "run_powershell") {
                    $editedCleanFiles.Clear()
                    $dirtyExecFiles.Clear()
                }

                Add-AgentRunEvent -State $State -Run $Run -Type "tool_result" -Data @{
                    id = $pc.id; action = $tName; ok = [bool]$execData.ok
                    output = [string]$execData.output
                    payload = $tp
                    snapshotId = [string]$execData.snapshotId
                    imageUrl = [string]$execData.imageUrl
                    imageHash = [string]$execData.imageHash
                    planSteps = $execData.planSteps
                    step = $step
                }

                $toolMsg = if ($usedNative) {
                    @{ role = "tool"; tool_name = $tName; tool_call_id = $pc.id; content = "[RESULT $tName]: ok=$($execData.ok)`n$($execData.output)$loopHint" }
                } else {
                    @{ role = "user"; content = "[RESULT $tName]: ok=$($execData.ok)`n$($execData.output)$loopHint" }
                }
                if ($execData.imageBase64) { $toolMsg.images = @([string]$execData.imageBase64) }
                [void]$messages.Add($toolMsg)

                # Hard doom-loop / mistake-limit stop (prevents burning 25 steps on hopeless loops)
                if ($repeats -ge 4) {
                    $Run.FinalContent = "$replyStr`n`n*(Stopped automatically: doom-loop detected — '$tName' repeated $repeats times with identical outcome.)*".Trim()
                    $Run.Status = "done"
                    Add-AgentRunEvent -State $State -Run $Run -Type "notice" -Data @{ message = "Doom-loop stopped automatically ($tName repeated $repeats times)." }
                    return
                }
                if ($consecutiveMistakes -ge $maxConsecutiveMistakes) {
                    $Run.FinalContent = "$replyStr`n`n*(Stopped automatically: $consecutiveMistakes consecutive tool errors reached mistake limit.)*".Trim()
                    $Run.Status = "done"
                    Add-AgentRunEvent -State $State -Run $Run -Type "notice" -Data @{ message = "Mistake limit reached ($consecutiveMistakes consecutive errors)." }
                    return
                }
            }

            if ($step -eq $maxSteps) {
                $Run.FinalContent = "$replyStr`n`n*(Reached maximum agent step budget: $maxSteps steps.)*".Trim()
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
            error = $Run.Error
        }
    }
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
    $parsedMaxSteps = 25
    if ($Payload.maxSteps) {
        try { $parsedMaxSteps = [Math]::Max(5, [Math]::Min(150, [int]$Payload.maxSteps)) } catch { $parsedMaxSteps = 25 }
    }
    $run = [hashtable]::Synchronized(@{
        Id = $runId
        ChatId = if ($Payload.chatId) { [string]$Payload.chatId } else { "default" }
        Model = [string]$Payload.model
        AgentMode = if ($Payload.agentMode) { [string]$Payload.agentMode } else { "confirm" }
        ThinkMode = if ($Payload.thinkMode) { [string]$Payload.thinkMode } else { "off" }
        ThinkEnabled = [bool]$Payload.thinkEnabled
        Temperature = if ($Payload.options -and $null -ne $Payload.options.temperature) { [double]$Payload.options.temperature } else { $null }
        RequestedNumCtx = $reqCtx
        UserSystemPrompt = if ($Payload.userSystemPrompt) { [string]$Payload.userSystemPrompt } else { "" }
        MaxSteps = $parsedMaxSteps
        InitialMessages = @($Payload.messages)
        IsLocal = $IsLocal
        RemoteIp = $RemoteIp
        Status = "running"
        CancelRequested = $false
        ActiveRequestId = ""
        PendingConfirm = $null
        ConfirmDecision = ""
        Events = [System.Collections.ArrayList]::Synchronized((New-Object System.Collections.ArrayList))
        PlanSteps = @()
        FinalThinking = ""
        FinalContent = ""
        LastSpeed = ""
        Error = ""
        CreatedUtc = [DateTime]::UtcNow
        UpdatedUtc = [DateTime]::UtcNow
        CompletedUtc = [DateTime]::MinValue
    })

    [System.Threading.Monitor]::Enter($State.AgentRunsLock)
    try {
        $State.AgentRuns[$runId] = $run
    } finally { [System.Threading.Monitor]::Exit($State.AgentRunsLock) }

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
        else { return $null }
        $evs = @()
        $start = [Math]::Max(0, $Since)
        for ($i = $start; $i -lt $run.Events.Count; $i++) { $evs += $run.Events[$i] }
        return @{
            ok = $true; runId = $run.Id; chatId = $run.ChatId; status = $run.Status
            pendingConfirm = $run.PendingConfirm; planSteps = @($run.PlanSteps)
            nextSeq = $run.Events.Count; events = $evs; liveStep = [int]$run.LiveStep
            thinking = $run.FinalThinking; content = $run.FinalContent; speed = $run.LastSpeed; error = $run.Error
        }
    } finally { [System.Threading.Monitor]::Exit($State.AgentRunsLock) }
}
