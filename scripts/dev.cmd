@echo off
setlocal
powershell.exe -NoProfile -ExecutionPolicy Bypass -Command "& '%~dp0dev.ps1' %*"
exit /b %ERRORLEVEL%
