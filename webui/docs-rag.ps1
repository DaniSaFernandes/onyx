# Onyx — Zero-Dependency Document Extraction (PDF/DOCX/XLSX/PPTX) & Workspaces RAG
# Pure PowerShell 5.1 + .NET Framework 4.8 (System.IO.Compression + XmlDocument + DeflateStream)

Add-Type -AssemblyName System.IO.Compression -ErrorAction SilentlyContinue
Add-Type -AssemblyName System.IO.Compression.FileSystem -ErrorAction SilentlyContinue

function global:Decode-PdfLiteralString {
    param([string]$Raw)
    if (-not $Raw) { return "" }
    $sb = New-Object System.Text.StringBuilder
    $len = $Raw.Length
    for ($i = 0; $i -lt $len; $i++) {
        $ch = $Raw[$i]
        if ($ch -eq '\' -and ($i + 1) -lt $len) {
            $i++
            $nx = $Raw[$i]
            switch ($nx) {
                'n' { [void]$sb.Append("`n") }
                'r' { [void]$sb.Append("`r") }
                't' { [void]$sb.Append("`t") }
                'b' { [void]$sb.Append(" ") }
                'f' { [void]$sb.Append("`n") }
                '(' { [void]$sb.Append('(') }
                ')' { [void]$sb.Append(')') }
                '\' { [void]$sb.Append('\') }
                "`r" { if (($i + 1) -lt $len -and $Raw[$i + 1] -eq "`n") { $i++ } }
                "`n" { }
                default {
                    if ($nx -ge '0' -and $nx -le '7') {
                        $oct = [string]$nx
                        for ($k = 0; $k -lt 2 -and ($i + 1) -lt $len; $k++) {
                            $d = $Raw[$i + 1]
                            if ($d -ge '0' -and $d -le '7') { $oct += $d; $i++ } else { break }
                        }
                        try { [void]$sb.Append([char][Convert]::ToInt32($oct, 8)) } catch {}
                    } else { [void]$sb.Append($nx) }
                }
            }
        } else {
            [void]$sb.Append($ch)
        }
    }
    return $sb.ToString()
}

function global:Decode-PdfHexString {
    param([string]$Hex, $CMap = $null)
    $clean = ($Hex -replace '\s+', '').ToUpperInvariant()
    if (-not $clean) { return "" }
    if (($clean.Length % 2) -eq 1) { $clean += "0" }
    # Try ToUnicode CMap lookup (4-hex-char CID or 2-hex-char code) first when available
    if ($CMap -and $CMap.Count -gt 0) {
        $sbC = New-Object System.Text.StringBuilder
        $pos = 0; $hitAny = $false
        while ($pos -lt $clean.Length) {
            if (($pos + 4) -le $clean.Length) {
                $k4 = $clean.Substring($pos, 4)
                if ($CMap.ContainsKey($k4)) { [void]$sbC.Append($CMap[$k4]); $pos += 4; $hitAny = $true; continue }
            }
            $k2 = $clean.Substring($pos, 2)
            if ($CMap.ContainsKey($k2)) { [void]$sbC.Append($CMap[$k2]); $hitAny = $true }
            else { try { [void]$sbC.Append([char][Convert]::ToByte($k2, 16)) } catch {} }
            $pos += 2
        }
        if ($hitAny) { return $sbC.ToString() }
    }
    $bytes = New-Object byte[] ($clean.Length / 2)
    for ($i = 0; $i -lt $bytes.Length; $i++) {
        try { $bytes[$i] = [Convert]::ToByte($clean.Substring($i * 2, 2), 16) } catch { $bytes[$i] = 32 }
    }
    if ($bytes.Length -ge 2 -and $bytes[0] -eq 0xFE -and $bytes[1] -eq 0xFF) {
        return [System.Text.Encoding]::BigEndianUnicode.GetString($bytes, 2, $bytes.Length - 2)
    }
    return [System.Text.Encoding]::GetEncoding("ISO-8859-1").GetString($bytes)
}

function global:Parse-PdfToUnicodeCMap {
    param([string]$StreamText)
    $map = @{}
    if (-not $StreamText -or $StreamText -notmatch 'beginbfchar|beginbfrange') { return $map }
    # beginbfchar entries: <0041> <0041> or <01> <00E9>
    foreach ($blk in [regex]::Matches($StreamText, '(?s)beginbfchar(.*?)endbfchar')) {
        foreach ($m in [regex]::Matches($blk.Groups[1].Value, '<([0-9A-Fa-f]+)>\s*<([0-9A-Fa-f]+)>')) {
            $src = $m.Groups[1].Value.ToUpperInvariant()
            $dstHex = $m.Groups[2].Value.ToUpperInvariant()
            $chars = New-Object System.Text.StringBuilder
            for ($i = 0; ($i + 4) -le $dstHex.Length; $i += 4) {
                try { [void]$chars.Append([char][Convert]::ToInt32($dstHex.Substring($i, 4), 16)) } catch {}
            }
            if ($chars.Length -gt 0) { $map[$src] = $chars.ToString() }
        }
    }
    # beginbfrange entries: <0041> <0043> <0061>
    foreach ($blk in [regex]::Matches($StreamText, '(?s)beginbfrange(.*?)endbfrange')) {
        foreach ($m in [regex]::Matches($blk.Groups[1].Value, '<([0-9A-Fa-f]+)>\s*<([0-9A-Fa-f]+)>\s*<([0-9A-Fa-f]+)>')) {
            try {
                $sHex = $m.Groups[1].Value.ToUpperInvariant()
                $width = $sHex.Length
                $startCode = [Convert]::ToInt32($sHex, 16)
                $endCode = [Convert]::ToInt32($m.Groups[2].Value, 16)
                $dstStart = [Convert]::ToInt32($m.Groups[3].Value, 16)
                if (($endCode - $startCode) -ge 0 -and ($endCode - $startCode) -le 512) {
                    for ($c = 0; $c -le ($endCode - $startCode); $c++) {
                        $k = ($startCode + $c).ToString("X$width")
                        $map[$k] = [string][char]($dstStart + $c)
                    }
                }
            } catch {}
        }
    }
    return $map
}

function global:Extract-PdfContentStreamText {
    param([string]$Content, $CMap = $null)
    if (-not $Content) { return "" }
    $sb = New-Object System.Text.StringBuilder
    foreach ($bt in [regex]::Matches($Content, '(?s)\bBT\b(.*?)\bET\b')) {
        $blk = $bt.Groups[1].Value
        $lineSb = New-Object System.Text.StringBuilder
        $tokPat = '(?s)\[((?:[^\[\]\\]|\\.)*)\]\s*TJ|\(((?:[^()\\]|\\.)*)\)\s*(?:Tj|''|")|<([0-9A-Fa-f\s]+)>\s*Tj|\b(T\*|Td|TD)\b'
        foreach ($m in [regex]::Matches($blk, $tokPat)) {
            if ($m.Groups[1].Success) {
                $arrStr = $m.Groups[1].Value
                foreach ($am in [regex]::Matches($arrStr, '(?s)\(((?:[^()\\]|\\.)*)\)|<([0-9A-Fa-f\s]+)>|(-?\d+(?:\.\d+)?)')) {
                    if ($am.Groups[1].Success) { [void]$lineSb.Append((Decode-PdfLiteralString -Raw $am.Groups[1].Value)) }
                    elseif ($am.Groups[2].Success) { [void]$lineSb.Append((Decode-PdfHexString -Hex $am.Groups[2].Value -CMap $CMap)) }
                    elseif ($am.Groups[3].Success) {
                        $kern = 0.0
                        if ([double]::TryParse($am.Groups[3].Value, [System.Globalization.NumberStyles]::Any, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$kern)) {
                            if ($kern -lt -120) { [void]$lineSb.Append(' ') }
                        }
                    }
                }
            } elseif ($m.Groups[2].Success) {
                [void]$lineSb.Append((Decode-PdfLiteralString -Raw $m.Groups[2].Value))
                if ($m.Value -match '[''"]$') { [void]$lineSb.Append("`n") }
            } elseif ($m.Groups[3].Success) {
                [void]$lineSb.Append((Decode-PdfHexString -Hex $m.Groups[3].Value -CMap $CMap))
            } elseif ($m.Groups[4].Success) {
                if ($lineSb.Length -gt 0 -and $lineSb[$lineSb.Length - 1] -ne "`n") { [void]$lineSb.Append("`n") }
            }
        }
        $t = $lineSb.ToString().Trim()
        if ($t) { [void]$sb.AppendLine($t) }
    }
    return $sb.ToString().Trim()
}

function global:Invoke-ZlibInflate {
    param([byte[]]$Data)
    if (-not $Data -or $Data.Length -lt 4) { return $null }
    $startOffset = 0
    # Strip standard 2-byte zlib header (0x78 0x01 / 0x5E / 0x9C / 0xDA)
    if ($Data[0] -eq 0x78 -and (($Data[1] -eq 0x01) -or ($Data[1] -eq 0x5E) -or ($Data[1] -eq 0x9C) -or ($Data[1] -eq 0xDA))) {
        $startOffset = 2
    }
    $len = $Data.Length - $startOffset
    if ($len -le 0) { return $null }
    try {
        $inMs = [System.IO.MemoryStream]::new($Data, $startOffset, $len)
        $ds = New-Object System.IO.Compression.DeflateStream($inMs, [System.IO.Compression.CompressionMode]::Decompress)
        $outMs = New-Object System.IO.MemoryStream
        try {
            $ds.CopyTo($outMs)
            return $outMs.ToArray()
        } finally {
            $outMs.Dispose(); $ds.Dispose(); $inMs.Dispose()
        }
    } catch {
        # Fallback: try raw without skipping header
        if ($startOffset -gt 0) {
            try {
                $inMs2 = [System.IO.MemoryStream]::new($Data)
                $ds2 = New-Object System.IO.Compression.DeflateStream($inMs2, [System.IO.Compression.CompressionMode]::Decompress)
                $outMs2 = New-Object System.IO.MemoryStream
                try { $ds2.CopyTo($outMs2); return $outMs2.ToArray() } finally { $outMs2.Dispose(); $ds2.Dispose(); $inMs2.Dispose() }
            } catch {}
        }
        return $null
    }
}

function global:Extract-PdfText {
    param([byte[]]$Bytes)
    if (-not $Bytes -or $Bytes.Length -lt 8) {
        return @{ ok = $false; text = ""; pages = 0; chars = 0; format = "pdf"; scannedWarning = $false; error = "Empty PDF file." }
    }

    # Optional Python fast path (pypdf / fitz) if installed locally
    $pyCmd = Get-Command python -ErrorAction SilentlyContinue
    if ($pyCmd -and $pyCmd.Source) {
        $tmpPdf = Join-Path $env:TEMP ("onyx_ext_" + [guid]::NewGuid().ToString("N").Substring(0, 8) + ".pdf")
        try {
            [System.IO.File]::WriteAllBytes($tmpPdf, $Bytes)
            $pyScript = "import sys,json;p=sys.argv[1];out=[];`ntry:`n import fitz;doc=fitz.open(p);out=[pg.get_text('text') for pg in doc]`nexcept Exception:`n try:`n  from pypdf import PdfReader;r=PdfReader(p);out=[(pg.extract_text() or '') for pg in r.pages]`n except Exception:`n  sys.exit(2)`nprint(json.dumps({'pages':len(out),'items':out}))"
            $psi = New-Object System.Diagnostics.ProcessStartInfo
            $psi.FileName = $pyCmd.Source
            $psi.Arguments = "-c `"$pyScript`" `"$tmpPdf`""
            $psi.RedirectStandardOutput = $true
            $psi.RedirectStandardError = $true
            $psi.UseShellExecute = $false
            $psi.CreateNoWindow = $true
            $psi.StandardOutputEncoding = [System.Text.Encoding]::UTF8
            $proc = [System.Diagnostics.Process]::Start($psi)
            $outTask = $proc.StandardOutput.ReadToEndAsync()
            $errTask = $proc.StandardError.ReadToEndAsync()
            if ($proc.WaitForExit(10000) -and $proc.ExitCode -eq 0) {
                $pyOut = try { $outTask.Result } catch { "" }
                $obj = ConvertFrom-JsonLarge -JsonText $pyOut
                if ($obj -and $obj["items"]) {
                    $sbP = New-Object System.Text.StringBuilder
                    $pi = 0
                    foreach ($it in @($obj["items"])) {
                        $pi++
                        $txtP = ([string]$it).Trim()
                        if ($txtP) { [void]$sbP.AppendLine("--- Page $pi ---`n$txtP`n") }
                    }
                    $finalP = $sbP.ToString().Trim()
                    return @{
                        ok = $true; text = $finalP; pages = [int]$obj["pages"]; chars = $finalP.Length; format = "pdf"
                        scannedWarning = ($finalP.Length -lt 20); error = ""
                    }
                }
            } else {
                try { if (-not $proc.HasExited) { $proc.Kill() } } catch {}
            }
        } catch {} finally {
            if (Test-Path -LiteralPath $tmpPdf) { Remove-Item -LiteralPath $tmpPdf -Force -ErrorAction SilentlyContinue }
        }
    }

    # Built-in zero-dependency pure-.NET FlateDecode + ToUnicode CMap + BT..ET PDF text extractor
    $latin = [System.Text.Encoding]::GetEncoding("ISO-8859-1")
    $rawStr = $latin.GetString($Bytes)
    $decodedStreams = New-Object System.Collections.ArrayList
    $globalCMap = @{}
    $streamMatches = [regex]::Matches($rawStr, '(?s)<<(.*?)>>\s*stream\r?\n')
    foreach ($sm in $streamMatches) {
        $dict = $sm.Groups[1].Value
        if ($dict -match '/Subtype\s*/Image\b') { continue }
        $sStart = $sm.Index + $sm.Length
        $eIdx = $rawStr.IndexOf("endstream", $sStart, [StringComparison]::Ordinal)
        if ($eIdx -lt 0) { continue }
        $sEnd = $eIdx
        if ($sEnd -gt $sStart -and $Bytes[$sEnd - 1] -eq 10) { $sEnd-- }
        if ($sEnd -gt $sStart -and $Bytes[$sEnd - 1] -eq 13) { $sEnd-- }
        $sLen = $sEnd - $sStart
        if ($sLen -le 0 -or $sLen -gt 16777216) { continue }
        $slice = New-Object byte[] $sLen
        [System.Buffer]::BlockCopy($Bytes, $sStart, $slice, 0, $sLen)
        $decodedBytes = if ($dict -match '/FlateDecode\b|/Fl\b') { Invoke-ZlibInflate -Data $slice } else { $slice }
        if (-not $decodedBytes -or $decodedBytes.Length -eq 0) { continue }
        $streamTxt = $latin.GetString($decodedBytes)
        if ($streamTxt -match 'beginbfchar|beginbfrange') {
            $cm = Parse-PdfToUnicodeCMap -StreamText $streamTxt
            foreach ($ck in $cm.Keys) { if (-not $globalCMap.ContainsKey($ck)) { $globalCMap[$ck] = $cm[$ck] } }
        }
        if ($streamTxt -match '\bBT\b') { [void]$decodedStreams.Add($streamTxt) }
    }

    $pagesOut = New-Object System.Collections.ArrayList
    $pageIdx = 0
    foreach ($streamTxt in $decodedStreams) {
        $extracted = Extract-PdfContentStreamText -Content $streamTxt -CMap $globalCMap
        if ($extracted -and $extracted.Length -ge 2) {
            $pageIdx++
            [void]$pagesOut.Add("--- Page $pageIdx ---`n$extracted")
        }
    }

    $fullText = ($pagesOut.ToArray() -join "`n`n").Trim()
    if ($fullText.Length -gt 300000) { $fullText = $fullText.Substring(0, 300000) + "`n...[Truncated at 300K chars]..." }
    $badCtrlCount = ([regex]::Matches($fullText, '[\x00-\x08\x0B\x0C\x0E-\x1F\uFFFD]')).Count
    $garbledWarn = ($fullText.Length -ge 40 -and ($badCtrlCount / [Math]::Max(1, $fullText.Length)) -gt 0.08)
    $errHint = ""
    if ($fullText.Length -lt 20) {
        $errHint = "No selectable text found. This PDF may be scanned/image-only (try attaching screenshots or using OCR)."
    } elseif ($garbledWarn) {
        $errHint = "Some font encodings look garbled. Installing 'pypdf' (pip install pypdf) enables higher-accuracy PDF parsing."
    }
    return @{
        ok = $true
        text = $fullText
        pages = [Math]::Max(1, $pageIdx)
        chars = $fullText.Length
        format = "pdf"
        scannedWarning = ($fullText.Length -lt 20)
        garbledWarning = $garbledWarn
        error = $errHint
    }
}

function global:Extract-DocxText {
    param([byte[]]$Bytes)
    $ms = [System.IO.MemoryStream]::new($Bytes)
    $zip = $null
    try {
        $zip = New-Object System.IO.Compression.ZipArchive($ms, [System.IO.Compression.ZipArchiveMode]::Read)
        $docEntry = $zip.GetEntry("word/document.xml")
        if (-not $docEntry) {
            return @{ ok = $false; text = ""; pages = 0; chars = 0; format = "docx"; scannedWarning = $false; error = "Invalid DOCX (missing word/document.xml)." }
        }
        $sr = New-Object System.IO.StreamReader($docEntry.Open(), [System.Text.Encoding]::UTF8)
        $xmlText = $sr.ReadToEnd(); $sr.Close()
        $xml = New-Object System.Xml.XmlDocument
        $xml.XmlResolver = $null
        $xml.LoadXml($xmlText)
        $ns = New-Object System.Xml.XmlNamespaceManager($xml.NameTable)
        $ns.AddNamespace("w", "http://schemas.openxmlformats.org/wordprocessingml/2006/main")

        $sb = New-Object System.Text.StringBuilder
        $pIdx = 0; $pageNum = 1
        [void]$sb.AppendLine("--- Page $pageNum ---")
        foreach ($pNode in $xml.SelectNodes("//w:body//w:p", $ns)) {
            $pSb = New-Object System.Text.StringBuilder
            foreach ($n in $pNode.SelectNodes(".//w:t | .//w:tab | .//w:br", $ns)) {
                if ($n.LocalName -eq "t") { [void]$pSb.Append($n.InnerText) }
                elseif ($n.LocalName -eq "tab") { [void]$pSb.Append("`t") }
                elseif ($n.LocalName -eq "br") {
                    $bt = $n.GetAttribute("type", "http://schemas.openxmlformats.org/wordprocessingml/2006/main")
                    if ($bt -eq "page") {
                        $pageNum++
                        [void]$pSb.Append("`n--- Page $pageNum ---`n")
                    } else { [void]$pSb.Append("`n") }
                }
            }
            $line = $pSb.ToString().TrimEnd()
            if ($line) { [void]$sb.AppendLine($line); $pIdx++ }
        }
        $out = $sb.ToString().Trim()
        if ($out.Length -gt 300000) { $out = $out.Substring(0, 300000) + "`n...[Truncated at 300K chars]..." }
        return @{ ok = $true; text = $out; pages = $pageNum; chars = $out.Length; format = "docx"; scannedWarning = ($out.Length -lt 5); error = "" }
    } catch {
        return @{ ok = $false; text = ""; pages = 0; chars = 0; format = "docx"; scannedWarning = $false; error = "DOCX parse error: $($_.Exception.Message)" }
    } finally {
        if ($zip) { try { $zip.Dispose() } catch {} }
        $ms.Dispose()
    }
}

function global:Extract-XlsxText {
    param([byte[]]$Bytes)
    $ms = [System.IO.MemoryStream]::new($Bytes)
    $zip = $null
    try {
        $zip = New-Object System.IO.Compression.ZipArchive($ms, [System.IO.Compression.ZipArchiveMode]::Read)
        $shared = New-Object System.Collections.Generic.List[string]
        $ssEntry = $zip.GetEntry("xl/sharedStrings.xml")
        if ($ssEntry) {
            $sr = New-Object System.IO.StreamReader($ssEntry.Open(), [System.Text.Encoding]::UTF8)
            $ssXml = New-Object System.Xml.XmlDocument; $ssXml.XmlResolver = $null; $ssXml.LoadXml($sr.ReadToEnd()); $sr.Close()
            $nsS = New-Object System.Xml.XmlNamespaceManager($ssXml.NameTable)
            $nsS.AddNamespace("s", "http://schemas.openxmlformats.org/spreadsheetml/2006/main")
            foreach ($si in $ssXml.SelectNodes("//s:si", $nsS)) {
                $tParts = @($si.SelectNodes(".//s:t", $nsS) | ForEach-Object { $_.InnerText })
                $shared.Add(($tParts -join ""))
            }
        }
        $sheetEntries = @($zip.Entries | Where-Object { $_.FullName -match '^xl/worksheets/sheet(\d+)\.xml$' } | Sort-Object {
            if ($_.FullName -match 'sheet(\d+)\.xml$') { [int]$Matches[1] } else { 999 }
        })
        if ($sheetEntries.Count -eq 0) {
            return @{ ok = $false; text = ""; pages = 0; chars = 0; format = "xlsx"; scannedWarning = $false; error = "Invalid XLSX (no worksheets found)." }
        }
        $sb = New-Object System.Text.StringBuilder
        $sIdx = 0; $totalRows = 0
        foreach ($se in $sheetEntries) {
            $sIdx++
            [void]$sb.AppendLine("--- Sheet $sIdx ---")
            $sr = New-Object System.IO.StreamReader($se.Open(), [System.Text.Encoding]::UTF8)
            $xDoc = New-Object System.Xml.XmlDocument; $xDoc.XmlResolver = $null; $xDoc.LoadXml($sr.ReadToEnd()); $sr.Close()
            $nsX = New-Object System.Xml.XmlNamespaceManager($xDoc.NameTable)
            $nsX.AddNamespace("s", "http://schemas.openxmlformats.org/spreadsheetml/2006/main")
            foreach ($row in $xDoc.SelectNodes("//s:sheetData/s:row", $nsX)) {
                $totalRows++
                if ($totalRows -gt 5000 -or $sb.Length -gt 290000) { [void]$sb.AppendLine("...[Truncated]..."); break }
                $vals = New-Object System.Collections.Generic.List[string]
                foreach ($c in $row.SelectNodes("s:c", $nsX)) {
                    $cType = $c.GetAttribute("t")
                    $vNode = $c.SelectSingleNode("s:v", $nsX)
                    $isNode = $c.SelectSingleNode("s:is/s:t", $nsX)
                    $cv = ""
                    if ($cType -eq "s" -and $vNode) {
                        $siIdx = 0
                        if ([int]::TryParse($vNode.InnerText, [ref]$siIdx) -and $siIdx -ge 0 -and $siIdx -lt $shared.Count) { $cv = $shared[$siIdx] }
                    } elseif ($cType -eq "inlineStr" -and $isNode) {
                        $cv = $isNode.InnerText
                    } elseif ($vNode) {
                        $cv = $vNode.InnerText
                    }
                    $vals.Add($cv)
                }
                if ($vals.Count -gt 0) {
                    $line = ($vals.ToArray() -join "`t").TrimEnd("`t")
                    if ($line) { [void]$sb.AppendLine($line) }
                }
            }
            [void]$sb.AppendLine()
        }
        $out = $sb.ToString().Trim()
        return @{ ok = $true; text = $out; pages = $sIdx; chars = $out.Length; format = "xlsx"; scannedWarning = ($out.Length -lt 5); error = "" }
    } catch {
        return @{ ok = $false; text = ""; pages = 0; chars = 0; format = "xlsx"; scannedWarning = $false; error = "XLSX parse error: $($_.Exception.Message)" }
    } finally {
        if ($zip) { try { $zip.Dispose() } catch {} }
        $ms.Dispose()
    }
}

function global:Extract-PptxText {
    param([byte[]]$Bytes)
    $ms = [System.IO.MemoryStream]::new($Bytes)
    $zip = $null
    try {
        $zip = New-Object System.IO.Compression.ZipArchive($ms, [System.IO.Compression.ZipArchiveMode]::Read)
        $slideEntries = @($zip.Entries | Where-Object { $_.FullName -match '^ppt/slides/slide(\d+)\.xml$' } | Sort-Object {
            if ($_.FullName -match 'slide(\d+)\.xml$') { [int]$Matches[1] } else { 999 }
        })
        if ($slideEntries.Count -eq 0) {
            return @{ ok = $false; text = ""; pages = 0; chars = 0; format = "pptx"; scannedWarning = $false; error = "Invalid PPTX (no slides found)." }
        }
        $sb = New-Object System.Text.StringBuilder
        $sIdx = 0
        foreach ($se in $slideEntries) {
            $sIdx++
            [void]$sb.AppendLine("--- Slide $sIdx ---")
            $sr = New-Object System.IO.StreamReader($se.Open(), [System.Text.Encoding]::UTF8)
            $pXml = New-Object System.Xml.XmlDocument; $pXml.XmlResolver = $null; $pXml.LoadXml($sr.ReadToEnd()); $sr.Close()
            $nsA = New-Object System.Xml.XmlNamespaceManager($pXml.NameTable)
            $nsA.AddNamespace("a", "http://schemas.openxmlformats.org/drawingml/2006/main")
            foreach ($pNode in $pXml.SelectNodes("//a:p", $nsA)) {
                $txtParts = @($pNode.SelectNodes(".//a:t", $nsA) | ForEach-Object { $_.InnerText })
                $ln = ($txtParts -join "").Trim()
                if ($ln) { [void]$sb.AppendLine($ln) }
            }
            [void]$sb.AppendLine()
        }
        $out = $sb.ToString().Trim()
        if ($out.Length -gt 300000) { $out = $out.Substring(0, 300000) + "`n...[Truncated at 300K chars]..." }
        return @{ ok = $true; text = $out; pages = $sIdx; chars = $out.Length; format = "pptx"; scannedWarning = ($out.Length -lt 5); error = "" }
    } catch {
        return @{ ok = $false; text = ""; pages = 0; chars = 0; format = "pptx"; scannedWarning = $false; error = "PPTX parse error: $($_.Exception.Message)" }
    } finally {
        if ($zip) { try { $zip.Dispose() } catch {} }
        $ms.Dispose()
    }
}

function global:Extract-DocumentText {
    param([string]$FileName, [byte[]]$Bytes)
    $ext = [System.IO.Path]::GetExtension([string]$FileName).ToLowerInvariant()
    switch ($ext) {
        ".docx" { return Extract-DocxText -Bytes $Bytes }
        ".xlsx" { return Extract-XlsxText -Bytes $Bytes }
        ".pptx" { return Extract-PptxText -Bytes $Bytes }
        ".pdf"  {
            $pdfRes = Extract-PdfText -Bytes $Bytes
            if ((($pdfRes.scannedWarning -or $pdfRes.garbledWarning) -or ($pdfRes.chars -lt 40)) -and (Get-Command Invoke-WinOcrPdfBytes -ErrorAction SilentlyContinue)) {
                $ocrRes = Invoke-WinOcrPdfBytes -Bytes $Bytes -MaxPages 20
                if ($ocrRes.ok -and $ocrRes.chars -gt [Math]::Max(20, [int]$pdfRes.chars)) {
                    return @{ ok = $true; text = [string]$ocrRes.text; pages = [int]$ocrRes.pages; chars = [int]$ocrRes.chars; format = "pdf"; scannedWarning = $false; garbledWarning = $false; ocrUsed = $true; ocrLang = [string]$ocrRes.lang; error = "" }
                }
            }
            return $pdfRes
        }
        default {
            try {
                $txt = ([System.Text.Encoding]::UTF8.GetString($Bytes) -replace "^\uFEFF", "").Trim()
                if ($txt.Length -gt 300000) { $txt = $txt.Substring(0, 300000) + "`n...[Truncated at 300K chars]..." }
                return @{ ok = $true; text = $txt; pages = 1; chars = $txt.Length; format = $ext.TrimStart('.'); scannedWarning = $false; error = "" }
            } catch {
                return @{ ok = $false; text = ""; pages = 0; chars = 0; format = $ext.TrimStart('.'); scannedWarning = $false; error = $_.Exception.Message }
            }
        }
    }
}

# ==============================================================================
# NAMED WORKSPACES (KNOWLEDGE BASES) WITH PAGE/SECTION CITATIONS
# ==============================================================================
function global:Get-WorkspacesMetaPath {
    param($State)
    if (-not $State -or -not $State.WorkspacesDir) { return "" }
    return Join-Path $State.WorkspacesDir "workspaces.json"
}

function global:Get-SafeWorkspaceId {
    param([string]$WorkspaceId)
    $clean = ([string]$WorkspaceId -replace '[^a-zA-Z0-9_-]', '').Trim()
    if (-not $clean) { return "" }
    if ($clean.Length -gt 48) { $clean = $clean.Substring(0, 48) }
    return $clean.ToLowerInvariant()
}

function global:Get-WorkspacesRawLocked {
    param($State)
    $metaPath = Get-WorkspacesMetaPath -State $State
    if (-not $metaPath -or -not (Test-Path -LiteralPath $metaPath)) { return @() }
    try {
        $raw = ([System.IO.File]::ReadAllText($metaPath, [System.Text.Encoding]::UTF8) -replace "^\uFEFF", "").Trim()
        if (-not $raw -or -not $raw.StartsWith("[")) { return @() }
        $parsed = ConvertFrom-JsonLarge -JsonText $raw
        $out = New-Object System.Collections.ArrayList
        foreach ($item in @($parsed)) {
            if ($item -is [System.Collections.IDictionary]) {
                [void]$out.Add($item)
            } elseif ($item -is [System.Collections.IEnumerable] -and -not ($item -is [string])) {
                foreach ($sub in $item) {
                    if ($sub -is [System.Collections.IDictionary]) { [void]$out.Add($sub) }
                }
            }
        }
        return @($out.ToArray())
    } catch { return @() }
}

function global:Save-WorkspacesRawLocked {
    param($State, [array]$Arr)
    $metaPath = Get-WorkspacesMetaPath -State $State
    if (-not (Test-Path -LiteralPath $State.WorkspacesDir)) {
        New-Item -ItemType Directory -Path $State.WorkspacesDir -Force | Out-Null
    }
    $json = if (-not $Arr -or $Arr.Count -eq 0) { "[]" } else { ConvertTo-JsonLarge -InputObject @($Arr) }
    $tmp = "$metaPath.tmp.$([System.Threading.Thread]::CurrentThread.ManagedThreadId)"
    [System.IO.File]::WriteAllText($tmp, $json, (New-Object System.Text.UTF8Encoding($false)))
    Move-Item -Path $tmp -Destination $metaPath -Force
}

function global:Test-CanAccessWorkspace {
    param($Workspace, [string]$UserId = "", [string]$Role = "admin", [array]$AllowedWorkspaces = @())
    if (-not $Workspace) { return $false }
    if ($Role -eq "admin") { return $true }
    if ([bool]$Workspace["shared"]) { return $true }
    if ($UserId -and [string]$Workspace["ownerId"] -eq $UserId) { return $true }
    $wid = [string]$Workspace["id"]
    if ($AllowedWorkspaces -and (@($AllowedWorkspaces) -contains $wid -or @($AllowedWorkspaces) -contains "*")) { return $true }
    return $false
}

function global:Get-WorkspacesList {
    param($State, [string]$UserId = "", [string]$Role = "admin", [array]$AllowedWorkspaces = @())
    $lk = if ($State.WorkspacesLock) { $State.WorkspacesLock } else { $State.SettingsLock }
    [System.Threading.Monitor]::Enter($lk)
    try {
        $all = @(Get-WorkspacesRawLocked -State $State)
        $out = New-Object System.Collections.ArrayList
        foreach ($ws in $all) {
            if (Test-CanAccessWorkspace -Workspace $ws -UserId $UserId -Role $Role -AllowedWorkspaces $AllowedWorkspaces) {
                $docsArr = @($ws["docs"] | Where-Object { $_ -is [System.Collections.IDictionary] })
                $chunksCount = 0
                foreach ($d in $docsArr) { try { $chunksCount += [int]$d["chunks"] } catch {} }
                [void]$out.Add(@{
                    id = [string]$ws["id"]
                    name = [string]$ws["name"]
                    description = [string]$ws["description"]
                    shared = [bool]$ws["shared"]
                    ownerId = [string]$ws["ownerId"]
                    createdUtc = [string]$ws["createdUtc"]
                    docCount = $docsArr.Count
                    chunkCount = $chunksCount
                    docs = $docsArr
                })
            }
        }
        return @($out.ToArray())
    } finally {
        [System.Threading.Monitor]::Exit($lk)
    }
}

function global:Save-Workspace {
    param($State, $WorkspaceObj, [string]$OwnerId = "")
    $name = if ($WorkspaceObj["name"]) { ([string]$WorkspaceObj["name"]).Trim() } else { "" }
    if (-not $name) { return @{ ok = $false; error = "Workspace name is required." } }
    if ($name.Length -gt 64) { $name = $name.Substring(0, 64) }
    $desc = if ($WorkspaceObj["description"]) { ([string]$WorkspaceObj["description"]).Trim() } else { "" }
    if ($desc.Length -gt 240) { $desc = $desc.Substring(0, 240) }
    $shared = if ($WorkspaceObj.ContainsKey("shared")) { [bool]$WorkspaceObj["shared"] } else { $true }
    $inId = Get-SafeWorkspaceId -WorkspaceId ([string]$WorkspaceObj["id"])

    $lk = if ($State.WorkspacesLock) { $State.WorkspacesLock } else { $State.SettingsLock }
    [System.Threading.Monitor]::Enter($lk)
    try {
        $all = New-Object System.Collections.ArrayList
        $existing = $null
        foreach ($ws in @(Get-WorkspacesRawLocked -State $State)) {
            if ($inId -and [string]$ws["id"] -eq $inId) { $existing = $ws }
            else { [void]$all.Add($ws) }
        }
        $finalId = if ($existing) { [string]$existing["id"] } elseif ($inId) { $inId } else { "ws_" + [guid]::NewGuid().ToString("N").Substring(0, 10) }
        $docsArr = if ($existing -and $existing["docs"]) { @($existing["docs"]) } else { [object[]]@() }
        $wsRec = @{
            id = $finalId
            name = $name
            description = $desc
            shared = $shared
            ownerId = if ($existing -and $existing["ownerId"]) { [string]$existing["ownerId"] } else { $OwnerId }
            createdUtc = if ($existing -and $existing["createdUtc"]) { [string]$existing["createdUtc"] } else { [DateTime]::UtcNow.ToString("o") }
            docs = $docsArr
        }
        [void]$all.Add($wsRec)
        $wsDir = Join-Path $State.WorkspacesDir $finalId
        if (-not (Test-Path -LiteralPath $wsDir)) { New-Item -ItemType Directory -Path $wsDir -Force | Out-Null }
        Save-WorkspacesRawLocked -State $State -Arr @($all.ToArray())
        return @{ ok = $true; workspace = $wsRec }
    } finally {
        [System.Threading.Monitor]::Exit($lk)
    }
}

function global:Remove-Workspace {
    param($State, [string]$WorkspaceId)
    $sid = Get-SafeWorkspaceId -WorkspaceId $WorkspaceId
    if (-not $sid) { return @{ ok = $false; error = "Invalid workspace id." } }
    $lk = if ($State.WorkspacesLock) { $State.WorkspacesLock } else { $State.SettingsLock }
    [System.Threading.Monitor]::Enter($lk)
    try {
        $all = @(Get-WorkspacesRawLocked -State $State | Where-Object { [string]$_["id"] -ne $sid })
        Save-WorkspacesRawLocked -State $State -Arr $all
        $wsDir = Join-Path $State.WorkspacesDir $sid
        if (Test-Path -LiteralPath $wsDir) { Remove-Item -LiteralPath $wsDir -Recurse -Force -ErrorAction SilentlyContinue }
        return @{ ok = $true }
    } finally {
        [System.Threading.Monitor]::Exit($lk)
    }
}

function global:Split-DocumentIntoCitedChunks {
    param([string]$Text, [string]$DocId, [string]$DocName, [int]$ChunkChars = 900)
    $chunks = New-Object System.Collections.ArrayList
    if (-not $Text) { return @() }
    $lines = $Text -split "\r?\n"
    $curPageLabel = "p. 1"
    $buf = New-Object System.Text.StringBuilder
    $lineStart = 1; $lineNum = 0
    $isSectioned = ($Text -match '(?m)^---\s+(Page|Slide|Sheet)\s+\d+\s+---$')

    $flushBuf = {
        param($endLn)
        $t = $buf.ToString().Trim()
        if ($t.Length -ge 16) {
            $lbl = if ($isSectioned) { $curPageLabel } else { "L$lineStart-$endLn" }
            [void]$chunks.Add(@{ docId = $DocId; docName = $DocName; pageLabel = $lbl; text = $t })
        }
        [void]$buf.Clear()
    }

    foreach ($ln in $lines) {
        $lineNum++
        if ($ln -match '^---\s+(Page|Slide|Sheet)\s+(\d+)\s+---$') {
            & $flushBuf ($lineNum - 1)
            $kind = $Matches[1]; $num = $Matches[2]
            $curPageLabel = if ($kind -eq "Page") { "p. $num" } else { "$kind $num" }
            $lineStart = $lineNum + 1
            continue
        }
        if (($buf.Length + $ln.Length + 1) -gt $ChunkChars -and $buf.Length -gt 80) {
            & $flushBuf ($lineNum - 1)
            $lineStart = $lineNum
        }
        [void]$buf.AppendLine($ln)
    }
    & $flushBuf $lineNum
    return @($chunks.ToArray())
}

function global:Add-WorkspaceDocument {
    param($State, [string]$WorkspaceId, [string]$FileName, [byte[]]$Bytes, [bool]$Force = $false, [string]$SourceUrl = "")
    $sid = Get-SafeWorkspaceId -WorkspaceId $WorkspaceId
    if (-not $sid) { return @{ ok = $false; error = "Invalid workspace id." } }
    if (-not $Bytes -or $Bytes.Length -eq 0) { return @{ ok = $false; error = "Empty file." } }
    if ($Bytes.Length -gt 15728640) { return @{ ok = $false; error = "File exceeds 15 MB limit." } }

    $safeName = [System.IO.Path]::GetFileName([string]$FileName)
    if (-not $safeName) { $safeName = "document.txt" }
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try { $fileHash = ([System.BitConverter]::ToString($sha.ComputeHash($Bytes))).Replace("-", "").ToLowerInvariant().Substring(0, 16) } finally { $sha.Dispose() }

    # Duplicate check before expensive extraction/embedding
    if (-not $Force) {
        $lkDup = if ($State.WorkspacesLock) { $State.WorkspacesLock } else { $State.SettingsLock }
        [System.Threading.Monitor]::Enter($lkDup)
        try {
            $allPre = @(Get-WorkspacesRawLocked -State $State)
            $tPre = $null
            foreach ($wc in $allPre) { if ($wc -is [System.Collections.IDictionary] -and [string]$wc["id"] -eq $sid) { $tPre = $wc; break } }
            if ($tPre) {
                foreach ($dm in @($tPre["docs"])) {
                    if ($dm -is [System.Collections.IDictionary] -and ($dm["hash"] -eq $fileHash -or ([string]$dm["name"] -ieq $safeName -and (-not $dm["hash"])))) {
                        return @{ ok = $false; duplicate = $true; error = "Document '$safeName' is already in this workspace." }
                    }
                }
            }
        } finally { [System.Threading.Monitor]::Exit($lkDup) }
    }

    $extRes = Extract-DocumentText -FileName $safeName -Bytes $Bytes
    if (-not $extRes.ok) { return @{ ok = $false; error = [string]$extRes.error } }
    if ($extRes.scannedWarning -and [string]::IsNullOrWhiteSpace($extRes.text)) {
        return @{ ok = $false; scannedWarning = $true; error = [string]$extRes.error }
    }

    $docId = "doc_" + [guid]::NewGuid().ToString("N").Substring(0, 10)
    $newChunks = @(Split-DocumentIntoCitedChunks -Text ([string]$extRes.text) -DocId $docId -DocName $safeName -ChunkChars 900)
    if ($newChunks.Count -gt 600) { $newChunks = @($newChunks | Select-Object -First 600) }

    # Optional Ollama embeddings (falls back cleanly to BM25 lexical scoring if no embed model installed)
    $embedModel = if (Get-Command Get-OllamaEmbeddingModel -ErrorAction SilentlyContinue) { Get-OllamaEmbeddingModel -State $State } else { "" }
    $usedMode = "lexical"
    if ($embedModel -and $newChunks.Count -gt 0 -and (Get-Command Invoke-OllamaEmbedBatch -ErrorAction SilentlyContinue)) {
        $embedOk = $true
        for ($bi = 0; $bi -lt $newChunks.Count; $bi += 24) {
            $take = [Math]::Min(24, $newChunks.Count - $bi)
            $batch = @(); for ($k = 0; $k -lt $take; $k++) { $batch += "$safeName ($($newChunks[$bi + $k].pageLabel))`n$($newChunks[$bi + $k].text)" }
            $vecs = Invoke-OllamaEmbedBatch -ModelName $embedModel -Inputs $batch -TimeoutMs 25000 -State $State
            if (-not $vecs -or $vecs.Count -ne $take) { $embedOk = $false; break }
            for ($k = 0; $k -lt $take; $k++) {
                $newChunks[$bi + $k]["vec"] = @($vecs[$k] | ForEach-Object { [Math]::Round([double]$_, 5) })
            }
        }
        if ($embedOk) { $usedMode = "hybrid" }
    }

    $lk = if ($State.WorkspacesLock) { $State.WorkspacesLock } else { $State.SettingsLock }
    [System.Threading.Monitor]::Enter($lk)
    try {
        $all = @(Get-WorkspacesRawLocked -State $State)
        $target = $null
        foreach ($wsCand in $all) { if ($wsCand -is [System.Collections.IDictionary] -and [string]$wsCand["id"] -eq $sid) { $target = $wsCand; break } }
        if (-not $target) { return @{ ok = $false; error = "Workspace not found." } }

        $wsDir = Join-Path $State.WorkspacesDir $sid
        if (-not (Test-Path -LiteralPath $wsDir)) { New-Item -ItemType Directory -Path $wsDir -Force | Out-Null }
        $idxFile = Join-Path $wsDir "index.json"
        $existingChunks = New-Object System.Collections.ArrayList
        if (Test-Path -LiteralPath $idxFile) {
            try {
                $old = ConvertFrom-JsonLarge -JsonText ([System.IO.File]::ReadAllText($idxFile, [System.Text.Encoding]::UTF8))
                foreach ($oc in @($old["chunks"])) { [void]$existingChunks.Add($oc) }
            } catch {}
        }
        foreach ($nc in $newChunks) { [void]$existingChunks.Add($nc) }
        $docIdx = @{ id = $sid; mode = $usedMode; embedModel = $(if ($usedMode -eq "hybrid") { $embedModel } else { "" }); updatedUtc = [DateTime]::UtcNow.ToString("o"); chunks = @($existingChunks.ToArray()) }
        $tmpI = "$idxFile.tmp.$([guid]::NewGuid().ToString('N').Substring(0,6))"
        [System.IO.File]::WriteAllText($tmpI, (ConvertTo-JsonLarge -InputObject $docIdx), (New-Object System.Text.UTF8Encoding($false)))
        Move-Item -Path $tmpI -Destination $idxFile -Force

        $docMeta = @{
            id = $docId; name = $safeName; format = [string]$extRes.format; hash = $fileHash
            pages = [int]$extRes.pages; chars = [int]$extRes.chars; chunks = $newChunks.Count
            scannedWarning = [bool]$extRes.scannedWarning; garbledWarning = [bool]$extRes.garbledWarning
            ocrUsed = [bool]$extRes.ocrUsed; ocrLang = [string]$extRes.ocrLang; url = [string]$SourceUrl
            mode = $usedMode; addedUtc = [DateTime]::UtcNow.ToString("o")
        }
        $docsList = New-Object System.Collections.ArrayList
        foreach ($dm in @($target["docs"])) { if ($dm -is [System.Collections.IDictionary]) { [void]$docsList.Add($dm) } }
        [void]$docsList.Add($docMeta)
        $target["docs"] = @($docsList.ToArray())
        Save-WorkspacesRawLocked -State $State -Arr $all

        return @{ ok = $true; doc = $docMeta; scannedWarning = [bool]$extRes.scannedWarning; garbledWarning = [bool]$extRes.garbledWarning; warning = [string]$extRes.error; mode = $usedMode }
    } finally {
        [System.Threading.Monitor]::Exit($lk)
    }
}

function global:Invoke-ReindexWorkspace {
    param($State, [string]$WorkspaceId)
    $sid = Get-SafeWorkspaceId -WorkspaceId $WorkspaceId
    if (-not $sid) { return @{ ok = $false; error = "Invalid workspace id." } }
    $embedModel = if (Get-Command Get-OllamaEmbeddingModel -ErrorAction SilentlyContinue) { Get-OllamaEmbeddingModel -State $State } else { "" }
    $lk = if ($State.WorkspacesLock) { $State.WorkspacesLock } else { $State.SettingsLock }
    [System.Threading.Monitor]::Enter($lk)
    try {
        $all = @(Get-WorkspacesRawLocked -State $State)
        $target = $null
        foreach ($wsCand in $all) { if ($wsCand -is [System.Collections.IDictionary] -and [string]$wsCand["id"] -eq $sid) { $target = $wsCand; break } }
        if (-not $target) { return @{ ok = $false; error = "Workspace not found." } }
        $idxFile = Join-Path (Join-Path $State.WorkspacesDir $sid) "index.json"
        if (-not (Test-Path -LiteralPath $idxFile)) { return @{ ok = $true; mode = "empty"; chunks = 0; embedModel = $embedModel } }
        $old = ConvertFrom-JsonLarge -JsonText ([System.IO.File]::ReadAllText($idxFile, [System.Text.Encoding]::UTF8))
        $chunks = @($old["chunks"] | Where-Object { $_ -is [System.Collections.IDictionary] })
        $usedMode = "lexical"
        if ($embedModel -and $chunks.Count -gt 0 -and (Get-Command Invoke-OllamaEmbedBatch -ErrorAction SilentlyContinue)) {
            $embedOk = $true
            for ($bi = 0; $bi -lt $chunks.Count; $bi += 24) {
                $take = [Math]::Min(24, $chunks.Count - $bi)
                $batch = @(); for ($k = 0; $k -lt $take; $k++) { $batch += "$($chunks[$bi + $k]["docName"]) ($($chunks[$bi + $k]["pageLabel"]))`n$($chunks[$bi + $k]["text"])" }
                $vecs = Invoke-OllamaEmbedBatch -ModelName $embedModel -Inputs $batch -TimeoutMs 25000 -State $State
                if (-not $vecs -or $vecs.Count -ne $take) { $embedOk = $false; break }
                for ($k = 0; $k -lt $take; $k++) {
                    $chunks[$bi + $k]["vec"] = @($vecs[$k] | ForEach-Object { [Math]::Round([double]$_, 5) })
                }
            }
            if ($embedOk) { $usedMode = "hybrid" }
        }
        $old["mode"] = $usedMode
        $old["embedModel"] = $(if ($usedMode -eq "hybrid") { $embedModel } else { "" })
        $old["updatedUtc"] = [DateTime]::UtcNow.ToString("o")
        $old["chunks"] = $chunks
        $tmpI = "$idxFile.tmp.$([guid]::NewGuid().ToString('N').Substring(0,6))"
        [System.IO.File]::WriteAllText($tmpI, (ConvertTo-JsonLarge -InputObject $old), (New-Object System.Text.UTF8Encoding($false)))
        Move-Item -Path $tmpI -Destination $idxFile -Force
        foreach ($dm in @($target["docs"])) { if ($dm -is [System.Collections.IDictionary]) { $dm["mode"] = $usedMode } }
        Save-WorkspacesRawLocked -State $State -Arr $all
        return @{ ok = $true; mode = $usedMode; chunks = $chunks.Count; embedModel = $(if ($usedMode -eq "hybrid") { $embedModel } else { "" }) }
    } finally { [System.Threading.Monitor]::Exit($lk) }
}

function global:Remove-WorkspaceDocument {
    param($State, [string]$WorkspaceId, [string]$DocId)
    $sid = Get-SafeWorkspaceId -WorkspaceId $WorkspaceId
    if (-not $sid -or -not $DocId) { return @{ ok = $false; error = "Missing workspaceId or docId." } }
    $lk = if ($State.WorkspacesLock) { $State.WorkspacesLock } else { $State.SettingsLock }
    [System.Threading.Monitor]::Enter($lk)
    try {
        $all = @(Get-WorkspacesRawLocked -State $State)
        $target = $null
        foreach ($wsCand in $all) { if ($wsCand -is [System.Collections.IDictionary] -and [string]$wsCand["id"] -eq $sid) { $target = $wsCand; break } }
        if (-not $target) { return @{ ok = $false; error = "Workspace not found." } }
        $target["docs"] = @($target["docs"] | Where-Object { $_ -is [System.Collections.IDictionary] -and [string]$_["id"] -ne $DocId })
        Save-WorkspacesRawLocked -State $State -Arr $all

        $idxFile = Join-Path (Join-Path $State.WorkspacesDir $sid) "index.json"
        if (Test-Path -LiteralPath $idxFile) {
            try {
                $old = ConvertFrom-JsonLarge -JsonText ([System.IO.File]::ReadAllText($idxFile, [System.Text.Encoding]::UTF8))
                $kept = @($old["chunks"] | Where-Object { $_ -is [System.Collections.IDictionary] -and [string]$_["docId"] -ne $DocId })
                $old["chunks"] = $kept
                $tmpI = "$idxFile.tmp.$([guid]::NewGuid().ToString('N').Substring(0,6))"
                [System.IO.File]::WriteAllText($tmpI, (ConvertTo-JsonLarge -InputObject $old), (New-Object System.Text.UTF8Encoding($false)))
                Move-Item -Path $tmpI -Destination $idxFile -Force
            } catch {}
        }
        return @{ ok = $true }
    } finally {
        [System.Threading.Monitor]::Exit($lk)
    }
}

function global:Search-WorkspaceChunks {
    param($State, [string]$WorkspaceId, [string]$Query, [int]$TopK = 5)
    $sid = Get-SafeWorkspaceId -WorkspaceId $WorkspaceId
    if (-not $sid -or [string]::IsNullOrWhiteSpace($Query)) { return @{ ok = $true; chunks = @(); mode = "none" } }
    $idxFile = Join-Path (Join-Path $State.WorkspacesDir $sid) "index.json"
    if (-not (Test-Path -LiteralPath $idxFile)) { return @{ ok = $true; chunks = @(); mode = "none" } }

    $idxData = $null
    try { $idxData = ConvertFrom-JsonLarge -JsonText ([System.IO.File]::ReadAllText($idxFile, [System.Text.Encoding]::UTF8)) } catch { return @{ ok = $false; chunks = @(); error = "Index unreadable." } }
    $allChunks = @($idxData["chunks"] | Where-Object { $_ -is [System.Collections.IDictionary] })
    if ($allChunks.Count -eq 0) { return @{ ok = $true; chunks = @(); mode = "empty" } }

    $qVec = $null
    $em = [string]$idxData["embedModel"]
    $olDownNow = ($State -and $State.OllamaDownUntilUtc -and ([DateTime]::UtcNow -lt [DateTime]$State.OllamaDownUntilUtc))
    if ($em -and (-not $olDownNow) -and (Get-Command Invoke-OllamaEmbedBatch -ErrorAction SilentlyContinue)) {
        $vr = Invoke-OllamaEmbedBatch -ModelName $em -Inputs @($Query) -TimeoutMs 2500 -State $State
        if ($vr -and $vr.Count -eq 1) { $qVec = $vr[0] }
    }

    $qToks = @([regex]::Matches($Query.ToLowerInvariant(), '[a-z0-9_]{2,}') | ForEach-Object { $_.Value } | Select-Object -Unique)
    $scored = New-Object System.Collections.ArrayList
    foreach ($c in $allChunks) {
        $cTxt = ([string]$c["text"]).ToLowerInvariant()
        $dn = ([string]$c["docName"]).ToLowerInvariant()
        $lexScore = 0.0
        foreach ($tk in $qToks) {
            if ($cTxt.Contains($tk)) {
                $hits = ([regex]::Matches($cTxt, [regex]::Escape($tk))).Count
                $lexScore += (1.0 + [Math]::Log(1 + $hits))
            }
            if ($dn.Contains($tk)) { $lexScore += 0.6 }
        }
        if ($qToks.Count -gt 0 -and $cTxt.Contains($Query.ToLowerInvariant())) { $lexScore += 2.5 }

        $vecScore = 0.0
        if ($qVec -and $c["vec"] -and (Get-Command Get-RagVectorCosine -ErrorAction SilentlyContinue)) {
            $vecScore = Get-RagVectorCosine -A $qVec -B @($c["vec"])
        }
        $total = if ($qVec) { ($vecScore * 5.0) + ($lexScore * 0.65) } else { $lexScore }
        if ($total -gt 0.05) {
            [void]$scored.Add([PSCustomObject]@{ Score = $total; Chunk = $c })
        }
    }

    $top = @($scored | Sort-Object Score -Descending | Select-Object -First ([Math]::Max(1, [Math]::Min(10, $TopK))))
    $out = New-Object System.Collections.ArrayList
    $i = 0
    foreach ($row in $top) {
        $i++
        $cc = $row.Chunk
        [void]$out.Add(@{
            index = $i
            docId = [string]$cc["docId"]
            docName = [string]$cc["docName"]
            pageLabel = [string]$cc["pageLabel"]
            score = [Math]::Round([double]$row.Score, 3)
            text = [string]$cc["text"]
        })
    }
    return @{ ok = $true; mode = $(if ($qVec) { "hybrid" } else { "lexical" }); chunks = @($out.ToArray()) }
}
