<#
.SYNOPSIS
    Restore engines/moss_sfx/main.py from the backups written by apply.ps1.

.DESCRIPTION
    Copies <file>.sfxfast.bak back over each patched file. If no backup exists
    the file is left alone and reported.

.PARAMETER InstallDir
    VoiceStudio installation root.

.PARAMETER KeepBackup
    Keep the .sfxfast.bak files after restoring instead of removing them.

.EXAMPLE
    .\revert.ps1
#>
[CmdletBinding()]
param(
    [string]$InstallDir = $(if ($env:VOICESTUDIO_HOME) { $env:VOICESTUDIO_HOME } else { "D:\Program Files\VoiceStudio" }),
    [switch]$KeepBackup
)

$ErrorActionPreference = "Stop"

if (-not (Test-Path $InstallDir)) {
    Write-Host "ERROR: install dir not found: $InstallDir" -ForegroundColor Red
    exit 1
}

Write-Host "Reverting SFX fast patch" -ForegroundColor Cyan
Write-Host "  install : $InstallDir"
Write-Host ""

$targets = @(
    @{ Label = "resources (source of truth)"; Path = Join-Path $InstallDir "resources\backend\engines\moss_sfx\main.py" },
    @{ Label = "project   (live copy)";        Path = Join-Path $InstallDir "project\backend\engines\moss_sfx\main.py" }
)

$restored = 0
foreach ($t in $targets) {
    $backup = "$($t.Path).sfxfast.bak"
    if (-not (Test-Path $backup)) {
        Write-Host "  [skip] $($t.Label): no backup" -ForegroundColor Yellow
        continue
    }
    Copy-Item -LiteralPath $backup -Destination $t.Path -Force
    $bytes = (Get-Item -LiteralPath $t.Path).Length
    $hash = (Get-FileHash -LiteralPath $t.Path -Algorithm SHA256).Hash.Substring(0, 16)
    Write-Host "  [done] $($t.Label): restored $bytes bytes, sha256 $hash" -ForegroundColor Green
    $restored++
    if (-not $KeepBackup) {
        Remove-Item -LiteralPath $backup -Force
    }
}

if ($restored -eq 0) {
    Write-Host "  nothing to restore." -ForegroundColor Yellow
}

Write-Host ""
Write-Host "Fully quit and relaunch VoiceStudio to take effect." -ForegroundColor Cyan
