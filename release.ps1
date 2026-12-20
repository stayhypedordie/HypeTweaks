# Ship an update: change $AppVersion in HypeTweaks.ps1 (e.g. '1.4'), then run:  .\release.ps1 "what changed"
# Runs the self-test and pushes. GitHub then builds the exe and publishes release v<version> (see .github\workflows\release.yml),
# and every installed copy offers the update on its next start.
param([string]$Notes = 'Update')
$ErrorActionPreference = 'Stop'
Set-Location $PSScriptRoot
$v = [regex]::Match((Get-Content .\HypeTweaks.ps1 -Raw), "\`$AppVersion\s*=\s*'([\d.]+)'").Groups[1].Value
if (-not $v) { throw 'AppVersion not found in HypeTweaks.ps1' }
& powershell.exe -NoProfile -ExecutionPolicy Bypass -STA -File .\HypeTweaks.ps1 -SelfTest
if ($LASTEXITCODE -ne 0) { throw 'Self-test failed; nothing was pushed.' }
git add -A
git commit -m "v$v - $Notes"
git push
"Pushed v$v. GitHub builds and publishes the release in about 2 minutes: https://github.com/stayhypedordie/HypeTweaks/actions"
