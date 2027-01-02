# Onyx — Rule-Backed Persistent Memory, Deep Research Orchestrator & Blind Arena Elo Engine
# Pure Windows PowerShell 5.1 + .NET Framework 4.8 (zero Docker, zero Python, zero SQLite/ChromaDB)

# ==============================================================================
# 1. Rule-Backed Persistent Memory (multilingual contradiction, negation & tidy)
# ==============================================================================

$global:MemStopwords = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
@(
    "a","an","the","and","or","but","if","then","of","to","in","on","at","for","with","by","from","as","is","are","was",
    "were","be","been","being","do","does","did","has","have","had","it","its","this","that","these","those",
    "there","here","user","users","someone","somebody","they","them","their","he","she","her","him",
    "his","i","we","you","your","my","our","me","us","who","whom","whose","what","when","where","why","how","also","too",
    "currently","now","still","about","into","over","under","again","more","most","very","can","could",
    "may","might","must","will","would","should",
    "o","os","um","uma","e","ou","de","da","do","das","dos","em","no","na","nos","nas","que","com","para","por","ao","se","eu",
    "el","la","los","las","un","una","y","en","con","su","sus","lo","le","les","des","du","et","est","une","dans","pour","au","aux",
    "der","die","das","und","ein","eine","ist","im","am","zu","den","dem","mit","von","auf","il","di","che","per"
) | ForEach-Object { [void]$global:MemStopwords.Add($_) }

$global:MemNegationWords = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
@(
    "not","no","never","dont","don't","doesn't","didn't","isn't","aren't","wasn't","hasn't","haven't",
    "can't","cannot","won't","longer","without","stopped","quit",
    "não","nao","nunca","já","ja","jamais","ya","pas","plus","nicht","kein","keine","nie","mehr","non","più","piu"
) | ForEach-Object { [void]$global:MemNegationWords.Add($_) }

$global:MemPtMarkers = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
@(
    "um","uma","uns","umas","em","na","nas","com","ao","aos","não","nao","é","tem","têm","tenho","sou","estou","estão",
    "gosto","gosta","prefiro","também","tambem","seu","sua","seus","suas","meu","minha","meus","minhas",
    "utilizador","utilizadora","usuário","usuária","moro","mora","trabalho","trabalha","estudo","estuda","nasci","nasceu"
) | ForEach-Object { [void]$global:MemPtMarkers.Add($_) }

$global:MemOtherNoLang = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
@(
    "the","has","have","had","is","are","was","were","an","and","in","on","at","of","to","for","with","from",
    "el","la","los","las","un","una","y","en","con","su","sus","tiene","tienen","il","lo","gli","del","della"
) | ForEach-Object { [void]$global:MemOtherNoLang.Add($_) }

$global:MemOppositePairs = @(
    @("like", "dislike"),
    @("love", "hate"),
    @("enjoy", "dislike"),
    @("enjoy", "hate"),
    @("prefer", "avoid"),
    @("want", "avoid"),
    @("gosto", "detesto"),
    @("gosto", "odeio"),
    @("prefiro", "evito")
)

function global:Get-MemoryWords {
    param([string]$Text)
    if ([string]::IsNullOrWhiteSpace($Text)) { return @() }
    $lower = $Text.ToLowerInvariant()
    $ms = [regex]::Matches($lower, '[\p{L}\p{N}]+(?:[@.+''\u2019_-]+[\p{L}\p{N}]+)*\+*')
    $out = New-Object System.Collections.ArrayList
    foreach ($m in $ms) { [void]$out.Add($m.Value) }
    return @($out.ToArray())
}

function global:Get-MemoryContentTokens {
    param([string]$Text)
    $set = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
    foreach ($w in (Get-MemoryWords -Text $Text)) {
        if ($w.Length -le 1 -and $w -notmatch '^\d$') { continue }
        if ($global:MemStopwords.Contains($w)) { continue }
        [void]$set.Add($w)
    }
    return $set
}

function global:Test-MemoryIsPortugueseNo {
    param([string[]]$Words, [int]$NoIdx)
    $ptScore = 0; $otherScore = 0
    foreach ($w in $Words) {
        if ($global:MemPtMarkers.Contains($w)) { $ptScore++ }
        elseif ($global:MemOtherNoLang.Contains($w)) { $otherScore++ }
    }
    if ($NoIdx -gt 0 -and ($Words[0..($NoIdx - 1)] -contains "o" -or $Words[0..($NoIdx - 1)] -contains "os") -and $otherScore -eq 0) {
        $ptScore += 2
    }
    # In Portuguese, "no" before a capitalized/proper noun or common place/preposition context without English/Spanish negation structure is "in the"
    if ($NoIdx -gt 0 -and $NoIdx -lt ($Words.Count - 1) -and $otherScore -eq 0) {
        if ($Words[$NoIdx - 1] -in @("vive", "fica", "estava", "trabalho", "trabalha", "moro", "mora", "estudo", "estuda", "nasci", "nasceu", "estou", "vivo")) {
            $ptScore += 2
        }
    }
    return ($ptScore -gt $otherScore)
}

function global:Test-MemoryHasNegation {
    param([string]$Text)
    $ws = @(Get-MemoryWords -Text $Text)
    for ($i = 0; $i -lt $ws.Count; $i++) {
        $w = $ws[$i]
        if (-not $global:MemNegationWords.Contains($w)) { continue }
        if ($w -eq "no" -and (Test-MemoryIsPortugueseNo -Words $ws -NoIdx $i)) {
            continue
        }
        if ($w -in @("já", "ja", "ya")) {
            if (($i + 1) -lt $ws.Count -and $ws[$i + 1] -in @("não", "nao", "no")) { return $true }
            continue
        }
        return $true
    }
    return $false
}

function global:Get-MemoryOneValueKey {
    param([string]$Text)
    $t = ($Text.Trim() -replace '[.!]+$', '')
    $patterns = @(
        '^(?:(?:the )?user[''\u2019]s|my)\s+((?:(?:full|first|last|e-?mail|phone|home|work|postal)\s+)?(?:name|e-?mail|phone(?: number)?|address|birthday|date of birth|age|employer|job(?: title)?|city|country|time ?zone)|(?:favou?rite|preferred|current|main|primary)\s+[\p{L}\p{N} -]{2,40}?)\s+(?:is|are)\s+(.+)$',
        '^(?:(?:the )?user[''\u2019]s|my)\s+(home)\s+is\s+in\s+(.+)$',
        '^(?:(?:the )?user|i)\s+(?:currently |now )?(lives?|resides?|(?:is|am) based)\s+(?:in|at)\s+(.+)$',
        '^(?:(?:the )?user|i)\s+(?:is|am)\s+(\d{1,3}\s+years\s+old.*)$',
        '^(?:o meu|a minha|meu|minha)\s+(nome|cidade|pa[ií]s|emprego|profiss[aã]o|fuso hor[aá]rio|editor(?: preferido)?|linguagem(?: preferida)?|cor(?: favorita)?)\s+[eé]\s+(.+)$',
        '^(?:eu )?(moro|vivo)\s+(?:em|no|na)\s+(.+)$'
    )
    for ($pi = 0; $pi -lt $patterns.Count; $pi++) {
        if ($t -match "(?i)$($patterns[$pi])") {
            if ($pi -eq 3) { return "age" }
            $k = $Matches[1].ToLowerInvariant().Trim() -replace '\s+', ' '
            if ($k -in @("live", "lives", "reside", "resides", "is based", "am based", "moro", "vivo", "cidade")) { return "city" }
            if ($k -eq "nome") { return "name" }
            if ($k -match '^pa[ií]s$') { return "country" }
            if ($k -in @("emprego", "profissão", "profissao")) { return "job" }
            return $k
        }
    }
    return ""
}

function global:Get-MemoryJaccardOverlap {
    param([string]$A, [string]$B)
    $sa = Get-MemoryContentTokens -Text $A
    $sb = Get-MemoryContentTokens -Text $B
    if ($sa.Count -eq 0 -or $sb.Count -eq 0) { return 0.0 }
    $inter = 0
    foreach ($x in $sa) { if ($sb.Contains($x)) { $inter++ } }
    $union = $sa.Count + $sb.Count - $inter
    if ($union -le 0) { return 0.0 }
    return ([double]$inter / [double]$union)
}

function global:Test-MemoryOppositeConflict {
    param([string]$A, [string]$B)
    $wa = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
    $wb = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
    foreach ($w in (Get-MemoryWords -Text $A)) { [void]$wa.Add($w) }
    foreach ($w in (Get-MemoryWords -Text $B)) { [void]$wb.Add($w) }
    $hasOpp = $false
    foreach ($pair in $global:MemOppositePairs) {
        if (($wa.Contains($pair[0]) -and $wb.Contains($pair[1])) -or ($wa.Contains($pair[1]) -and $wb.Contains($pair[0]))) {
            $hasOpp = $true; break
        }
    }
    if (-not $hasOpp) { return $false }
    $ov = Get-MemoryJaccardOverlap -A $A -B $B
    return ($ov -ge 0.25)
}

function global:Test-MemoryNegationConflict {
    param([string]$A, [string]$B)
    $na = Test-MemoryHasNegation -Text $A
    $nb = Test-MemoryHasNegation -Text $B
    if ($na -eq $nb) { return $false }
    $ov = Get-MemoryJaccardOverlap -A $A -B $B
    return ($ov -ge 0.45)
}

function global:Test-MemoryGroundedInUserText {
    param([string]$CandidateFact, [string]$UserText)
    if ([string]::IsNullOrWhiteSpace($CandidateFact) -or [string]::IsNullOrWhiteSpace($UserText)) { return $false }
    $cfTok = Get-MemoryContentTokens -Text $CandidateFact
    $utTok = Get-MemoryContentTokens -Text $UserText
    if ($cfTok.Count -eq 0 -or $utTok.Count -eq 0) { return $false }
    $hits = 0
    foreach ($t in $cfTok) { if ($utTok.Contains($t)) { $hits++ } }
    return (([double]$hits / [double]$cfTok.Count) -ge 0.5)
}

function global:Read-MemoriesStore {
    param($State)
    $fp = if ($State -and $State.MemoriesFile) { $State.MemoriesFile } else { "" }
    if (-not $fp -or -not (Test-Path -LiteralPath $fp -PathType Leaf)) { return @{} }
    try {
        $raw = ([System.IO.File]::ReadAllText($fp, [System.Text.Encoding]::UTF8) -replace "^\uFEFF", "").Trim()
        if (-not $raw -or -not $raw.StartsWith("{")) { return @{} }
        $parsed = ConvertFrom-JsonLarge -JsonText $raw
        if ($parsed -is [System.Collections.IDictionary]) { return $parsed }
        return @{}
    } catch { return @{} }
}

function global:Write-MemoriesStore {
    param($State, [System.Collections.IDictionary]$Store)
    $fp = $State.MemoriesFile
    $dir = Split-Path -Parent $fp
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    $tmp = "$fp.tmp"
    [System.IO.File]::WriteAllText($tmp, (ConvertTo-JsonLarge -InputObject $Store), (New-Object System.Text.UTF8Encoding($false)))
    Move-Item -LiteralPath $tmp -Destination $fp -Force
}

function global:Get-UserMemories {
    param($State, [string]$OwnerScope = "local")
    $lk = if ($State.MemoryLock) { $State.MemoryLock } else { $State.SettingsLock }
    $scope = if ([string]::IsNullOrWhiteSpace($OwnerScope)) { "local" } else { $OwnerScope.Trim() }
    [System.Threading.Monitor]::Enter($lk)
    try {
        $store = Read-MemoriesStore -State $State
        if (-not $store.ContainsKey($scope)) { return @() }
        $arr = New-Object System.Collections.ArrayList
        foreach ($it in @($store[$scope])) {
            if ($it -is [System.Collections.IDictionary] -and $it["text"]) {
                [void]$arr.Add(@{
                    id        = [string]$it["id"]
                    text      = [string]$it["text"]
                    category  = if ($it["category"]) { [string]$it["category"] } else { "fact" }
                    source    = if ($it["source"]) { [string]$it["source"] } else { "manual" }
                    updatedAt = if ($it["updatedAt"]) { [string]$it["updatedAt"] } else { "" }
                })
            }
        }
        return [object[]]@($arr.ToArray())
    } finally {
        [System.Threading.Monitor]::Exit($lk)
    }
}

function global:Add-UserMemory {
    param(
        $State,
        [string]$OwnerScope = "local",
        [string]$Text,
        [string]$Category = "fact",
        [string]$Source = "manual",
        [string]$GroundingUserText = ""
    )
    $clean = ($Text -replace '\s+', ' ').Trim()
    if ($clean.Length -lt 3 -or $clean.Length -gt 320) {
        return @{ ok = $false; error = "Memory must be between 3 and 320 characters." }
    }
    if ($Source -eq "auto" -and $GroundingUserText -and (-not (Test-MemoryGroundedInUserText -CandidateFact $clean -UserText $GroundingUserText))) {
        return @{ ok = $false; skipped = $true; reason = "not_grounded" }
    }

    $lk = if ($State.MemoryLock) { $State.MemoryLock } else { $State.SettingsLock }
    $scope = if ([string]::IsNullOrWhiteSpace($OwnerScope)) { "local" } else { $OwnerScope.Trim() }
    [System.Threading.Monitor]::Enter($lk)
    try {
        $store = Read-MemoriesStore -State $State
        $cur = New-Object System.Collections.ArrayList
        if ($store.ContainsKey($scope)) {
            foreach ($it in @($store[$scope])) {
                if ($it -is [System.Collections.IDictionary] -and $it["text"]) { [void]$cur.Add($it) }
            }
        }

        $newKey = Get-MemoryOneValueKey -Text $clean
        $nowIso = [DateTime]::UtcNow.ToString("o")
        $replaced = New-Object System.Collections.ArrayList
        $kept = New-Object System.Collections.ArrayList
        $exactDup = $false

        foreach ($old in $cur) {
            $oldText = ([string]$old["text"]).Trim()
            if ($oldText.ToLowerInvariant() -eq $clean.ToLowerInvariant()) {
                $exactDup = $true
                [void]$kept.Add(@{ id = [string]$old["id"]; text = $clean; category = $Category; source = $Source; updatedAt = $nowIso })
                continue
            }
            $oldKey = Get-MemoryOneValueKey -Text $oldText
            $sameSingleVal = ($newKey -and $oldKey -and $newKey -eq $oldKey)
            $oppConflict = Test-MemoryOppositeConflict -A $clean -B $oldText
            $negConflict = Test-MemoryNegationConflict -A $clean -B $oldText
            $nearDup = ((Get-MemoryJaccardOverlap -A $clean -B $oldText) -ge 0.80 -and (Test-MemoryHasNegation -Text $clean) -eq (Test-MemoryHasNegation -Text $oldText))
            if ($sameSingleVal -or $oppConflict -or $negConflict -or $nearDup) {
                [void]$replaced.Add($oldText)
                continue
            }
            [void]$kept.Add($old)
        }

        $newId = ""
        if (-not $exactDup) {
            $newId = [Guid]::NewGuid().ToString("N").Substring(0, 10)
            [void]$kept.Add(@{ id = $newId; text = $clean; category = $Category; source = $Source; updatedAt = $nowIso })
        }
        # Cap at 120 concise memories per user
        while ($kept.Count -gt 120) { $kept.RemoveAt(0) }
        $store[$scope] = [object[]]@($kept.ToArray())
        Write-MemoriesStore -State $State -Store $store
        return @{ ok = $true; id = $newId; duplicate = $exactDup; replaced = @($replaced.ToArray()); count = $kept.Count }
    } finally {
        [System.Threading.Monitor]::Exit($lk)
    }
}

function global:Update-UserMemory {
    param($State, [string]$OwnerScope = "local", [string]$Id, [string]$Text, [string]$Category = "")
    $clean = ($Text -replace '\s+', ' ').Trim()
    if (-not $Id -or $clean.Length -lt 3 -or $clean.Length -gt 320) {
        return @{ ok = $false; error = "Invalid memory id or text length." }
    }
    $lk = if ($State.MemoryLock) { $State.MemoryLock } else { $State.SettingsLock }
    $scope = if ([string]::IsNullOrWhiteSpace($OwnerScope)) { "local" } else { $OwnerScope.Trim() }
    [System.Threading.Monitor]::Enter($lk)
    try {
        $store = Read-MemoriesStore -State $State
        if (-not $store.ContainsKey($scope)) { return @{ ok = $false; error = "Memory not found." } }
        $found = $false
        $out = New-Object System.Collections.ArrayList
        foreach ($it in @($store[$scope])) {
            if ($it -is [System.Collections.IDictionary] -and [string]$it["id"] -eq $Id) {
                $found = $true
                $cat = if ($Category) { $Category } elseif ($it["category"]) { [string]$it["category"] } else { "fact" }
                [void]$out.Add(@{ id = $Id; text = $clean; category = $cat; source = "manual"; updatedAt = [DateTime]::UtcNow.ToString("o") })
            } elseif ($it -is [System.Collections.IDictionary]) {
                [void]$out.Add($it)
            }
        }
        if (-not $found) { return @{ ok = $false; error = "Memory not found." } }
        $store[$scope] = [object[]]@($out.ToArray())
        Write-MemoriesStore -State $State -Store $store
        return @{ ok = $true; id = $Id }
    } finally {
        [System.Threading.Monitor]::Exit($lk)
    }
}

function global:Remove-UserMemory {
    param($State, [string]$OwnerScope = "local", [string]$Id = "", [string]$MatchText = "")
    $lk = if ($State.MemoryLock) { $State.MemoryLock } else { $State.SettingsLock }
    $scope = if ([string]::IsNullOrWhiteSpace($OwnerScope)) { "local" } else { $OwnerScope.Trim() }
    [System.Threading.Monitor]::Enter($lk)
    try {
        $store = Read-MemoriesStore -State $State
        if (-not $store.ContainsKey($scope)) { return @{ ok = $true; removed = 0 } }
        $out = New-Object System.Collections.ArrayList
        $removed = 0
        foreach ($it in @($store[$scope])) {
            if (-not ($it -is [System.Collections.IDictionary])) { continue }
            $del = $false
            if ($Id -and [string]$it["id"] -eq $Id) { $del = $true }
            elseif ($MatchText -and (Get-MemoryJaccardOverlap -A ([string]$it["text"]) -B $MatchText) -ge 0.55) { $del = $true }
            if ($del) { $removed++ } else { [void]$out.Add($it) }
        }
        $store[$scope] = [object[]]@($out.ToArray())
        Write-MemoriesStore -State $State -Store $store
        return @{ ok = $true; removed = $removed; count = $out.Count }
    } finally {
        [System.Threading.Monitor]::Exit($lk)
    }
}

function global:Invoke-TidyUserMemories {
    param($State, [string]$OwnerScope = "local")
    $lk = if ($State.MemoryLock) { $State.MemoryLock } else { $State.SettingsLock }
    $scope = if ([string]::IsNullOrWhiteSpace($OwnerScope)) { "local" } else { $OwnerScope.Trim() }
    [System.Threading.Monitor]::Enter($lk)
    try {
        $store = Read-MemoriesStore -State $State
        if (-not $store.ContainsKey($scope)) { return @{ ok = $true; before = 0; after = 0; merged = 0 } }
        $rawList = @($store[$scope] | Where-Object { $_ -is [System.Collections.IDictionary] -and $_["text"] })
        $before = $rawList.Count
        # Keep newest entries winning on conflicts, and richer/longer text winning on near-duplicates
        $kept = New-Object System.Collections.ArrayList
        for ($i = $rawList.Count - 1; $i -ge 0; $i--) {
            $entry = $rawList[$i]
            $eTxt = ([string]$entry["text"]).Trim()
            $eKey = Get-MemoryOneValueKey -Text $eTxt
            $skip = $false
            for ($j = 0; $j -lt $kept.Count; $j++) {
                $newer = $kept[$j]
                $nTxt = ([string]$newer["text"]).Trim()
                if ($eTxt.ToLowerInvariant() -eq $nTxt.ToLowerInvariant()) { $skip = $true; break }
                $nKey = Get-MemoryOneValueKey -Text $nTxt
                if ($eKey -and $nKey -and $eKey -eq $nKey) { $skip = $true; break }
                if (Test-MemoryOppositeConflict -A $eTxt -B $nTxt) { $skip = $true; break }
                if (Test-MemoryNegationConflict -A $eTxt -B $nTxt) { $skip = $true; break }
                $ov = Get-MemoryJaccardOverlap -A $eTxt -B $nTxt
                if ($ov -ge 0.72 -and (Test-MemoryHasNegation -Text $eTxt) -eq (Test-MemoryHasNegation -Text $nTxt)) {
                    if ($eTxt.Length -gt $nTxt.Length + 8) {
                        $kept[$j] = $entry
                    }
                    $skip = $true
                    break
                }
            }
            if (-not $skip) { [void]$kept.Add($entry) }
        }
        $kept.Reverse()
        $store[$scope] = [object[]]@($kept.ToArray())
        Write-MemoriesStore -State $State -Store $store
        return @{ ok = $true; before = $before; after = $kept.Count; merged = ($before - $kept.Count) }
    } finally {
        [System.Threading.Monitor]::Exit($lk)
    }
}

function global:Get-MemoryPromptBlock {
    param($State, [string]$OwnerScope = "local", [int]$MaxItems = 25)
    $sc = if (Get-Command Get-ServerSettings -ErrorAction SilentlyContinue) { Get-ServerSettings -State $State } else { @{ memoryEnabled = $true } }
    if ($null -ne $sc.memoryEnabled -and (-not [bool]$sc.memoryEnabled)) { return "" }
    $items = @(Get-UserMemories -State $State -OwnerScope $OwnerScope)
    if ($items.Count -eq 0) { return "" }
    $start = [Math]::Max(0, $items.Count - $MaxItems)
    $sb = New-Object System.Text.StringBuilder
    [void]$sb.AppendLine("<user_memory>")
    [void]$sb.AppendLine("Known facts and preferences saved from earlier chats with this user (use naturally when relevant; do not mention this block):")
    for ($i = $start; $i -lt $items.Count; $i++) {
        [void]$sb.AppendLine("- " + [string]$items[$i].text)
    }
    [void]$sb.Append("</user_memory>")
    return $sb.ToString()
}

function global:Invoke-AutoCaptureUserMemories {
    param($State, [string]$OwnerScope = "local", [string]$UserText)
    $sc = if (Get-Command Get-ServerSettings -ErrorAction SilentlyContinue) { Get-ServerSettings -State $State } else { @{ memoryEnabled = $true } }
    if ($null -ne $sc.memoryEnabled -and (-not [bool]$sc.memoryEnabled)) { return @() }
    if ([string]::IsNullOrWhiteSpace($UserText) -or $UserText.Length -lt 8 -or $UserText.Length -gt 800) { return @() }
    # Skip slash commands or pasted code blocks
    if ($UserText.TrimStart().StartsWith("/") -or $UserText.Contains('```') -or $UserText.TrimEnd().EndsWith("?")) { return @() }

    $captured = New-Object System.Collections.ArrayList
    $rules = @(
        @{ rx = '(?i)(?:^|[.!?]\s+)(?:please\s+)?remember\s+(?:that\s+)?([^.!?\n]{4,180})'; cat = "note" },
        @{ rx = '(?i)(?:^|[.!?]\s+)(?:lembra-te|lembre-se|memoriza|guarda)\s+(?:que\s+)?([^.!?\n]{4,180})'; cat = "note" },
        @{ rx = '(?i)(?:^|[.!?]\s+)(my\s+(?:name|city|country|job|employer|age|time ?zone|preferred\s+[\w ]{2,24}|favou?rite\s+[\w ]{2,24})\s+(?:is|are)\s+[^.!?\n]{2,90})'; cat = "profile" },
        @{ rx = '(?i)(?:^|[.!?]\s+)(i\s+(?:live|reside)\s+in\s+[^.!?\n]{2,80})'; cat = "profile" },
        @{ rx = '(?i)(?:^|[.!?]\s+)(i\s+(?:always\s+)?(?:prefer|like|love|dislike|hate|avoid|don''t like|use)\s+[^.!?\n]{3,110})'; cat = "preference" },
        @{ rx = '(?i)(?:^|[.!?]\s+)(always\s+(?:reply|respond|answer|write|speak|explain)\s+[^.!?\n]{3,110})'; cat = "preference" },
        @{ rx = '(?i)(?:^|[.!?]\s+)((?:eu\s+)?(?:moro|vivo)\s+(?:em|no|na)\s+[^.!?\n]{2,80})'; cat = "profile" },
        @{ rx = '(?i)(?:^|[.!?]\s+)((?:eu\s+)?(?:prefiro|n[aã]o gosto de|detesto|odeio|gosto de)\s+[^.!?\n]{3,110})'; cat = "preference" },
        @{ rx = '(?i)(?:^|[.!?]\s+)(o meu nome [eé]\s+[^.!?\n]{2,60})'; cat = "profile" }
    )
    foreach ($r in $rules) {
        foreach ($m in [regex]::Matches($UserText, $r.rx)) {
            $fact = ($m.Groups[1].Value -replace '\s+', ' ').Trim(" .,:;")
            if ($fact.Length -lt 4 -or $fact.Length -gt 200) { continue }
            $res = Add-UserMemory -State $State -OwnerScope $OwnerScope -Text $fact -Category $r.cat -Source "auto" -GroundingUserText $UserText
            if ($res.ok -and (-not $res.duplicate)) { [void]$captured.Add($fact) }
            if ($captured.Count -ge 3) { return @($captured.ToArray()) }
        }
    }
    return @($captured.ToArray())
}

# ==============================================================================
# 2. Blind Model A/B Comparison Arena + Elo Leaderboard
# ==============================================================================

function global:Read-ArenaStore {
    param($State)
    $def = @{ ratings = @{}; votes = @() }
    $fp = if ($State -and $State.ArenaFile) { $State.ArenaFile } else { "" }
    if (-not $fp -or -not (Test-Path -LiteralPath $fp -PathType Leaf)) { return $def }
    try {
        $raw = ([System.IO.File]::ReadAllText($fp, [System.Text.Encoding]::UTF8) -replace "^\uFEFF", "").Trim()
        if (-not $raw -or -not $raw.StartsWith("{")) { return $def }
        $p = ConvertFrom-JsonLarge -JsonText $raw
        if ($p -is [System.Collections.IDictionary]) {
            if (-not $p.ContainsKey("ratings") -or -not ($p["ratings"] -is [System.Collections.IDictionary])) { $p["ratings"] = @{} }
            if (-not $p.ContainsKey("votes")) { $p["votes"] = @() }
            return $p
        }
        return $def
    } catch { return $def }
}

function global:Write-ArenaStore {
    param($State, [System.Collections.IDictionary]$Store)
    $fp = $State.ArenaFile
    $dir = Split-Path -Parent $fp
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    $tmp = "$fp.tmp"
    [System.IO.File]::WriteAllText($tmp, (ConvertTo-JsonLarge -InputObject $Store), (New-Object System.Text.UTF8Encoding($false)))
    Move-Item -LiteralPath $tmp -Destination $fp -Force
}

function global:Get-ArenaLeaderboard {
    param($State)
    $lk = if ($State.ArenaLock) { $State.ArenaLock } else { $State.SettingsLock }
    [System.Threading.Monitor]::Enter($lk)
    try {
        $st = Read-ArenaStore -State $State
        $rows = New-Object System.Collections.ArrayList
        foreach ($mk in $st["ratings"].Keys) {
            $rec = $st["ratings"][$mk]
            if ($rec -is [System.Collections.IDictionary]) {
                [void]$rows.Add(@{
                    model   = [string]$mk
                    elo     = [Math]::Round([double]$rec["elo"], 0)
                    wins    = [int]$rec["wins"]
                    losses  = [int]$rec["losses"]
                    ties    = [int]$rec["ties"]
                    matches = [int]$rec["matches"]
                })
            }
        }
        $sorted = @($rows.ToArray() | Sort-Object -Property @{ Expression = { $_.elo }; Descending = $true }, @{ Expression = { $_.wins }; Descending = $true })
        $recent = @($st["votes"])
        if ($recent.Count -gt 20) { $recent = $recent[($recent.Count - 20)..($recent.Count - 1)] }
        return @{ ok = $true; totalVotes = @($st["votes"]).Count; leaderboard = [object[]]$sorted; recent = [object[]]@($recent) }
    } finally {
        [System.Threading.Monitor]::Exit($lk)
    }
}

function global:Record-ArenaVote {
    param($State, [string]$ModelA, [string]$ModelB, [string]$Winner, [bool]$IsBlind = $true, [string]$PromptSnippet = "", [string]$OwnerScope = "local")
    $ma = $ModelA.Trim(); $mb = $ModelB.Trim()
    if (-not $ma -or -not $mb -or $ma -eq $mb) {
        return @{ ok = $false; error = "Pick two different models." }
    }
    if ($Winner -notin @("a", "b", "tie")) {
        return @{ ok = $false; error = "Winner must be a, b, or tie." }
    }
    $lk = if ($State.ArenaLock) { $State.ArenaLock } else { $State.SettingsLock }
    [System.Threading.Monitor]::Enter($lk)
    try {
        $st = Read-ArenaStore -State $State
        $ratings = $st["ratings"]
        foreach ($m in @($ma, $mb)) {
            if (-not $ratings.ContainsKey($m) -or -not ($ratings[$m] -is [System.Collections.IDictionary])) {
                $ratings[$m] = @{ elo = 1500.0; wins = 0; losses = 0; ties = 0; matches = 0 }
            }
        }
        $ra = [double]$ratings[$ma]["elo"]
        $rb = [double]$ratings[$mb]["elo"]
        $ea = 1.0 / (1.0 + [Math]::Pow(10.0, ($rb - $ra) / 400.0))
        $eb = 1.0 - $ea
        $sa = switch ($Winner) { "a" { 1.0 } "b" { 0.0 } default { 0.5 } }
        $sb = 1.0 - $sa
        $k = 32.0
        $newRa = [Math]::Round($ra + $k * ($sa - $ea), 1)
        $newRb = [Math]::Round($rb + $k * ($sb - $eb), 1)

        $ratings[$ma]["elo"] = $newRa
        $ratings[$mb]["elo"] = $newRb
        $ratings[$ma]["matches"] = [int]$ratings[$ma]["matches"] + 1
        $ratings[$mb]["matches"] = [int]$ratings[$mb]["matches"] + 1
        if ($Winner -eq "a") { $ratings[$ma]["wins"] = [int]$ratings[$ma]["wins"] + 1; $ratings[$mb]["losses"] = [int]$ratings[$mb]["losses"] + 1 }
        elseif ($Winner -eq "b") { $ratings[$mb]["wins"] = [int]$ratings[$mb]["wins"] + 1; $ratings[$ma]["losses"] = [int]$ratings[$ma]["losses"] + 1 }
        else { $ratings[$ma]["ties"] = [int]$ratings[$ma]["ties"] + 1; $ratings[$mb]["ties"] = [int]$ratings[$mb]["ties"] + 1 }

        $votes = New-Object System.Collections.ArrayList
        foreach ($v in @($st["votes"])) { [void]$votes.Add($v) }
        $snip = if ($PromptSnippet.Length -gt 120) { $PromptSnippet.Substring(0, 120) } else { $PromptSnippet }
        [void]$votes.Add(@{
            ts      = [DateTime]::UtcNow.ToString("o")
            modelA  = $ma
            modelB  = $mb
            winner  = $Winner
            isBlind = $IsBlind
            prompt  = $snip
            owner   = $OwnerScope
        })
        while ($votes.Count -gt 200) { $votes.RemoveAt(0) }
        $st["votes"] = [object[]]@($votes.ToArray())
        Write-ArenaStore -State $State -Store $st
        return @{
            ok = $true
            deltaA = [Math]::Round($newRa - $ra, 1)
            deltaB = [Math]::Round($newRb - $rb, 1)
            eloA = [Math]::Round($newRa, 0)
            eloB = [Math]::Round($newRb, 0)
        }
    } finally {
        [System.Threading.Monitor]::Exit($lk)
    }
}

function global:Reset-ArenaLeaderboard {
    param($State)
    $lk = if ($State.ArenaLock) { $State.ArenaLock } else { $State.SettingsLock }
    [System.Threading.Monitor]::Enter($lk)
    try {
        Write-ArenaStore -State $State -Store @{ ratings = @{}; votes = @() }
        return @{ ok = $true }
    } finally {
        [System.Threading.Monitor]::Exit($lk)
    }
}

# ==============================================================================
# 3. Deep Research Orchestration Mode (plan -> search -> read -> cited synthesis)
# ==============================================================================

function global:Invoke-ResearchLlmText {
    param($State, [string]$Model, [string]$SystemPrompt, [string]$UserPrompt, [int]$MaxTokens = 1600, [double]$Temp = 0.2)
    if ($Model -match '^provider:([^:]+):(.+)$') {
        $provId = $Matches[1]; $pm = $Matches[2]
        $prov = Get-ProviderById -State $State -ProviderId $provId -MaskSecrets $false
        if (-not $prov) { throw "Configured cloud provider '$provId' not found." }
        $msgs = @(@{ role = "system"; content = $SystemPrompt }, @{ role = "user"; content = $UserPrompt })
        if ($prov.kind -eq "anthropic") {
            $url = $prov.baseUrl.TrimEnd('/') + "/messages"
            $body = @{ model = $pm; max_tokens = $MaxTokens; temperature = $Temp; system = $SystemPrompt; messages = @(@{ role = "user"; content = $UserPrompt }) }
            $req = [System.Net.HttpWebRequest]::Create($url)
            $req.Method = "POST"; $req.Timeout = 180000; $req.ReadWriteTimeout = 180000; $req.ContentType = "application/json"
            $req.Headers["x-api-key"] = [string]$prov.apiKey
            $req.Headers["anthropic-version"] = "2023-06-01"
            $jb = [System.Text.Encoding]::UTF8.GetBytes((ConvertTo-JsonLarge -InputObject $body))
            $req.ContentLength = $jb.Length
            $rs = $req.GetRequestStream(); $rs.Write($jb, 0, $jb.Length); $rs.Close()
            $resp = $req.GetResponse()
            $sr = New-Object System.IO.StreamReader($resp.GetResponseStream(), [System.Text.Encoding]::UTF8)
            $parsed = ConvertFrom-JsonLarge -JsonText ($sr.ReadToEnd())
            $sr.Close(); $resp.Close()
            $sb = New-Object System.Text.StringBuilder
            foreach ($bl in @($parsed["content"])) { if ($bl -is [System.Collections.IDictionary] -and $bl["type"] -eq "text") { [void]$sb.Append([string]$bl["text"]) } }
            $rawAn = $sb.ToString()
            return ([regex]::Replace($rawAn, '(?is)<think>[\s\S]*?(?:</think>|$)', '').Trim())
        } else {
            $url = $prov.baseUrl.TrimEnd('/') + "/chat/completions"
            $body = @{ model = $pm; messages = $msgs; max_tokens = $MaxTokens; stream = $false }
            if ($pm -notmatch '(?i)(?:^|/)(?:o1|o3|o4|gpt-5)(?:-|$)|deepseek-reasoner') {
                $body.temperature = $Temp
            }
            $req = [System.Net.HttpWebRequest]::Create($url)
            $req.Method = "POST"; $req.Timeout = 180000; $req.ReadWriteTimeout = 180000; $req.ContentType = "application/json"
            if ($prov.apiKey) { $req.Headers["Authorization"] = "Bearer $($prov.apiKey)" }
            if ($prov.headers -is [System.Collections.IDictionary]) {
                foreach ($hk in $prov.headers.Keys) {
                    $hv = [string]$prov.headers[$hk]
                    if ($hk -and $hv) { try { $req.Headers[[string]$hk] = $hv } catch {} }
                }
            }
            $jb = [System.Text.Encoding]::UTF8.GetBytes((ConvertTo-JsonLarge -InputObject $body))
            $req.ContentLength = $jb.Length
            $rs = $req.GetRequestStream(); $rs.Write($jb, 0, $jb.Length); $rs.Close()
            $resp = $req.GetResponse()
            $sr = New-Object System.IO.StreamReader($resp.GetResponseStream(), [System.Text.Encoding]::UTF8)
            $parsed = ConvertFrom-JsonLarge -JsonText ($sr.ReadToEnd())
            $sr.Close(); $resp.Close()
            $ch = @($parsed["choices"])
            if ($ch.Count -gt 0 -and $ch[0]["message"] -and $ch[0]["message"]["content"]) {
                $rawOa = [string]$ch[0]["message"]["content"]
                return ([regex]::Replace($rawOa, '(?is)<think>[\s\S]*?(?:</think>|$)', '').Trim())
            }
            return ""
        }
    }

    $olBase = Get-OllamaBaseUrl -State $State
    $sc = Get-ServerSettings -State $State
    $sysHw = Get-SystemHardwareProfile -State $State
    $useCtx = [int]$sysHw.defaultCtx
    if ($sc.modelContexts -and $sc.modelContexts.ContainsKey($Model)) {
        $useCtx = [Math]::Max($useCtx, [int]$sc.modelContexts[$Model])
    }
    $useCtx = [Math]::Max(8192, [Math]::Min(32768, $useCtx))
    $payload = @{
        model    = $Model
        stream   = $false
        think    = $false
        messages = @(@{ role = "system"; content = $SystemPrompt }, @{ role = "user"; content = $UserPrompt })
        options  = @{ num_ctx = $useCtx; num_predict = $MaxTokens; temperature = $Temp }
    }
    $jb = [System.Text.Encoding]::UTF8.GetBytes((ConvertTo-JsonLarge -InputObject $payload))
    $req = [System.Net.HttpWebRequest]::Create("$olBase/api/chat")
    $req.Method = "POST"; $req.Timeout = 240000; $req.ReadWriteTimeout = 180000; $req.ContentType = "application/json; charset=utf-8"
    $req.ContentLength = $jb.Length
    $rs = $req.GetRequestStream(); $rs.Write($jb, 0, $jb.Length); $rs.Close()
    $resp = $req.GetResponse()
    $sr = New-Object System.IO.StreamReader($resp.GetResponseStream(), [System.Text.Encoding]::UTF8)
    $parsed = ConvertFrom-JsonLarge -JsonText ($sr.ReadToEnd())
    $sr.Close(); $resp.Close()
    if ($parsed -and $parsed["message"] -and $parsed["message"]["content"]) {
        $rawOl = [string]$parsed["message"]["content"]
        return ([regex]::Replace($rawOl, '(?is)<think>[\s\S]*?(?:</think>|$)', '').Trim())
    }
    return ""
}

function global:Start-DeepResearchRun {
    param($State, [string]$Topic, [string]$Model, [int]$MaxSources = 6, [string]$OwnerScope = "local")
    $cleanTopic = $Topic.Trim()
    if ($cleanTopic.Length -lt 3) { return @{ ok = $false; error = "Enter a research topic (at least 3 characters)." } }
    if ([string]::IsNullOrWhiteSpace($Model)) { return @{ ok = $false; error = "Select a model first." } }
    $capSrc = [Math]::Max(3, [Math]::Min(10, $MaxSources))
    $runId = "res_" + [Guid]::NewGuid().ToString("N").Substring(0, 10)
    $runObj = [hashtable]::Synchronized(@{
        id          = $runId
        owner       = $OwnerScope
        topic       = $cleanTopic
        model       = $Model
        status      = "running"
        phase       = "planning"
        message     = "Planning search angles..."
        pct         = 10
        cancel      = $false
        queries     = @()
        sources     = @()
        report      = ""
        error       = ""
        startedAt   = [DateTime]::UtcNow.ToString("o")
        finishedAt  = ""
    })

    $lk = if ($State.ResearchLock) { $State.ResearchLock } else { $State.SettingsLock }
    [System.Threading.Monitor]::Enter($lk)
    try {
        if (-not $State.ResearchRuns) { $State.ResearchRuns = [hashtable]::Synchronized(@{}) }
        # Keep at most 12 recent runs in memory
        if ($State.ResearchRuns.Count -ge 12) {
            $oldest = @($State.ResearchRuns.Values | Sort-Object -Property startedAt | Select-Object -First 4)
            foreach ($ov in $oldest) { $State.ResearchRuns.Remove($ov.id) }
        }
        $State.ResearchRuns[$runId] = $runObj
    } finally {
        [System.Threading.Monitor]::Exit($lk)
    }

    $ps = [powershell]::Create()
    $ps.RunspacePool = $State.AgentPool
    [void]$ps.AddScript({
        param($State, $Run, $CapSrc)
        try {
            Add-Type -AssemblyName System.Web.Extensions -ErrorAction SilentlyContinue
            if (-not (Get-Command ConvertFrom-JsonLarge -ErrorAction SilentlyContinue)) { . $State.LibPath }
            if (-not (Get-Command Get-ProviderById -ErrorAction SilentlyContinue) -and $State.ProvidersLibPath -and (Test-Path -LiteralPath $State.ProvidersLibPath)) { . $State.ProvidersLibPath }
            if (-not (Get-Command Invoke-ResearchLlmText -ErrorAction SilentlyContinue) -and $State.WorkspaceIntelLibPath -and (Test-Path -LiteralPath $State.WorkspaceIntelLibPath)) { . $State.WorkspaceIntelLibPath }
            $topic = [string]$Run.topic
            $model = [string]$Run.model

            # Phase 1: Plan 3-4 focused web search queries
            $queries = New-Object System.Collections.ArrayList
            try {
                $planText = Invoke-ResearchLlmText -State $State -Model $model `
                    -SystemPrompt "Output ONLY 3 to 4 concise web search queries, one per line, no numbering, no quotes, no commentary." `
                    -UserPrompt "Topic to research thoroughly: $topic" -MaxTokens 220 -Temp 0.2
                foreach ($ln in ($planText -split "`r?`n")) {
                    $q = ($ln -replace '^\s*(?:\d+[.)]|[-*•])\s*', '').Trim(' "`'' ')
                    if ($q.Length -ge 4 -and $q.Length -le 120 -and (-not ($queries -contains $q))) {
                        [void]$queries.Add($q)
                    }
                    if ($queries.Count -ge 4) { break }
                }
            } catch {}
            if ($queries.Count -eq 0) {
                [void]$queries.Add($topic)
                [void]$queries.Add("$topic comparison benchmarks details")
                [void]$queries.Add("$topic limitations issues")
            }
            $Run.queries = [object[]]@($queries.ToArray())
            if ($Run.cancel) { throw "Research cancelled." }

            # Phase 2: Run live web searches and deduplicate URLs with domain diversity
            $Run.phase = "searching"; $Run.pct = 25; $Run.message = "Searching web across $($queries.Count) angles..."
            $urlSeen = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
            $domCount = @{}
            $candidates = New-Object System.Collections.ArrayList
            foreach ($q in $queries) {
                if ($Run.cancel) { throw "Research cancelled." }
                $srObj = Invoke-LiveWebSearch -Query $q
                foreach ($it in @($srObj.results | Select-Object -First 6)) {
                    if (-not ($it -is [System.Collections.IDictionary])) { continue }
                    $title = [string]$it["title"]
                    $url = [string]$it["url"]
                    $snip = [string]$it["snippet"]
                    if (-not $url -or $url -notmatch '^https?://') { continue }
                    if (-not $urlSeen.Add($url)) { continue }
                    $dom = ""
                    try { $dom = ([uri]$url).Host.ToLowerInvariant() -replace '^www\.', '' } catch {}
                    $dc = if ($dom -and $domCount.ContainsKey($dom)) { [int]$domCount[$dom] } else { 0 }
                    if ($dc -ge 2) { continue }
                    if ($dom) { $domCount[$dom] = $dc + 1 }
                    [void]$candidates.Add(@{ title = $title; url = $url; snippet = $snip; domain = $dom })
                }
            }

            if ($candidates.Count -eq 0) {
                throw "No public web sources found for this topic."
            }

            # Phase 3: Fetch top sources (SSRF-guarded) & extract concise evidence
            $toRead = @($candidates.ToArray() | Select-Object -First $CapSrc)
            $evidence = New-Object System.Collections.ArrayList
            $srcMeta = New-Object System.Collections.ArrayList
            $idx = 0
            foreach ($c in $toRead) {
                if ($Run.cancel) { throw "Research cancelled." }
                $idx++
                $Run.phase = "reading"
                $Run.pct = [int](30 + ($idx * 40.0 / $toRead.Count))
                $Run.message = "Reading source $idx/$($toRead.Count): $($c.domain)..."
                $pageTxt = ""
                try {
                    $fRes = Invoke-FetchWebpage -Url ([string]$c.url)
                    if ($fRes -is [System.Collections.IDictionary] -and [bool]$fRes["ok"] -and $fRes["text"]) {
                        $pageTxt = ([string]$fRes["text"]).Trim()
                    }
                } catch {}
                if (-not $pageTxt) { $pageTxt = [string]$c.snippet }
                if ($pageTxt.Length -gt 2400) { $pageTxt = $pageTxt.Substring(0, 2400) }
                if ($pageTxt.Length -lt 40) { continue }
                $num = $evidence.Count + 1
                [void]$srcMeta.Add(@{ index = $num; title = [string]$c.title; url = [string]$c.url; domain = [string]$c.domain; excerptLen = $pageTxt.Length })
                [void]$evidence.Add("[$num] $($c.title) ($($c.url))`n$pageTxt")
            }
            $Run.sources = [object[]]@($srcMeta.ToArray())
            if ($evidence.Count -eq 0) {
                throw "Could not extract readable text from any discovered source."
            }
            if ($Run.cancel) { throw "Research cancelled." }

            # Phase 4: Synthesize structured cited Markdown report
            $Run.phase = "synthesizing"; $Run.pct = 82; $Run.message = "Synthesizing report from $($evidence.Count) sources..."
            $evBlob = ($evidence.ToArray() -join "`n`n---`n`n")
            $sysP = "You are a careful research analyst. Write a clear, concise Markdown report answering the user's topic using ONLY the provided numbered sources. Cite claims inline using [1], [2], etc. Include these sections: Summary, Key Findings, Caveats / Uncertainties, and Sources. Never invent URLs or facts not supported by the sources."
            $usrP = "Topic: $topic`n`nSources:`n$evBlob"
            $report = Invoke-ResearchLlmText -State $State -Model $model -SystemPrompt $sysP -UserPrompt $usrP -MaxTokens 2200 -Temp 0.25
            if (-not $report -or -not $report.Trim()) {
                throw "Model returned an empty report."
            }
            $Run.report = $report.Trim()
            $Run.phase = "done"
            $Run.status = "done"
            $Run.pct = 100
            $Run.message = "Complete ($($srcMeta.Count) sources cited)"
            $Run.finishedAt = [DateTime]::UtcNow.ToString("o")
        } catch {
            $msg = [string]$_.Exception.Message
            $Run.status = if ($Run.cancel) { "cancelled" } else { "error" }
            $Run.phase = $Run.status
            $Run.error = $msg
            $Run.message = $msg
            $Run.finishedAt = [DateTime]::UtcNow.ToString("o")
        }
    }).AddArgument($State).AddArgument($runObj).AddArgument($capSrc)
    $handle = $ps.BeginInvoke()
    if ($State.ActiveAgentWorkers) {
        if ($State.AgentRunsLock) {
            [System.Threading.Monitor]::Enter($State.AgentRunsLock)
            try { [void]$State.ActiveAgentWorkers.Add(@{ PS = $ps; Handle = $handle }) } finally { [System.Threading.Monitor]::Exit($State.AgentRunsLock) }
        } else {
            [void]$State.ActiveAgentWorkers.Add(@{ PS = $ps; Handle = $handle })
        }
    }
    return @{ ok = $true; runId = $runId; status = "running" }
}

function global:Get-DeepResearchStatus {
    param($State, [string]$RunId, [string]$OwnerScope = "local", [bool]$IsAdmin = $false)
    if (-not $State -or -not $State.ResearchRuns -or -not $State.ResearchRuns.ContainsKey($RunId)) {
        return $null
    }
    $r = $State.ResearchRuns[$RunId]
    if (-not $IsAdmin -and $r.owner -and $r.owner -ne $OwnerScope) { return $null }
    return @{
        ok         = $true
        id         = $r.id
        topic      = $r.topic
        model      = $r.model
        status     = $r.status
        phase      = $r.phase
        message    = $r.message
        pct        = $r.pct
        queries    = $r.queries
        sources    = $r.sources
        report     = $r.report
        error      = $r.error
        startedAt  = $r.startedAt
        finishedAt = $r.finishedAt
    }
}

function global:Stop-DeepResearchRun {
    param($State, [string]$RunId, [string]$OwnerScope = "local", [bool]$IsAdmin = $false)
    if (-not $State -or -not $State.ResearchRuns -or -not $State.ResearchRuns.ContainsKey($RunId)) {
        return @{ ok = $false; error = "Research run not found." }
    }
    $r = $State.ResearchRuns[$RunId]
    if (-not $IsAdmin -and $r.owner -and $r.owner -ne $OwnerScope) {
        return @{ ok = $false; error = "Forbidden." }
    }
    $r.cancel = $true
    return @{ ok = $true }
}
