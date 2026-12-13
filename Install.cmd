@echo off
setlocal
"%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe" -NoProfile -ExecutionPolicy Bypass -File "%~dp0Install-WeeklyReboot.ps1" %*
set "RC=%ERRORLEVEL%"
if "%RC%"=="0" (echo INSTALLATION SUCCESSFUL) else (echo INSTALLATION FAILED: %RC%)
pause
exit /b %RC%
