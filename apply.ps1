<#
.SYNOPSIS
    Apply the SFX speed patch to a VoiceStudio installation.

.DESCRIPTION
    Patches both copies of engines/moss_sfx/main.py:

      resources\backend\...  the source of truth -- survives restarts
      project\backend\...    the live copy -- used by the running app

    Patching only project\ does NOT survive a restart: on launch the app's
    stageRuntimeSources() copies resources\backend over project\backend and
    silently reverts the edit. Both are patched for that reason.

    Originals are backed up to <file>.sfxfast.bak before being touched.
    Re-running is safe; an already-patched file is skipped.

.PARAMETER InstallDir
    VoiceStudio installation root. Defaults to "D:\Program Files\VoiceStudio"
    or the contents of $env:VOICESTUDIO_HOME.

.PARAMETER Force
    Re-apply even if the file already looks patched.

.EXAMPLE
    .\apply.ps1
.EXAMPLE
    .\apply.ps1 -InstallDir "C:\Program Files\VoiceStudio"
#>
[CmdletBinding()]
param(
    [string]$InstallDir = $(if ($env:VOICESTUDIO_HOME) { $env:VOICESTUDIO_HOME } else { "D:\Program Files\VoiceStudio" }),
    [switch]$Force
)

$ErrorActionPreference = "Stop"

$RepoRoot = Split-Path -Parent $MyInvocation.MyCommand.Path
$PatchFile = Join-Path $RepoRoot "patches\0001-sfx-bf16-and-vram-offload.patch"
$Marker = "_enable_vram_management"

function Fail($msg) {
    Write-Host "ERROR: $msg" -ForegroundColor Red
    exit 1
}

if (-not (Test-Path $PatchFile)) { Fail "patch not found: $PatchFile" }
if (-not (Test-Path $InstallDir)) { Fail "install dir not found: $InstallDir" }

Write-Host "VoiceStudio SFX fast patch" -ForegroundColor Cyan
Write-Host "  install : $InstallDir"
Write-Host "  patch   : $PatchFile"
Write-Host ""

$targets = @(
    @{ Label = "resources (source of truth)"; Path = Join-Path $InstallDir "resources\backend\engines\moss_sfx\main.py" },
    @{ Label = "project   (live copy)";        Path = Join-Path $InstallDir "project\backend\engines\moss_sfx\main.py" }
)

foreach ($t in $targets) {
    if (-not (Test-Path $t.Path)) {
        Write-Host "  [skip] $($t.Label): not found" -ForegroundColor Yellow
        Write-Host "         $($t.Path)"
        continue
    }

    $content = Get-Content -Raw -LiteralPath $t.Path
    if ($content.Contains($Marker) -and -not $Force) {
        Write-Host "  [ok]   $($t.Label): already patched" -ForegroundColor Green
        continue
    }

    $backup = "$($t.Path).sfxfast.bak"
    if (-not (Test-Path $backup)) {
        Copy-Item -LiteralPath $t.Path -Destination $backup -Force
        Write-Host "  [bak]  $($t.Label): saved -> $(Split-Path -Leaf $backup)"
    } else {
        Write-Host "  [bak]  $($t.Label): existing backup kept (will not be overwritten)"
    }

    # Apply with git if available -- it validates context before writing.
    $git = Get-Command git -ErrorAction SilentlyContinue
    $applied = $false
    if ($git) {
        $tmp = Join-Path ([System.IO.Path]::GetTempPath()) ("sfxfast-" + [guid]::NewGuid().ToString("N"))
        New-Item -ItemType Directory -Force -Path (Join-Path $tmp "backend\engines\moss_sfx") | Out-Null
        Copy-Item -LiteralPath $backup -Destination (Join-Path $tmp "backend\engines\moss_sfx\main.py") -Force
        & git -C $tmp apply --check $PatchFile 2>&1 | Out-Null
        if ($LASTEXITCODE -eq 0) {
            & git -C $tmp apply $PatchFile 2>&1 | Out-Null
            if ($LASTEXITCODE -eq 0) {
                Copy-Item -LiteralPath (Join-Path $tmp "backend\engines\moss_sfx\main.py") -Destination $t.Path -Force
                $applied = $true
            }
        } else {
            & git -C $tmp apply --check --ignore-whitespace $PatchFile 2>&1 | Out-Null
            if ($LASTEXITCODE -eq 0) {
                & git -C $tmp apply --ignore-whitespace $PatchFile 2>&1 | Out-Null
                Copy-Item -LiteralPath (Join-Path $tmp "backend\engines\moss_sfx\main.py") -Destination $t.Path -Force
                $applied = $true
                Write-Host "  [!!]   $($t.Label): applied with --ignore-whitespace" -ForegroundColor Yellow
            }
        }
        Remove-Item -Recurse -Force $tmp -ErrorAction SilentlyContinue
    }

    if (-not $applied) {
        Write-Host "  [FAIL] $($t.Label): patch did not apply" -ForegroundColor Red
        Write-Host "         restore from: $backup"
        Write-Host "         this build may differ from v0.5.8; see README > Compatibility"
        exit 1
    }

    $bytes = (Get-Item -LiteralPath $t.Path).Length
    $hash = (Get-FileHash -LiteralPath $t.Path -Algorithm SHA256).Hash.Substring(0, 16)
    Write-Host "  [done] $($t.Label): $bytes bytes, sha256 $hash" -ForegroundColor Green
}

Write-Host ""
Write-Host "Next: fully quit VoiceStudio and relaunch it." -ForegroundColor Cyan
Write-Host "The sidecar is a subprocess, so reloading the window is not enough."
Write-Host "Then run .\verify.ps1 to confirm."
