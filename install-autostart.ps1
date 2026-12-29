param(
    [switch]$Uninstall
)

$startupDir = [Environment]::GetFolderPath("Startup")
$vbsPath = Join-Path $startupDir "Onyx-AI-Studio.vbs"

if ($Uninstall) {
    if (Test-Path $vbsPath) {
        Remove-Item -Path $vbsPath -Force
        Write-Host "Removed Onyx auto-start shortcut: $vbsPath"
    } else {
        Write-Host "Onyx auto-start shortcut was not installed."
    }
    exit 0
}

$launcher = Join-Path $PSScriptRoot "start-onyx.ps1"
if (-not (Test-Path $launcher)) {
    Write-Error "start-onyx.ps1 not found at $launcher"
    exit 1
}

$vbsContent = @"
Set WshShell = CreateObject("WScript.Shell")
WshShell.Run "powershell.exe -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File ""$launcher"" -NoBrowser", 0, False
"@

[System.IO.File]::WriteAllText($vbsPath, $vbsContent, (New-Object System.Text.UTF8Encoding($false)))
Write-Host "Installed silent Windows auto-start: $vbsPath"
Write-Host "To remove it later, run: .\install-autostart.ps1 -Uninstall"
