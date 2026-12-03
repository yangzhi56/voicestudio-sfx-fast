<#
.SYNOPSIS
    Check whether the SFX speed patch is applied and intact.

.DESCRIPTION
    Reports, per copy: whether the patch markers are present, the file size and
    SHA-256, and whether the resources/ and project/ copies still match each
    other. Also compares against the expected hashes for VoiceStudio 0.5.8.

    Read-only. Safe to run at any time, including while the app is running.

.PARAMETER InstallDir
    VoiceStudio installation root.

.EXAMPLE
    .\verify.ps1
#>
[CmdletBinding()]
param(
    [string]$InstallDir = $(if ($env:VOICESTUDIO_HOME) { $env:VOICESTUDIO_HOME } else { "D:\Program Files\VoiceStudio" })
)

$ErrorActionPreference = "Stop"

# Fingerprints recorded on VoiceStudio 0.5.8 / Windows.
$ExpectedPatchedBytes = 13352
$ExpectedPatchedHash  = "61E0DB94E4A795B9"
$ExpectedStockBytes   = 7956
$ExpectedStockHash    = "FAEC39902A7E0135"

if (-not (Test-Path $InstallDir)) {
    Write-Host "ERROR: install dir not found: $InstallDir" -ForegroundColor Red
    exit 1
}

Write-Host "VoiceStudio SFX patch status" -ForegroundColor Cyan
Write-Host "  install : $InstallDir"
Write-Host ""

$results = @()
foreach ($item in @(
    @{ Label = "resources"; Path = Join-Path $InstallDir "resources\backend\engines\moss_sfx\main.py" },
    @{ Label = "project";   Path = Join-Path $InstallDir "project\backend\engines\moss_sfx\main.py" }
)) {
    if (-not (Test-Path $item.Path)) {
        Write-Host ("  {0,-10} MISSING" -f $item.Label) -ForegroundColor Red
        $results += $null
        continue
    }

    $bytes = (Get-Item -LiteralPath $item.Path).Length
    $hash = (Get-FileHash -LiteralPath $item.Path -Algorithm SHA256).Hash.Substring(0, 16)
    $text = Get-Content -Raw -LiteralPath $item.Path

    $hasBf16   = $text.Contains("_downcast_weights")
    $hasOffload = $text.Contains("_enable_vram_management")
    $hasClamp  = $text.Contains("max_inference_seconds=")
    $hasProg   = $text.Contains("_denoise_progress_bar_cmd")
    $allPresent = $hasBf16 -and $hasOffload -and $hasClamp -and $hasProg

    if ($allPresent) {
        $state = "PATCHED"
        $color = "Green"
    } elseif ($bytes -eq $ExpectedStockBytes -and $hash -eq $ExpectedStockHash) {
        $state = "STOCK"
        $color = "Yellow"
    } else {
        $state = "UNKNOWN"
        $color = "Yellow"
    }

    Write-Host ("  {0,-10} {1}" -f $item.Label, $state) -ForegroundColor $color
    Write-Host ("             {0} bytes, sha256 {1}" -f $bytes, $hash)
    Write-Host ("             bf16={0}  offload={1}  clamp={2}  progress={3}" -f `
        $(if ($hasBf16) { "yes" } else { "no" }), `
        $(if ($hasOffload) { "yes" } else { "no" }), `
        $(if ($hasClamp) { "yes" } else { "no" }), `
        $(if ($hasProg) { "yes" } else { "no" }))

    if ($state -eq "PATCHED" -and ($bytes -ne $ExpectedPatchedBytes -or $hash -ne $ExpectedPatchedHash)) {
        Write-Host "             note: patched, but not the exact 0.5.8 result" -ForegroundColor Yellow
    }

    $results += [pscustomobject]@{ Label = $item.Label; Hash = $hash; State = $state }
}

Write-Host ""
if ($results.Count -eq 2 -and $results[0] -and $results[1]) {
    if ($results[0].Hash -eq $results[1].Hash) {
        Write-Host "  resources and project copies match." -ForegroundColor Green
    } else {
        Write-Host "  MISMATCH: resources and project copies differ." -ForegroundColor Yellow
        Write-Host "  On next launch stageRuntimeSources() copies resources over project,"
        Write-Host "  so the project copy will be replaced. Run apply.ps1 to sync them."
    }
}

Write-Host ""
if ($results | Where-Object { $_ -and $_.State -eq "PATCHED" }) {
    Write-Host "Patch is active. If timings still look slow, confirm the app was fully" -ForegroundColor Cyan
    Write-Host "restarted (the sidecar is a subprocess) and check the log for:" -ForegroundColor Cyan
    Write-Host "  <install>\data\omnivoice.log"
}
