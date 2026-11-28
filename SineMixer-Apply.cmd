@echo off
title SINE Mixer - APPLY
echo ============================================================
echo  SINE mixer output assignment - APPLYING (this changes
echo  the mixer's out channels!)
echo  Don't touch the mouse/REAPER while this is running.
echo ============================================================
echo.
echo  Tip: run SineMixer-DryRun.cmd first on a new instrument.
echo.
pause
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0Set-SineMixerOutputs.ps1" -Apply
echo.
pause
