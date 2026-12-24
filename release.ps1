# Ship an update: change $AppVersion in HypeTweaks.ps1 (e.g. '1.5'), then double-click Release.bat
# (or run: .\release.ps1 "what changed"). It runs the self-test, updates the website (website.ps1) and pushes; GitHub then builds the exe and publishes
# release v<version> (see .github\workflows\release.yml), and every installed copy offers the update on its next start.
param([string]$Notes = 'Update')
$ErrorActionPreference = 'Stop'
Set-Location $PSScriptRoot
$v = [regex]::Match((Get-Content .\HypeTweaks.ps1 -Raw), "\`$AppVersion\s*=\s*'([\d.]+)'").Groups[1].Value
if (-not $v) { throw 'AppVersion not found in HypeTweaks.ps1' }
$latest = try { (Invoke-RestMethod 'https://api.github.com/repos/stayhypedordie/HypeTweaks/releases/latest' -TimeoutSec 10).tag_name.TrimStart('v') } catch { '0' }
if ([version]$v -le [version]$latest) {
    Write-Host "HypeTweaks.ps1 says version $v, but v$latest is already released." -ForegroundColor Yellow
    Write-Host "Open HypeTweaks.ps1, change `$AppVersion near the top to a higher number (for example '$(([version]$latest).Major).$(([version]$latest).Minor + 1)'), then run this again." -ForegroundColor Yellow
    exit 1
}
Write-Host "Testing v$v and updating the website (2-3 minutes)..."
$web = Start-Process powershell.exe "-NoProfile -ExecutionPolicy Bypass -File `"$PSScriptRoot\website.ps1`"" -NoNewWindow -PassThru; [void]$web.Handle
& powershell.exe -NoProfile -ExecutionPolicy Bypass -STA -File .\HypeTweaks.ps1 -SelfTest
$test = $LASTEXITCODE; $web.WaitForExit()
if ($test -ne 0) { Write-Host 'Self-test failed; nothing was published.' -ForegroundColor Red; exit 1 }
if ($web.ExitCode -ne 0) { Write-Host 'The website could not be updated (see above); nothing was published.' -ForegroundColor Red; exit 1 }
$ErrorActionPreference = 'Continue'   # git writes harmless warnings (line endings) to stderr, which Stop would treat as a failure
git add -A
$msg = Join-Path $env:TEMP 'hypetweaks-notes.txt'; [IO.File]::WriteAllText($msg, "v$v - $Notes")   # from a file: PowerShell 5.1 breaks -m when the notes have double quotes
git commit -q -F $msg
if ($LASTEXITCODE -ne 0) { Write-Host 'Commit failed (see above); nothing was published.' -ForegroundColor Red; exit 1 }
git push -q
if ($LASTEXITCODE -ne 0) { Write-Host 'Push failed. Check your internet connection and try again.' -ForegroundColor Red; exit 1 }
Write-Host "Pushed v$v. GitHub builds and publishes it in about 2 minutes: https://github.com/stayhypedordie/HypeTweaks/actions" -ForegroundColor Green
