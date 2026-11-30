@echo off
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0enable-dot1x.ps1" -Install
exit /b %ERRORLEVEL%
