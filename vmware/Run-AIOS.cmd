@echo off
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0Run-USB.ps1" -Configure
set "AIOS_EXIT=%ERRORLEVEL%"
echo(
pause
exit /b %AIOS_EXIT%
