@echo off
rem Publishes a new version. First change $AppVersion near the top of HypeTweaks.ps1, then double-click this.
set /p NOTES=What changed in this version?
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0release.ps1" "%NOTES%"
pause
