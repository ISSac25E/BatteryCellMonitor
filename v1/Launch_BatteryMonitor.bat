@echo off
title Arduino Nano 6S Battery Cell Monitor
echo Starting Battery Cell Monitor GUI...
powershell.exe -NoProfile -ExecutionPolicy Bypass -Sta -WindowStyle Hidden -File "%~dp0BatteryCellMonitor.ps1"
if %ERRORLEVEL% NEQ 0 (
    echo.
    echo An error occurred while launching the GUI.
    pause
)
