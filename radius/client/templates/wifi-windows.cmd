@echo off
chcp 65001 >nul
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0scripts\wifi-windows.ps1" %*
set "rc=%errorlevel%"
pause
exit /b %rc%
