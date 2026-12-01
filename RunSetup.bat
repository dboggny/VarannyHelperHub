@echo off
cd /d "%~dp0"
powershell.exe -NoProfile -Command "Start-Process pwsh.exe -ArgumentList '-NoProfile -ExecutionPolicy Bypass -File \"%~dp0Setup.ps1\"' -Verb RunAs"
