@echo off
title SINE Mixer - Dry Run
echo ============================================================
echo  SINE mixer output assignment - DRY RUN (no changes made)
echo  Don't touch the mouse/REAPER while this is running.
echo ============================================================
echo.
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0Set-SineMixerOutputs.ps1"
echo.
pause
