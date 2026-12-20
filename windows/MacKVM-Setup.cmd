@echo off
rem Double-click to install MacKVM on this PC (no administrator rights needed).
rem Keep this file next to Install-MacKVM.ps1 and MacKVM.ps1.
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0Install-MacKVM.ps1" %*
echo.
pause
