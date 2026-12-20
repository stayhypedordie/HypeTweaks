@echo off
rem Starts Hype Tweaks (asks for administrator rights).
powershell.exe -NoProfile -ExecutionPolicy Bypass -STA -File "%~dp0HypeTweaks.ps1"
