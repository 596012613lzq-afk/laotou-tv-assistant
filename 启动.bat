@echo off
chcp 65001 >nul
cd /d "%~dp0"
where pythonw >nul 2>nul
if errorlevel 1 (
  start "" python server.py
) else (
  start "" pythonw server.py
)
timeout /t 2 >nul
start "" http://127.0.0.1:8770
