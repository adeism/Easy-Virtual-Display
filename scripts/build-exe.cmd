@echo off
rem Double-click friendly wrapper: bypasses the default execution policy for this one
rem process only (no system-wide change) and forwards every argument.
setlocal
set "PS1=%~dp0build-exe.ps1"
if not exist "%PS1%" (
  echo build-exe.ps1 not found next to this file.
  exit /b 1
)
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%PS1%" %*
set "CODE=%ERRORLEVEL%"
if not "%CODE%"=="0" echo Build failed with exit code %CODE%.
pause
exit /b %CODE%
