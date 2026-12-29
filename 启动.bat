@echo off
chcp 65001 >nul
cd /d "%~dp0"
start "" powershell.exe -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "%~dp0老头电视助手.ps1"
timeout /t 3 >nul
start "" http://127.0.0.1:8770
