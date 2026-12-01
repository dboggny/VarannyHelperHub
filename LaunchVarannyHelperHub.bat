@echo off
title Varanny Helper Hub
cd /d "%~dp0"
pwsh.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0VarannyHelperHub.ps1"
