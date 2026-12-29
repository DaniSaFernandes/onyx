# Onyx Agent Engine v2 — Hardened Native Multi-Step Agent Harness (PowerShell 5.1 + Ollama)
# Implements P0+P1+P2 upgrades inspired by 20 leading open-source agent repos (zero extra dependencies).

$global:ReadOnlyAgentTools = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
foreach ($rt in @("list_dir", "read_file", "grep_search", "glob_files", "web_search", "fetch_webpage", "load_skill", "update_plan", "screenshot")) {
    [void]$global:ReadOnlyAgentTools.Add($rt)
}

$global:MutatingAgentTools = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
foreach ($mt in @("write_file", "patch_file", "multi_edit", "append_to_file", "move_file", "delete_file")) {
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
2. INSPECT BEFORE EDITING:
   - Use glob_files / grep_search / read_file (with start_line/end_line) to inspect existing files before editing.
   - Prefer patch_file or multi_edit for targeted changes; avoid overwriting large files unnecessarily.
   - Never repeat the same exact tool call after it succeeds or returns the same error.
3. WINDOWS POWERSHELL 5.1 RULES:
   - PowerShell 5.1 has NO && or || chaining. Use ';' and check `$LASTEXITCODE.
   - Do NOT assume POSIX commands (head, tail, grep, rm -rf). Use Select-Object, Select-String, Remove-Item -Recurse -Force.
   - For large apps/reports, write a clean skeleton first, then add sections via patch_file / multi_edit / append_to_file.
4. VERIFICATION IRON LAW:
   - Never claim something works, is fixed, or passes without running fresh verification evidence in this session (EXITCODE=0, syntax check, or file check).
   - If write_file / patch_file / multi_edit returns [SYNTAX ERROR], fix it immediately before continuing.
   - Never fabricate file contents, tool output, or URLs.
5. PLANNING & PIVOTING:
   - For multi-step tasks (3+ steps), maintain a short checklist with update_plan and mark steps done as you finish them.
   - If an approach fails twice with the same error, step back, re-read the output, and change strategy.
"@

$global:AgentToolsSchemaV2 = @(
    @{ type = "function"; function = @{ name = "list_dir"; description = "List files and subdirectories in a Windows folder with sizes and timestamps."; parameters = @{ type = "object"; required = @("path"); properties = @{ path = @{ type = "string"; description = "Directory path" }; recursive = @{ type = "boolean"; description = "Optional recursive listing (max 150)" }; filter = @{ type = "string"; description = "Optional wildcard filter such as *.ps1" } } } } },
    @{ type = "function"; function = @{ name = "glob_files"; description = "Find files matching a wildcard pattern recursively (skips .git/node_modules/bin/obj), sorted by newest first."; parameters = @{ type = "object"; required = @("path", "pattern"); properties = @{ path = @{ type = "string"; description = "Root directory to search" }; pattern = @{ type = "string"; description = "Wildcard pattern like *.js or *config*" }; max_results = @{ type = "integer"; description = "Max results (default 80, max 150)" } } } } },
    @{ type = "function"; function = @{ name = "grep_search"; description = "Search text or regex inside files in a directory and return matching file:line: text lines (skips .git/node_modules/binaries)."; parameters = @{ type = "object"; required = @("path", "pattern"); properties = @{ path = @{ type = "string"; description = "File or directory to search" }; pattern = @{ type = "string"; description = "Literal text or regex pattern" }; filter = @{ type = "string"; description = "Optional filename wildcard filter e.g. *.ps1" }; case_sensitive = @{ type = "boolean"; description = "Default false" }; literal = @{ type = "boolean"; description = "Treat pattern as plain literal string (default false)" }; max_results = @{ type = "integer"; description = "Max matches (default 60, max 120)" } } } } },
    @{ type = "function"; function = @{ name = "read_file"; description = "Read a UTF-8 file from disk with optional 1-based start_line and end_line."; parameters = @{ type = "object"; required = @("path"); properties = @{ path = @{ type = "string"; description = "Full Windows file path" }; start_line = @{ type = "integer"; description = "1-based start line" }; end_line = @{ type = "integer"; description = "1-based end line (0 for EOF)" } } } } },
    @{ type = "function"; function = @{ name = "write_file"; description = "Create or overwrite a UTF-8 file cleanly. Creates parent folders, saves undo snapshot, and runs syntax check."; parameters = @{ type = "object"; required = @("path", "content"); properties = @{ path = @{ type = "string"; description = "Full Windows file path" }; content = @{ type = "string"; description = "UTF-8 file content" } } } } },
    @{ type = "function"; function = @{ name = "patch_file"; description = "Replace a text block (target -> replacement) using tolerant matching (exact, trimmed, Unicode-normalized, relative-indent). Saves undo snapshot and runs syntax check."; parameters = @{ type = "object"; required = @("path", "target", "replacement"); properties = @{ path = @{ type = "string"; description = "Full Windows file path" }; target = @{ type = "string"; description = "Existing text block to replace" }; replacement = @{ type = "string"; description = "New replacement text" } } } } },
    @{ type = "function"; function = @{ name = "multi_edit"; description = "Apply multiple edits atomically to a single file (validates all edits before touching disk, single undo snapshot, single syntax check)."; parameters = @{ type = "object"; required = @("path", "edits"); properties = @{ path = @{ type = "string"; description = "Full Windows file path" }; edits = @{ type = "array"; description = "List of {target, replacement} edits"; items = @{ type = "object"; required = @("target", "replacement"); properties = @{ target = @{ type = "string" }; replacement = @{ type = "string" } } } } } } } },
    @{ type = "function"; function = @{ name = "append_to_file"; description = "Append text/code chunks to the end of a file (saves undo snapshot)."; parameters = @{ type = "object"; required = @("path", "content"); properties = @{ path = @{ type = "string"; description = "Full Windows file path" }; content = @{ type = "string"; description = "Chunk to append" } } } } },
    @{ type = "function"; function = @{ name = "move_file"; description = "Move or rename a file (saves undo snapshot so Undo moves it back)."; parameters = @{ type = "object"; required = @("source", "destination"); properties = @{ source = @{ type = "string"; description = "Existing file path" }; destination = @{ type = "string"; description = "Target file path" } } } } },
    @{ type = "function"; function = @{ name = "delete_file"; description = "Delete a file (saves a backup snapshot first so Undo can restore it)."; parameters = @{ type = "object"; required = @("path"); properties = @{ path = @{ type = "string"; description = "File path to delete" } } } } },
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

    # Reject any file redirections (> >>), assignments (=, +=), or static mutating member calls
    $redirs = $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.FileRedirectionAst] }, $true)
    if ($redirs -and $redirs.Count -gt 0) { return $false }
    $assigns = $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.AssignmentStatementAst] }, $true)
    if ($assigns -and $assigns.Count -gt 0) { return $false }
    if ($CommandText -match '(?i)(WriteAllText|WriteAllBytes|AppendAllText|WriteAllLines|Delete\(|Move\(|Copy\(|CreateDirectory|Start-Process|Stop-Process|Remove-Item|Set-Content|Add-Content|Out-File|New-Item|Rename-Item|Move-Item|Copy-Item|Invoke-Expression|\biex\b|\brm\b|\bdel\b|\berase\b|\bmkdir\b|\brmdir\b|\bren\b|\bmv\b|\bcp\b|winget|choco|npm\s+install|pip\s+install|curl\s+-o|Invoke-WebRequest.*-OutFile|Set-ExecutionPolicy|reg\s+add|reg\s+delete|sc\s+|schtasks|taskkill)') {
        return $false
    }

    $allowedCmds = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
    foreach ($ac in @(
        "Get-Content","Get-ChildItem","Get-Item","Get-ItemProperty","Select-String","Select-Object","Where-Object",
        "ForEach-Object","Sort-Object","Group-Object","Measure-Object","Format-Table","Format-List","Out-String",
        "Test-Path","Resolve-Path","Split-Path","Join-Path","Get-Date","Get-Location","Get-Process","Get-Service",
        "Get-NetTCPConnection","Get-NetIPAddress","Get-Command","Get-FileHash","ConvertFrom-Json","ConvertTo-Json",
        "Write-Output","Write-Host","dir","ls","cat","type","pwd","echo","findstr","where.exe","whoami","hostname",
        "Get-CimInstance","Get-PSDrive","Get-ComputerInfo","nvidia-smi","python","node","git"
    )) { [void]$allowedCmds.Add($ac) }

    $cmdAsts = $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] }, $true)
    if (-not $cmdAsts -or $cmdAsts.Count -eq 0) { return $false }
    foreach ($ca in $cmdAsts) {
        $name = $ca.GetCommandName()
        if (-not $name -or -not $allowedCmds.Contains($name)) { return $false }
        if ($name -ieq "git") {
            $sub = if ($ca.CommandElements.Count -ge 2) { $ca.CommandElements[1].Extent.Text.ToLowerInvariant() } else { "" }
            if ($sub -notin @("status","diff","log","show","branch","tag","rev-parse","ls-files","--version")) { return $false }
        }
        if ($name -ieq "node") {
            $sub = if ($ca.CommandElements.Count -ge 2) { $ca.CommandElements[1].Extent.Text.ToLowerInvariant() } else { "" }
            if ($sub -notin @("-v","--version","--check")) { return $false }
        }
        if ($name -ieq "python") {
            $sub = if ($ca.CommandElements.Count -ge 2) { $ca.CommandElements[1].Extent.Text.ToLowerInvariant() } else { "" }
            if ($sub -notin @("--version","-V")) { return $false }
        }
    }
    return $true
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
    if ($edgePath) { $installed += "Edge Headless (export_pdf)" }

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
- Available Tools: $($installed -join ', ')$missingLine$skillsLine
"@

    $modeNorm = ($AgentMode -replace '\s+', '').ToLowerInvariant()
    $stateBlock = switch ($modeNorm) {
        "turbo" { "EXECUTION MODE: TURBO AUTONOMOUS. Tools execute immediately without confirmation. Chain calls until built and verified." }
        "plan"  { "EXECUTION MODE: PLAN (READ-ONLY). Mutating file edits and state-modifying shell commands are BLOCKED. Investigate thoroughly with read_file/grep_search/glob_files, build a clear actionable plan using update_plan, and present it for approval." }
        default { "EXECUTION MODE: CONFIRMATION. Read-only tools auto-run; mutating file edits and shell commands ask the user for approval." }
    }

    $remaining = [Math]::Max(0, $MaxSteps - $Step + 1)
    $budgetNote = if ($remaining -le 4) {
        "`n<turn-budget>Step $Step/$MaxSteps ($remaining remaining). LOW BUDGET: stop exploring, batch final verification, and conclude clearly with observed results.</turn-budget>"
    } else {
        "`n<turn-budget>Step $Step/$MaxSteps ($remaining remaining).</turn-budget>"
    }

    $formatNote = if (-not $UseNativeTools) {
        "`nFALLBACK FORMAT: Output ONLY <agent_tool>{`"action`": `"name`", ...}</agent_tool> with double-escaped \\\\ paths."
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

function global:Find-TextBlockMatch {
    param([string]$Original, [string]$Target, [string]$Replacement = "")
    if ([string]::IsNullOrEmpty($Target)) { return @{ Found = $false; Reason = "Empty target block." } }

    # Pass 1: Exact Ordinal match
    $idx = $Original.IndexOf($Target, [System.StringComparison]::Ordinal)
    if ($idx -ge 0) {
        $extra = 0; $pos = $idx + $Target.Length
        while ($pos -lt $Original.Length) {
            $n = $Original.IndexOf($Target, $pos, [System.StringComparison]::Ordinal)
            if ($n -lt 0) { break }; $extra++; $pos = $n + $Target.Length
        }
        return @{ Found = $true; Start = $idx; Length = $Target.Length; Strategy = "exact"; ExtraMatches = $extra; LeadingIndent = "" }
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
    $patLines = ($Target -replace "`r`n", "`n" -replace "`r", "`n").Split("`n")
    if ($patLines.Length -gt 0 -and $patLines.Length -le $origLines.Length) {
        $maxStart = $origLines.Length - $patLines.Length
        $useTrailingNl = $Target.EndsWith("`n")

        foreach ($strategy in @("trim_end", "trim_both", "unicode_norm", "relative_indent")) {
            $hitLine = -1
            $extraHits = 0
            $patRel = if ($strategy -eq "relative_indent") { ConvertTo-RelativeIndentLines -Lines $patLines } else { $null }
            $origRel = if ($strategy -eq "relative_indent") { ConvertTo-RelativeIndentLines -Lines $origLines } else { $null }
            for ($i = 0; $i -le $maxStart; $i++) {
                $ok = $true
                for ($j = 0; $j -lt $patLines.Length; $j++) {
                    $ol = $origLines[$i + $j]; $pl = $patLines[$j]
                    $match = switch ($strategy) {
                        "trim_end"        { $ol.TrimEnd() -eq $pl.TrimEnd() }
                        "trim_both"       { $ol.Trim() -eq $pl.Trim() }
                        "unicode_norm"    { (ConvertTo-AsciiNormalizedLine $ol) -eq (ConvertTo-AsciiNormalizedLine $pl) }
                        "relative_indent" {
                            if ($j -eq 0) { $ol.Trim() -eq $pl.Trim() }
                            else { $origRel[$i + $j] -eq $patRel[$j] }
                        }
                    }
                    if (-not $match) { $ok = $false; break }
                }
                if ($ok) {
                    if ($hitLine -lt 0) { $hitLine = $i } else { $extraHits++ }
                }
            }
            if ($hitLine -ge 0) {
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

    # Already-applied hint (Aider pattern — checks exact and trimmed-line match so indentation shifts are caught too)
    if ($Replacement -and $Replacement.Trim().Length -ge 12) {
        $already = ($Original.IndexOf($Replacement.Trim(), [System.StringComparison]::Ordinal) -ge 0)
        if (-not $already) {
            $repLines = ($Replacement.Trim() -replace "`r`n", "`n" -replace "`r", "`n").Split("`n")
            if ($repLines.Length -gt 0 -and $repLines.Length -le $origLines.Length) {
                for ($ri = 0; $ri -le ($origLines.Length - $repLines.Length); $ri++) {
                    $rm = $true
                    for ($rj = 0; $rj -lt $repLines.Length; $rj++) {
                        if ($origLines[$ri + $rj].Trim() -ne $repLines[$rj].Trim()) { $rm = $false; break }
                    }
                    if ($rm) { $already = $true; break }
                }
            }
        }
        if ($already) {
            return @{ Found = $false; AlreadyApplied = $true; Reason = "Target not found, but the replacement text already exists in the file (change appears already applied)." }
        }
    }
    return @{ Found = $false; AlreadyApplied = $false; Reason = "Target block not found after exact, trim_end, trim_both, unicode_norm, and relative_indent passes. Call read_file to inspect exact lines." }
}

function global:Apply-ReindentedReplacement {
    param([string]$Replacement, [string]$ActualIndent, [string]$PatternIndent)
    if ($ActualIndent -eq $PatternIndent -or [string]::IsNullOrEmpty($Replacement)) { return $Replacement }
    $lines = ($Replacement -replace "`r`n", "`n").Split("`n")
    $out = for ($i = 0; $i -lt $lines.Length; $i++) {
        $ln = $lines[$i]
        if ([string]::IsNullOrWhiteSpace($ln)) { $ln }
        elseif ($PatternIndent -and $ln.StartsWith($PatternIndent)) { $ActualIndent + $ln.Substring($PatternIndent.Length) }
        elseif (-not $PatternIndent) { $ActualIndent + $ln }
        else { $ln }
    }
    return ($out -join "`n")
}

function global:Test-CodeSyntaxAfterEdit {
    param([string]$FilePath)
    if (-not (Test-Path $FilePath)) { return "" }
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
        elseif ($ext -in @(".js", ".mjs", ".cjs")) {
            $nodeCmd = Get-Command node -ErrorAction SilentlyContinue
            if ($nodeCmd) {
                $psi = New-Object System.Diagnostics.ProcessStartInfo
                $psi.FileName = $nodeCmd.Source
                $psi.Arguments = "--check `"$FilePath`""
                $psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true
                $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true
                $p = [System.Diagnostics.Process]::Start($psi)
                [void]$p.WaitForExit(5000)
                if ($p.ExitCode -ne 0) {
                    $err = $p.StandardError.ReadToEnd().Trim()
                    if ($err.Length -gt 400) { $err = $err.Substring(0, 400) }
                    return "`n[SYNTAX ERROR — FIX NOW]: JavaScript check failed: $err"
                }
                return "`n[SYNTAX OK: JS]"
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
                $p = [System.Diagnostics.Process]::Start($psi)
                [void]$p.WaitForExit(5000)
                if ($p.ExitCode -ne 0) {
                    $err = $p.StandardError.ReadToEnd().Trim()
                    if ($err.Length -gt 400) { $err = $err.Substring(0, 400) }
                    return "`n[SYNTAX ERROR — FIX NOW]: Python compile failed: $err"
                }
                return "`n[SYNTAX OK: Python]"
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
function global:Save-AgentSnapshot {
    param($State, [string]$ChatId = "default", [string]$Action = "", [string]$TargetPath = "", [string]$DestPath = "")
    if (-not $State -or -not $State.SnapshotsDir -or [string]::IsNullOrWhiteSpace($TargetPath)) { return "" }
    $snapId = "snap_" + [DateTime]::UtcNow.ToString("yyyyMMddHHmmss") + "_" + [guid]::NewGuid().ToString("N").Substring(0, 6)
    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    $safeChat = ($ChatId -replace '[^a-zA-Z0-9._-]', '_'); if (-not $safeChat) { $safeChat = "default" }
    $dir = Join-Path $State.SnapshotsDir $safeChat
    [System.Threading.Monitor]::Enter($State.SnapshotsLock)
    try {
        if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
        $existed = Test-Path -LiteralPath $TargetPath -PathType Leaf
        $backupFile = ""
        if ($existed) {
            $fi = Get-Item -LiteralPath $TargetPath -ErrorAction SilentlyContinue
            if ($fi -and $fi.Length -le 10485760) { # cap 10 MB per snapshot
                $backupFile = Join-Path $dir "$snapId.bak"
                Copy-Item -LiteralPath $TargetPath -Destination $backupFile -Force
            }
        }
        $meta = @{
            snapshotId = $snapId; chatId = $safeChat; action = $Action
            path = $TargetPath; destPath = $DestPath; existed = $existed
            backupFile = $backupFile; createdUtc = [DateTime]::UtcNow.ToString("o"); undone = $false
        }
        [System.IO.File]::WriteAllText((Join-Path $dir "$snapId.json"), ($meta | ConvertTo-Json -Compress), $utf8NoBom)
        return $snapId
    } catch { return "" } finally { [System.Threading.Monitor]::Exit($State.SnapshotsLock) }
}

function global:Restore-AgentSnapshot {
    param($State, [string]$ChatId = "default", [string]$SnapshotId)
    if (-not $State -or -not $State.SnapshotsDir -or [string]::IsNullOrWhiteSpace($SnapshotId)) { return @{ ok = $false; error = "Missing snapshotId." } }
    $safeSnap = ($SnapshotId -replace '[^a-zA-Z0-9._-]', '')
    [System.Threading.Monitor]::Enter($State.SnapshotsLock)
    try {
        $metaPath = ""
        if ($ChatId) {
            $safeChat = ($ChatId -replace '[^a-zA-Z0-9._-]', '_')
            $cand = Join-Path (Join-Path $State.SnapshotsDir $safeChat) "$safeSnap.json"
            if (Test-Path $cand) { $metaPath = $cand }
        }
        if (-not $metaPath -and (Test-Path $State.SnapshotsDir)) {
            $found = Get-ChildItem -Path $State.SnapshotsDir -Filter "$safeSnap.json" -Recurse -File -ErrorAction SilentlyContinue | Select-Object -First 1
            if ($found) { $metaPath = $found.FullName }
        }
        if (-not $metaPath) { return @{ ok = $false; error = "Snapshot not found: $SnapshotId" } }
        $meta = [System.IO.File]::ReadAllText($metaPath, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
        if ($meta.undone) { return @{ ok = $false; error = "Snapshot was already undone." } }

        if ($meta.action -eq "move_file" -and $meta.destPath) {
            if (Test-Path -LiteralPath $meta.destPath) {
                $parent = Split-Path -Parent $meta.path
                if ($parent -and -not (Test-Path $parent)) { New-Item -ItemType Directory -Path $parent -Force | Out-Null }
                Move-Item -LiteralPath $meta.destPath -Destination $meta.path -Force
            }
        } elseif ($meta.existed -and $meta.backupFile -and (Test-Path -LiteralPath $meta.backupFile)) {
            $parent = Split-Path -Parent $meta.path
            if ($parent -and -not (Test-Path $parent)) { New-Item -ItemType Directory -Path $parent -Force | Out-Null }
            Copy-Item -LiteralPath $meta.backupFile -Destination $meta.path -Force
        } elseif (-not $meta.existed) {
            if (Test-Path -LiteralPath $meta.path) { Remove-Item -LiteralPath $meta.path -Force }
        } else {
            return @{ ok = $false; error = "Snapshot backup file missing." }
        }
        $meta.undone = $true
        [System.IO.File]::WriteAllText($metaPath, ($meta | ConvertTo-Json -Compress), (New-Object System.Text.UTF8Encoding($false)))
        return @{ ok = $true; path = [string]$meta.path; action = [string]$meta.action; message = "Undid $($meta.action) on $($meta.path)" }
    } catch {
        return @{ ok = $false; error = $_.Exception.Message }
    } finally { [System.Threading.Monitor]::Exit($State.SnapshotsLock) }
}

function global:Get-AgentSnapshots {
    param($State, [string]$ChatId = "default", [int]$Limit = 40)
    $list = @()
    if (-not $State -or -not $State.SnapshotsDir) { return @() }
    $safeChat = ($ChatId -replace '[^a-zA-Z0-9._-]', '_'); if (-not $safeChat) { $safeChat = "default" }
    $dir = Join-Path $State.SnapshotsDir $safeChat
    if (-not (Test-Path $dir)) { return @() }
    Get-ChildItem -Path $dir -Filter "*.json" -File -ErrorAction SilentlyContinue | Sort-Object LastWriteTimeUtc -Descending | Select-Object -First $Limit | ForEach-Object {
        try {
            $m = [System.IO.File]::ReadAllText($_.FullName, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
            $list += @{ snapshotId = [string]$m.snapshotId; action = [string]$m.action; path = [string]$m.path; undone = [bool]$m.undone; createdUtc = [string]$m.createdUtc }
        } catch {}
    }
    return @($list)
}

# ==============================================================================
# CONTENT-ADDRESSED BLOB OFFLOAD (SCREENSHOTS / IMAGES)
# ==============================================================================
function global:Save-BlobImage {
    param($State, [byte[]]$Bytes, [string]$Ext = "jpg")
    if (-not $State -or -not $State.BlobsDir -or -not $Bytes -or $Bytes.Length -eq 0) { return $null }
    if (-not (Test-Path $State.BlobsDir)) { New-Item -ItemType Directory -Path $State.BlobsDir -Force | Out-Null }
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try { $hash = ([System.BitConverter]::ToString($sha.ComputeHash($Bytes))).Replace("-", "").ToLowerInvariant() } finally { $sha.Dispose() }
    $safeExt = if ($Ext -in @("jpg","jpeg","png","webp")) { $Ext } else { "jpg" }
    $filePath = Join-Path $State.BlobsDir "$hash.$safeExt"
    if (-not (Test-Path $filePath)) { [System.IO.File]::WriteAllBytes($filePath, $Bytes) }
    return @{ hash = $hash; file = "$hash.$safeExt"; url = "/api/blobs/$hash.$safeExt"; path = $filePath }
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
    try { $rx = New-Object System.Text.RegularExpressions.Regex($rxPat, $regexOpts) } catch { return @{ ok = $false; output = "Invalid regex pattern: $($_.Exception.Message)" } }

    $files = if (Test-Path -LiteralPath $RootPath -PathType Leaf) { @(Get-Item -LiteralPath $RootPath) }
             else { @(Get-ChildItem -LiteralPath $RootPath -Filter $Filter -Recurse -File -ErrorAction SilentlyContinue | Where-Object { $_.FullName -notmatch $skipRe -and $_.Length -le 2097152 -and $binExts -notcontains $_.Extension.ToLowerInvariant() } | Select-Object -First 400) }
    $matchesOut = New-Object System.Collections.ArrayList
    foreach ($f in $files) {
        if ($matchesOut.Count -ge $cap) { break }
        try {
            $lines = [System.IO.File]::ReadAllLines($f.FullName, [System.Text.Encoding]::UTF8)
            for ($i = 0; $i -lt $lines.Length -and $matchesOut.Count -lt $cap; $i++) {
                if ($rx.IsMatch($lines[$i])) {
                    $snip = $lines[$i].Trim()
                    if ($snip.Length -gt 200) { $snip = $snip.Substring(0, 200) + "..." }
                    [void]$matchesOut.Add("$($f.FullName):$($i + 1): $snip")
                }
            }
        } catch {}
    }
    if ($matchesOut.Count -eq 0) { return @{ ok = $true; output = "grep_search '$Pattern' in $RootPath -> 0 matches." } }
    return @{ ok = $true; output = ("grep_search '$Pattern' ($($matchesOut.Count) match(es)):`n" + ($matchesOut -join "`n")) }
}

function global:Get-ShellSessionCwd {
    param($State, [string]$SessionId, [string]$DefaultDir)
    if ([string]::IsNullOrWhiteSpace($SessionId) -or -not $State -or -not $State.ShellSessionsDir) { return $DefaultDir }
    $safe = ($SessionId -replace '[^a-zA-Z0-9._-]', '_'); if (-not $safe) { return $DefaultDir }
    $f = Join-Path $State.ShellSessionsDir "$safe.json"
    if (Test-Path $f) {
        try {
            $j = [System.IO.File]::ReadAllText($f, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
            if ($j.cwd -and (Test-Path -LiteralPath ([string]$j.cwd) -PathType Container)) { return [string]$j.cwd }
        } catch {}
    }
    return $DefaultDir
}

function global:Save-ShellSessionCwd {
    param($State, [string]$SessionId, [string]$Cwd)
    if ([string]::IsNullOrWhiteSpace($SessionId) -or -not $State -or -not $State.ShellSessionsDir -or [string]::IsNullOrWhiteSpace($Cwd)) { return }
    $safe = ($SessionId -replace '[^a-zA-Z0-9._-]', '_'); if (-not $safe) { return }
    try {
        if (-not (Test-Path $State.ShellSessionsDir)) { New-Item -ItemType Directory -Path $State.ShellSessionsDir -Force | Out-Null }
        $f = Join-Path $State.ShellSessionsDir "$safe.json"
        [System.IO.File]::WriteAllText($f, (@{ cwd = $Cwd; updatedUtc = [DateTime]::UtcNow.ToString("o") } | ConvertTo-Json -Compress), (New-Object System.Text.UTF8Encoding($false)))
    } catch {}
}

# ==============================================================================
# UNIVERSAL TOOL WRAPPER (REDACT BEFORE CAP, DYNAMIC SPILL, SNAPSHOT, AUTO-LINT)
# ==============================================================================
function global:Format-ToolResultBounded {
    param($State, [string]$ToolName, [string]$Text, [int]$ContextLimit = 12288, [string]$SourcePath = "")
    # 1. Redact secrets BEFORE capping so cuts never leave partial secrets behind (Crush pattern)
    $clean = Redact-SensitiveText -State $State -Text ([string]$Text)
    # 2. Size cap dynamically to model context window (6K..24K chars)
    $limit = [int][Math]::Max(6000, [Math]::Min(24000, [Math]::Floor($ContextLimit * 0.40 * 3)))
    if ($clean.Length -le $limit) { return $clean }
    # 3. Smart overflow clip: for read_file point back to original path without duplicating on disk (DeepAgents pattern)
    if ($ToolName -eq "read_file" -and $SourcePath) {
        return $clean.Substring(0, $limit) + "`n...[Truncated at $limit chars. Re-read $SourcePath using start_line/end_line]..."
    }
    # 4. Universal temp-file spill for ALL other tools (Goose pattern)
    try {
        $capMax = [Math]::Min($clean.Length, 4194304)
        $capPath = Join-Path $env:TEMP ("onyx_cmd_" + [guid]::NewGuid().ToString("N").Substring(0, 12) + ".txt")
        [System.IO.File]::WriteAllText($capPath, $clean.Substring(0, $capMax), (New-Object System.Text.UTF8Encoding($false)))
        return $clean.Substring(0, $limit) + "`n...[Truncated at $limit chars. Full output ($capMax chars) saved to: $capPath — use read_file or grep_search]..."
    } catch {
        return $clean.Substring(0, $limit) + "`n...[Truncated at $limit chars]..."
    }
}

function global:Invoke-AgentToolV2 {
    param(
        $State, $Payload, [bool]$IsLocal, [string]$RemoteIp,
        [bool]$IsSessionAuthenticated = $false,
        [string]$AgentMode = "confirm",
        [string]$ChatId = "default",
        [int]$ContextLimit = 12288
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
        if ($action -in @("write_file","patch_file","multi_edit","append_to_file","move_file","delete_file","export_pdf","open_path")) {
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
        elseif ($action -eq "write_file") {
            $p = [string]$Payload.path
            if ([string]::IsNullOrWhiteSpace($p)) { return @{ ok = $false; output = "Missing 'path' parameter." } }
            $snapId = Save-AgentSnapshot -State $State -ChatId $ChatId -Action $action -TargetPath $p
            $parent = Split-Path -Parent $p
            if ($parent -and -not (Test-Path $parent)) { New-Item -ItemType Directory -Force -Path $parent | Out-Null }
            [System.IO.File]::WriteAllText($p, [string]$Payload.content, (New-Object System.Text.UTF8Encoding($false)))
            $fi = Get-Item -LiteralPath $p
            $lint = Test-CodeSyntaxAfterEdit -FilePath $p
            Write-AgentAuditLog -State $State -RemoteIp $RemoteIp -Action $action -Target $p -Ok $true
            $res = @{ ok = $true; snapshotId = $snapId; path = $p; output = "Saved: $p ($($fi.Length) bytes).$lint" }
        }
        elseif ($action -eq "patch_file") {
            $p = [string]$Payload.path; $tgt = [string]$Payload.target; $rep = [string]$Payload.replacement
            if ([string]::IsNullOrWhiteSpace($p) -or -not (Test-Path -LiteralPath $p)) { return @{ ok = $false; output = "File not found: $p" } }
            $orig = [System.IO.File]::ReadAllText($p, [System.Text.Encoding]::UTF8)
            $m = Find-TextBlockMatch -Original $orig -Target $tgt -Replacement $rep
            if (-not $m.Found) {
                Write-AgentAuditLog -State $State -RemoteIp $RemoteIp -Action $action -Target "$p (NOT FOUND)" -Ok $false
                return @{ ok = $false; alreadyApplied = [bool]$m.AlreadyApplied; output = $m.Reason }
            }
            $snapId = Save-AgentSnapshot -State $State -ChatId $ChatId -Action $action -TargetPath $p
            $adjRep = if ($m.Strategy -in @("trim_both","relative_indent")) { Apply-ReindentedReplacement -Replacement $rep -ActualIndent $m.LeadingIndent -PatternIndent $m.PatternIndent } else { $rep }
            $updated = $orig.Substring(0, $m.Start) + $adjRep + $orig.Substring($m.Start + $m.Length)
            [System.IO.File]::WriteAllText($p, $updated, (New-Object System.Text.UTF8Encoding($false)))
            $fi = Get-Item -LiteralPath $p
            $lint = Test-CodeSyntaxAfterEdit -FilePath $p
            $extraNote = if ($m.ExtraMatches -gt 0) { " ($($m.ExtraMatches) additional match(es) untouched)" } else { "" }
            Write-AgentAuditLog -State $State -RemoteIp $RemoteIp -Action $action -Target "$p ($($m.Strategy))" -Ok $true
            $res = @{ ok = $true; snapshotId = $snapId; path = $p; output = "Patched [$($m.Strategy)] in $p ($($fi.Length) bytes)$extraNote.$lint" }
        }
        elseif ($action -eq "multi_edit") {
            $p = [string]$Payload.path
            $edits = @($Payload.edits)
            if ([string]::IsNullOrWhiteSpace($p) -or -not (Test-Path -LiteralPath $p)) { return @{ ok = $false; output = "File not found: $p" } }
            if (-not $edits -or $edits.Count -eq 0) { return @{ ok = $false; output = "Missing non-empty 'edits' array." } }
            $orig = [System.IO.File]::ReadAllText($p, [System.Text.Encoding]::UTF8)
            # Single-pass atomic validation on a working copy before touching disk (Continue pattern)
            $working = $orig; $strategies = @()
            for ($ei = 0; $ei -lt $edits.Count; $ei++) {
                $ed = $edits[$ei]
                $m = Find-TextBlockMatch -Original $working -Target ([string]$ed.target) -Replacement ([string]$ed.replacement)
                if (-not $m.Found) {
                    return @{ ok = $false; output = "multi_edit aborted (no files modified) at edit #$($ei + 1): $($m.Reason)" }
                }
                $adj = if ($m.Strategy -in @("trim_both","relative_indent")) { Apply-ReindentedReplacement -Replacement ([string]$ed.replacement) -ActualIndent $m.LeadingIndent -PatternIndent $m.PatternIndent } else { [string]$ed.replacement }
                $working = $working.Substring(0, $m.Start) + $adj + $working.Substring($m.Start + $m.Length)
                $strategies += $m.Strategy
            }
            $snapId = Save-AgentSnapshot -State $State -ChatId $ChatId -Action $action -TargetPath $p
            [System.IO.File]::WriteAllText($p, $working, (New-Object System.Text.UTF8Encoding($false)))
            $fi = Get-Item -LiteralPath $p
            $lint = Test-CodeSyntaxAfterEdit -FilePath $p
            Write-AgentAuditLog -State $State -RemoteIp $RemoteIp -Action $action -Target "$p ($($edits.Count) edits)" -Ok $true
            $res = @{ ok = $true; snapshotId = $snapId; path = $p; output = "Applied $($edits.Count) edits atomically [$($strategies -join ', ')] in $p ($($fi.Length) bytes).$lint" }
        }
        elseif ($action -eq "append_to_file") {
            $p = [string]$Payload.path
            if ([string]::IsNullOrWhiteSpace($p)) { return @{ ok = $false; output = "Missing 'path' parameter." } }
            $snapId = Save-AgentSnapshot -State $State -ChatId $ChatId -Action $action -TargetPath $p
            $parent = Split-Path -Parent $p
            if ($parent -and -not (Test-Path $parent)) { New-Item -ItemType Directory -Force -Path $parent | Out-Null }
            $c = [string]$Payload.content
            [System.IO.File]::AppendAllText($p, $c, (New-Object System.Text.UTF8Encoding($false)))
            $fi = Get-Item -LiteralPath $p
            Write-AgentAuditLog -State $State -RemoteIp $RemoteIp -Action $action -Target $p -Ok $true
            $res = @{ ok = $true; snapshotId = $snapId; path = $p; output = "Appended +$($c.Length) chars to $p (total $($fi.Length) bytes)." }
        }
        elseif ($action -eq "move_file") {
            $src = [string]$Payload.source; $dst = [string]$Payload.destination
            if ([string]::IsNullOrWhiteSpace($src) -or -not (Test-Path -LiteralPath $src)) { return @{ ok = $false; output = "Source file not found: $src" } }
            if ([string]::IsNullOrWhiteSpace($dst)) { return @{ ok = $false; output = "Missing 'destination' parameter." } }
            $snapId = Save-AgentSnapshot -State $State -ChatId $ChatId -Action $action -TargetPath $src -DestPath $dst
            $parent = Split-Path -Parent $dst
            if ($parent -and -not (Test-Path $parent)) { New-Item -ItemType Directory -Force -Path $parent | Out-Null }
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
        elseif ($action -eq "run_powershell") {
            $cmd = [string]$Payload.command
            if ([string]::IsNullOrWhiteSpace($cmd)) { return @{ ok = $false; output = "Missing 'command' parameter." } }
            $timeoutSec = 60
            if ($null -ne $Payload.timeout_sec) { $tVal = [int]$Payload.timeout_sec; if ($tVal -ge 5 -and $tVal -le 120) { $timeoutSec = $tVal } }
            $defaultDir = if ($State.RootDir -and (Test-Path $State.RootDir)) { $State.RootDir } else { [Environment]::GetFolderPath("Desktop") }
            $sessId = if ($Payload.session_id) { ([string]$Payload.session_id).Trim() } else { "" }
            if ($sessId -and [bool]$Payload.reset) { Save-ShellSessionCwd -State $State -SessionId $sessId -Cwd $defaultDir }
            $workDir = if ($sessId) { Get-ShellSessionCwd -State $State -SessionId $sessId -DefaultDir $defaultDir } else { $defaultDir }

            $marker = "__ONYX_CWD__"
            $cwdTrailer = if ($sessId) { "; `$__ec = if (`$null -ne `$LASTEXITCODE) { `$LASTEXITCODE } else { if (`$?) { 0 } else { 1 } }; Write-Output (`"`n$marker`" + (Get-Location).Path); exit `$__ec" } else { "" }
            $utf8Boot = "[Console]::InputEncoding = [Text.UTF8Encoding]::new(`$false); [Console]::OutputEncoding = [Text.UTF8Encoding]::new(`$false); `$OutputEncoding = [Console]::OutputEncoding; `$ProgressPreference = 'SilentlyContinue'; if (`$PSVersionTable.PSVersion.Major -lt 6) { `$PSDefaultParameterValues = @{ 'Get-Content:Encoding'='UTF8'; 'Set-Content:Encoding'='UTF8'; 'Add-Content:Encoding'='UTF8'; 'Out-File:Encoding'='UTF8' } }"
            $encodedCmd = [Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes("$utf8Boot; $cmd$cwdTrailer"))

            $psi = New-Object System.Diagnostics.ProcessStartInfo
            $psi.FileName = "powershell.exe"
            $psi.Arguments = "-NoProfile -NonInteractive -ExecutionPolicy Bypass -EncodedCommand $encodedCmd"
            $psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true
            $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true
            $psi.StandardOutputEncoding = [System.Text.Encoding]::UTF8; $psi.StandardErrorEncoding = [System.Text.Encoding]::UTF8
            $psi.WorkingDirectory = $workDir

            $proc = [System.Diagnostics.Process]::Start($psi)
            $outTask = $proc.StandardOutput.ReadToEndAsync(); $errTask = $proc.StandardError.ReadToEndAsync()
            if (-not $proc.WaitForExit($timeoutSec * 1000)) {
                Stop-ProcessTree -Process $proc
                $partialOut = if ($outTask.IsCompleted) { $outTask.Result } else { "" }
                Write-AgentAuditLog -State $State -RemoteIp $RemoteIp -Action $action -Target $cmd -Ok $false
                $res = @{ ok = $false; exitCode = -1; output = ($partialOut + "`n[TIMEOUT after ${timeoutSec}s — process tree terminated]").Trim() }
            } else {
                $rawOut = $outTask.Result; $errStr = $errTask.Result
                if ($sessId -and $rawOut -match "(?s)(.*)$marker([^\r\n]+)\s*$") {
                    $newCwd = $Matches[2].Trim(); $rawOut = $Matches[1]
                    if ($newCwd -and (Test-Path -LiteralPath $newCwd -PathType Container)) { Save-ShellSessionCwd -State $State -SessionId $sessId -Cwd $newCwd }
                }
                $combined = $rawOut
                if ($errStr -and ($errStr -notmatch "^#< CLIXML")) { $combined += "`n[STDERR]:`n" + $errStr }
                if ([string]::IsNullOrWhiteSpace($combined)) { $combined = "(Executed cleanly with no output. ExitCode: $($proc.ExitCode))" }
                $ok = ($proc.ExitCode -eq 0)
                Write-AgentAuditLog -State $State -RemoteIp $RemoteIp -Action $action -Target $cmd -Ok $ok
                $res = @{ ok = $ok; exitCode = $proc.ExitCode; output = "EXITCODE=$($proc.ExitCode)`n$($combined.Trim())" }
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

    $totalChars = 0; foreach ($x in $cloned) { $totalChars += ([string]$x.content).Length }
    if ($totalChars -le $budgetChars) { return @($cloned.ToArray()) }

    # Preserve leading system prompt(s) + initial user task
    $headEnd = 0
    while ($headEnd -lt $cloned.Count -and $cloned[$headEnd].role -eq "system") { $headEnd++ }
    if ($headEnd -lt $cloned.Count -and $cloned[$headEnd].role -eq "user") { $headEnd++ }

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
    for ($i = $cut; $i -lt $cloned.Count; $i++) { $kept += ([string]$cloned[$i].content).Length }
    for ($ai = $assistantIdx.Count - 2; $ai -ge 0; $ai--) {
        $prev = $assistantIdx[$ai]; $curr = $assistantIdx[$ai + 1]
        $segLen = 0; for ($k = $prev; $k -lt $curr; $k++) { $segLen += ([string]$cloned[$k].content).Length }
        if (($kept + $segLen) -gt $keepBudget) { break }
        $kept += $segLen; $cut = $prev
    }
    if ($cut -le $headEnd) { return @($cloned.ToArray()) }

    # Build structured 8-section summary + folded file signatures (mini-SWE-agent + Roo Code pattern)
    $older = @($cloned[$headEnd..($cut - 1)])
    $filesMod = New-Object 'System.Collections.Generic.HashSet[string]'
    $errsSeen = New-Object System.Collections.ArrayList
    $keyOuts = New-Object System.Collections.ArrayList
    $planSnap = ""
    foreach ($om in $older) {
        $txt = [string]$om.content
        if ($txt -match '(?m)(?:Saved|Patched|Applied|Deleted|Moved).*?:\s*([A-Za-z]:\\[^\r\n(]+)') { [void]$filesMod.Add($Matches[1].Trim()) }
        if ($txt -match 'ok=False|SYNTAX ERROR|TIMEOUT|Exception|ERROR') {
            $eLine = ($txt -replace '\s+', ' ').Trim(); if ($eLine.Length -gt 160) { $eLine = $eLine.Substring(0, 160) + "..." }
            if ($errsSeen.Count -lt 5) { [void]$errsSeen.Add($eLine) }
        }
        if ($om.tool_name -eq "update_plan") { $planSnap = $txt }
        elseif ($om.role -eq "tool" -and $txt.Length -gt 0 -and $keyOuts.Count -lt 5) {
            $ko = ($txt -replace '\s+', ' ').Trim(); if ($ko.Length -gt 140) { $ko = $ko.Substring(0, 140) + "..." }
            [void]$keyOuts.Add("[$($om.tool_name)] $ko")
        }
    }
    $folded = Get-FoldedFileSignatures -Messages $older -MaxChars 1200
    $sumParts = @("[CONTEXT COMPACTION SUMMARY — earlier turns condensed cleanly]")
    if ($planSnap) { $sumParts += "Plan: $planSnap" }
    if ($filesMod.Count -gt 0) { $sumParts += "Files Modified: " + (($filesMod | Select-Object -First 12) -join ", ") }
    if ($folded) { $sumParts += "Code Signatures Seen:`n$folded" }
    if ($keyOuts.Count -gt 0) { $sumParts += "Key Tool Outputs:`n- " + ($keyOuts -join "`n- ") }
    if ($errsSeen.Count -gt 0) { $sumParts += "Errors Encountered:`n- " + ($errsSeen -join "`n- ") }
    $sumParts += "Continue from the remaining messages below without repeating completed steps."

    $out = New-Object System.Collections.ArrayList
    for ($i = 0; $i -lt $headEnd; $i++) { [void]$out.Add($cloned[$i]) }
    [void]$out.Add(@{ role = "system"; content = ($sumParts -join "`n") })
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
        $ev = @{ seq = $Run.Events.Count; type = $Type; ts = [DateTime]::UtcNow.ToString("o"); data = $Data }
        [void]$Run.Events.Add($ev)
        $Run.UpdatedUtc = [DateTime]::UtcNow
    } finally { [System.Threading.Monitor]::Exit($State.AgentRunsLock) }
}

function global:Invoke-ExtractTextToolCalls {
    param([string]$Text)
    if ([string]::IsNullOrWhiteSpace($Text)) { return $null }
    if ($Text -match '<agent_tool>([\s\S]*?)(?:</agent_tool>|$)' -and $Matches[1].Contains('{')) { return $Matches[1].Trim() }
    if ($Text -match '```(?:json)?\s*(\{\s*"action"\s*:\s*"[a-z_]+"[\s\S]*?\})\s*```') { return $Matches[1].Trim() }
    if ($Text -match '(\{\s*"action"\s*:\s*"(?:list_dir|glob_files|grep_search|read_file|write_file|patch_file|multi_edit|append_to_file|move_file|delete_file|run_powershell|update_plan|load_skill|export_pdf|web_search|fetch_webpage|open_path|screenshot)"[\s\S]*\})') { return $Matches[1].Trim() }
    return $null
}

function global:Invoke-ExecuteServerAgentLoop {
    param($State, $Run)
    $modelName = [string]$Run.Model
    $modeNorm = ([string]$Run.AgentMode -replace '\s+', '').ToLowerInvariant()
    if ($modeNorm -notin @("plan","confirm","turbo")) { $modeNorm = "confirm" }
    $maxSteps = if ($Run.MaxSteps -gt 0 -and $Run.MaxSteps -le 40) { [int]$Run.MaxSteps } else { 25 }
    $chatId = if ($Run.ChatId) { [string]$Run.ChatId } else { "default" }
    $remoteIp = if ($Run.RemoteIp) { [string]$Run.RemoteIp } else { "127.0.0.1" }
    $isLocal = [bool]$Run.IsLocal

    $sysProf = Get-SystemHardwareProfile -State $State
    $modelCtxLimit = if ($sysProf.defaultCtx) { [int]$sysProf.defaultCtx } else { 12288 }
    $showInfo = Get-ModelShowInfoCached -State $State -ModelName $modelName
    $nativeToolsSupported = $true
    if ($showInfo -and $showInfo.capabilities -and $showInfo.capabilities.Count -gt 0) {
        if ($showInfo.capabilities -notcontains "tools") { $nativeToolsSupported = $false }
    }
    $supportsThink = if ($showInfo -and $showInfo.capabilities -and $showInfo.capabilities.Count -gt 0) {
        $showInfo.capabilities -contains "thinking"
    } else { -not ($modelName -match 'qwen2\.5-coder|ministral|llama3\.2') }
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
    $allowInSession = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)

    try {
        for ($step = 1; $step -le $maxSteps; $step++) {
            if ($Run.CancelRequested) {
                $Run.Status = "cancelled"
                Add-AgentRunEvent -State $State -Run $Run -Type "status" -Data @{ status = "cancelled"; message = "Cancelled by user." }
                return
            }

            Add-AgentRunEvent -State $State -Run $Run -Type "step_start" -Data @{ step = $step; maxSteps = $maxSteps }

            # Build per-step dynamic system prompt + boundary-aligned compaction
            $dynPrompt = Get-DynamicAgentSystemPromptV2 -State $State -AgentMode $modeNorm -UseNativeTools $nativeToolsSupported -Step $step -MaxSteps $maxSteps
            $reqMsgs = New-Object System.Collections.ArrayList
            $userSys = if ($Run.UserSystemPrompt) { [string]$Run.UserSystemPrompt } else { "" }
            $fullSys = if ($userSys) { "$userSys`n`n$dynPrompt" } else { $dynPrompt }
            [void]$reqMsgs.Add(@{ role = "system"; content = $fullSys })
            foreach ($mm in $messages) { if ($mm.role -ne "system") { [void]$reqMsgs.Add($mm) } }
            $preparedMsgs = @(Invoke-CompactAgentMessages -Messages (Repair-ConversationToolSequence -Messages $reqMsgs.ToArray()) -ContextLimit $modelCtxLimit -ReserveTokens ([int]($modelCtxLimit * 0.20)))

            # Build Ollama /api/chat streaming payload
            $promptChars = 0; foreach ($pm in $preparedMsgs) { $promptChars += ([string]$pm.content).Length }
            $estTok = [int][Math]::Ceiling($promptChars / 3.4) + 1800
            $safeNumPred = [Math]::Max(1024, [Math]::Min($(if ($modelCtxLimit -le 12288) { 6144 } else { 8192 }), $modelCtxLimit - $estTok - 256))
            $opts = @{ num_ctx = $modelCtxLimit; num_predict = $safeNumPred }
            if ((-not $wantThink) -and ($modelName -match 'qwen3')) { $opts.temperature = 0.7; $opts.top_p = 0.8; $opts.top_k = 20; $opts.repeat_penalty = 1.0 }
            if ($Run.Temperature -ne $null) { $opts.temperature = [double]$Run.Temperature }

            $olPayload = @{ model = $modelName; messages = $preparedMsgs; options = $opts; stream = $true }
            if ($supportsThink) { $olPayload.think = if ($isGptOss) { if ($wantThink) { $true } else { "low" } } else { $wantThink } }
            if ($nativeToolsSupported) { $olPayload.tools = $global:AgentToolsSchemaV2 }

            $reqId = "run_$($Run.Id)_s$step"
            $Run.ActiveRequestId = $reqId
            $pb = [System.Text.Encoding]::UTF8.GetBytes(($olPayload | ConvertTo-Json -Depth 16 -Compress))

            $partialThink = New-Object System.Text.StringBuilder
            $partialText = New-Object System.Text.StringBuilder
            $partialToolCalls = New-Object System.Collections.ArrayList
            $doneReason = ""
            $evalCount = 0; $evalDur = 0
            $httpReq = $null; $resp = $null; $rdr = $null
            try {
                $httpReq = [System.Net.HttpWebRequest]::Create("http://127.0.0.1:11434/api/chat")
                $httpReq.Method = "POST"; $httpReq.ContentType = "application/json; charset=utf-8"
                $httpReq.Timeout = 180000; $httpReq.ReadWriteTimeout = 60000
                if (-not (Register-ActiveChatStream -State $State -RequestId $reqId -HttpRequest $httpReq)) {
                    throw [System.OperationCanceledException]::new("Cancelled.")
                }
                $rs = $httpReq.GetRequestStream(); $rs.Write($pb, 0, $pb.Length); $rs.Close()
                $resp = $httpReq.GetResponse()
                Record-ModelLoadOutcome -State $State -ModelName $modelName -Status "loaded" -ErrorText ""
                $rdr = New-Object System.IO.StreamReader($resp.GetResponseStream(), [System.Text.Encoding]::UTF8)

                $lastEmit = [DateTime]::UtcNow
                while (-not $rdr.EndOfStream) {
                    if ($Run.CancelRequested) { try { $httpReq.Abort() } catch {}; break }
                    $ln = $rdr.ReadLine()
                    if ([string]::IsNullOrWhiteSpace($ln)) { continue }
                    $ck = $null; try { $ck = $ln | ConvertFrom-Json } catch { continue }
                    if ($ck.error) { throw [System.Exception]::new([string]$ck.error) }
                    $tDelta = ""; $cDelta = ""
                    if ($ck.message) {
                        if ($ck.message.thinking) { $tDelta = [string]$ck.message.thinking; [void]$partialThink.Append($tDelta) }
                        if ($ck.message.content) { $cDelta = [string]$ck.message.content; [void]$partialText.Append($cDelta) }
                        if ($ck.message.tool_calls -and @($ck.message.tool_calls).Count -gt 0) {
                            foreach ($tc in @($ck.message.tool_calls)) { [void]$partialToolCalls.Add($tc) }
                        }
                    }
                    if ($ck.done) {
                        $doneReason = [string]$ck.done_reason
                        $evalCount = [int]$ck.eval_count
                        $evalDur = [int64]$ck.eval_duration
                    }
                    if ($tDelta -or $cDelta) {
                        $nowE = [DateTime]::UtcNow
                        if ($ck.done -or ($nowE - $lastEmit).TotalMilliseconds -ge 65) {
                            $lastEmit = $nowE
                            Add-AgentRunEvent -State $State -Run $Run -Type "delta" -Data @{ thinking = $partialThink.ToString(); content = $partialText.ToString(); step = $step }
                        }
                    }
                }
            } catch {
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
                Record-ModelLoadOutcome -State $State -ModelName $modelName -Status "failed" -ErrorText $ei.Message
                throw
            } finally {
                Unregister-ActiveChatStream -State $State -RequestId $reqId
                if ($httpReq) { try { $httpReq.Abort() } catch {} }
                if ($rdr) { try { $rdr.Close() } catch {} }
                if ($resp) { try { $resp.Close() } catch {} }
            }

            if ($Run.CancelRequested) {
                $Run.Status = "cancelled"
                Add-AgentRunEvent -State $State -Run $Run -Type "status" -Data @{ status = "cancelled"; message = "Cancelled by user." }
                return
            }

            $thinkStr = $partialThink.ToString()
            $replyStr = $partialText.ToString()
            $speedStr = if ($evalDur -gt 0) { ([Math]::Round(($evalCount / ($evalDur / 1e9)), 1)).ToString([System.Globalization.CultureInfo]::InvariantCulture) } else { "" }
            if ($speedStr) { $Run.LastSpeed = $speedStr }
            $Run.FinalThinking = $thinkStr
            $Run.FinalContent = $replyStr

            # Guard against truncated finish_reason === "length" (OpenCode pattern — NEVER execute truncated tool calls!)
            if ($doneReason -eq "length" -and $partialToolCalls.Count -gt 0) {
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
                    if (-not $tc -or -not $tc.function -or -not $tc.function.name) { continue }
                    $tcId = if ($tc.id) { [string]$tc.id } else { "call_${step}_${ti}" }
                    $fnName = ([string]$tc.function.name).Trim()
                    $argsObj = $tc.function.arguments
                    if ($argsObj -is [string]) {
                        try { $argsObj = ConvertFrom-JsonLarge -JsonText (Repair-AgentJsonString -RawText $argsObj) } catch {
                            [void]$parseErrors.Add(@{ id = $tcId; name = $fnName; error = "Invalid JSON arguments: $($_.Exception.Message)" })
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
                $txtCall = Invoke-ExtractTextToolCalls -Text $replyStr
                if ($txtCall) {
                    try {
                        $obj = ConvertFrom-JsonLarge -JsonText (Repair-AgentJsonString -RawText $txtCall)
                        if ($obj -and $obj.action) {
                            [void]$parsedCalls.Add(@{ id = "txt_${step}_0"; payload = $obj; rawTc = $null })
                        } else {
                            [void]$parseErrors.Add(@{ id = "txt_${step}_0"; name = "tool"; error = "Missing 'action' property." })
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
                        [void]$parseErrors.Add(@{ id = "txt_${step}_0"; name = "tool"; error = "Invalid JSON: $($_.Exception.Message)" })
                    }
                }
            }

            # Feed validation/JSON parse errors back to model (OpenCode pattern)
            if ($parsedCalls.Count -eq 0 -and $parseErrors.Count -gt 0) {
                $validationRetries++
                $errSummary = ($parseErrors | ForEach-Object { "$($_.name): $($_.error)" }) -join "; "
                $directive = if ($validationRetries -ge 2) { $global:AgentRetryDirectives.IncompleteArgs } else { "[Tool JSON error: $errSummary. Fix and retry.]" }
                [void]$messages.Add(@{ role = "assistant"; content = $replyStr })
                [void]$messages.Add(@{ role = "user"; content = $directive })
                if ($validationRetries -ge 3) {
                    $Run.FinalContent = "$replyStr`n`n*(Stopped: repeated invalid tool JSON — $errSummary)*".Trim()
                    break
                }
                continue
            }

            # No tool calls -> final answer!
            if ($parsedCalls.Count -eq 0) {
                $Run.Status = "done"
                break
            }

            $truncationRetries = 0; $validationRetries = 0
            # Build assistant message with tool_calls for clean pairing
            $asstMsg = if ($usedNative) {
                @{ role = "assistant"; content = $replyStr; tool_calls = @($parsedCalls | Where-Object { $_.rawTc } | ForEach-Object { $_.rawTc }) }
            } else {
                @{ role = "assistant"; content = $replyStr }
            }
            [void]$messages.Add($asstMsg)

            # Execute each tool call (with Confirm-mode granular approval, loop hashing, and mistake limit)
            foreach ($pc in $parsedCalls) {
                if ($Run.CancelRequested) { break }
                $tp = $pc.payload
                $tName = [string]$tp.action
                $needsConfirm = ($modeNorm -eq "confirm") -and (-not (Test-IsReadOnlyTool -ToolName $tName)) -and (-not $allowInSession.Contains($tName))
                if ($needsConfirm) {
                    $Run.Status = "waiting_confirm"
                    $Run.PendingConfirm = @{ id = $pc.id; action = $tName; payload = $tp }
                    $Run.ConfirmDecision = ""
                    Add-AgentRunEvent -State $State -Run $Run -Type "confirm_request" -Data @{ id = $pc.id; action = $tName; payload = $tp; step = $step }
                    # Wait up to 10 minutes for user decision (Run / Allow in session / Cancel)
                    $deadline = [DateTime]::UtcNow.AddMinutes(10)
                    while ([DateTime]::UtcNow -lt $deadline -and (-not $Run.CancelRequested) -and (-not $Run.ConfirmDecision)) {
                        Start-Sleep -Milliseconds 150
                    }
                    $dec = [string]$Run.ConfirmDecision
                    $Run.PendingConfirm = $null
                    $Run.ConfirmDecision = ""
                    if ($Run.CancelRequested -or $dec -eq "cancel" -or -not $dec) {
                        $Run.Status = "cancelled"
                        Add-AgentRunEvent -State $State -Run $Run -Type "tool_result" -Data @{ id = $pc.id; action = $tName; ok = $false; output = "Cancelled by user."; payload = $tp }
                        Add-AgentRunEvent -State $State -Run $Run -Type "status" -Data @{ status = "cancelled"; message = "Cancelled at confirmation prompt." }
                        return
                    }
                    if ($dec -eq "allow_session") { [void]$allowInSession.Add($tName) }
                    $Run.Status = "running"
                }

                $execData = Invoke-AgentToolV2 -State $State -Payload $tp -IsLocal $isLocal -RemoteIp $remoteIp -IsSessionAuthenticated $true -AgentMode $modeNorm -ChatId $chatId -ContextLimit $modelCtxLimit
                if ($execData.planSteps) { $Run.PlanSteps = @($execData.planSteps) }

                # Compute SHA-256 interaction signature for oscillation / doom-loop detection (Crush pattern)
                $argsCanon = try { ConvertTo-JsonLarge -InputObject $tp } catch { "$tName" }
                $sigHash = Get-ToolInteractionHash -Action $tName -ArgsJson $argsCanon -OutcomeSnippet ([string]$execData.output)
                $recentHashes.Add($sigHash)
                if ($recentHashes.Count -gt 10) { $recentHashes.RemoveAt(0) }
                $repeats = @($recentHashes | Where-Object { $_ -eq $sigHash }).Count

                if (-not $execData.ok) { $consecutiveMistakes++ } else { $consecutiveMistakes = 0 }

                $loopHint = ""
                if ($repeats -ge 2) { $loopHint = "`n`n" + $global:AgentRetryDirectives.RepeatWarning }
                if ($execData.alreadyApplied) { $loopHint = "`n[Note: this edit is already present — continue to the next step.]" }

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
    $runId = "ar_" + [DateTime]::UtcNow.ToString("yyyyMMddHHmmss") + "_" + [guid]::NewGuid().ToString("N").Substring(0, 8)
    $run = [hashtable]::Synchronized(@{
        Id = $runId
        ChatId = if ($Payload.chatId) { [string]$Payload.chatId } else { "default" }
        Model = [string]$Payload.model
        AgentMode = if ($Payload.agentMode) { [string]$Payload.agentMode } else { "confirm" }
        ThinkMode = if ($Payload.thinkMode) { [string]$Payload.thinkMode } else { "off" }
        ThinkEnabled = [bool]$Payload.thinkEnabled
        Temperature = if ($Payload.options -and $null -ne $Payload.options.temperature) { [double]$Payload.options.temperature } else { $null }
        UserSystemPrompt = if ($Payload.userSystemPrompt) { [string]$Payload.userSystemPrompt } else { "" }
        MaxSteps = if ($Payload.maxSteps) { [int]$Payload.maxSteps } else { 25 }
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

    # Prune old completed runs (>20) to keep RAM minimal
    [System.Threading.Monitor]::Enter($State.AgentRunsLock)
    try {
        $oldKeys = @()
        foreach ($rk in $State.AgentRuns.Keys) {
            $rv = $State.AgentRuns[$rk]
            if ($rv.CompletedUtc -gt [DateTime]::MinValue -and ([DateTime]::UtcNow - $rv.CompletedUtc).TotalMinutes -gt 30) { $oldKeys += $rk }
        }
        foreach ($ok in $oldKeys) { $State.AgentRuns.Remove($ok) | Out-Null }
        $State.AgentRuns[$runId] = $run
    } finally { [System.Threading.Monitor]::Exit($State.AgentRunsLock) }

    # Dispatch background run onto a dedicated Runspace (never blocks HTTP RunspacePool workers!)
    $rs = [System.Management.Automation.Runspaces.RunspaceFactory]::CreateRunspace()
    $rs.Open()
    $ps = [powershell]::Create()
    $ps.Runspace = $rs
    [void]$ps.AddScript({
        param($St, $Rn)
        try {
            Add-Type -AssemblyName System.Windows.Forms -ErrorAction SilentlyContinue
            Add-Type -AssemblyName System.Drawing -ErrorAction SilentlyContinue
            Add-Type -AssemblyName System.Web.Extensions -ErrorAction SilentlyContinue
            . $St.LibPath
            . $St.AgentEnginePath
            Invoke-ExecuteServerAgentLoop -State $St -Run $Rn
        } catch {
            $Rn.Status = "error"; $Rn.Error = $_.Exception.Message
            try { Add-AgentRunEvent -State $St -Run $Rn -Type "error" -Data @{ error = $Rn.Error } } catch {}
        } finally {
            try { $psSelf = $null; $rsSelf = [runspace]::DefaultRunspace; if ($rsSelf) { $rsSelf.CloseAsync() } } catch {}
        }
    }).AddArgument($State).AddArgument($run)
    [void]$ps.BeginInvoke()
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
            nextSeq = $run.Events.Count; events = $evs
            thinking = $run.FinalThinking; content = $run.FinalContent; speed = $run.LastSpeed; error = $run.Error
        }
    } finally { [System.Threading.Monitor]::Exit($State.AgentRunsLock) }
}
