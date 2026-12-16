@echo off
title Battery Cell Monitor v2
echo Starting Battery Cell Monitor v2 (Live Interactive Analyzer)...
powershell.exe -NoProfile -ExecutionPolicy Bypass -Sta -WindowStyle Hidden -File "%~dp0BatteryCellMonitor_v2.ps1"
if %ERRORLEVEL% NEQ 0 (
    echo.
    echo An error occurred while launching Battery Cell Monitor v2.
    pause
)
