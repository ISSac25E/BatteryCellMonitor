@echo off
title Battery Cell Monitor v3
echo Starting Battery Cell Monitor v3...
powershell.exe -NoProfile -ExecutionPolicy Bypass -Sta -WindowStyle Hidden -File "%~dp0BatteryCellMonitor_v3.ps1"
if %ERRORLEVEL% NEQ 0 (
    echo.
    echo An error occurred while launching Battery Cell Monitor v3.
    pause
)
