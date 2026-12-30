@echo off
setlocal
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0Upload-ToGitHub.ps1" %*
echo.
if errorlevel 1 (
  echo Script error ke saath khatam hua. Upar ka message dekho.
)
echo Band karne ke liye koi bhi key dabao...
pause >nul
