@echo off
title Install WHQL Parsec Virtual Display Driver v0.45 (Driver Only)
net session >nul 2>&1
if "%ERRORLEVEL%"=="0" goto :RUN
echo Requesting Administrator privileges (UAC)...
powershell.exe -NoProfile -Command "Start-Process -FilePath 'powershell.exe' -ArgumentList '-NoProfile -ExecutionPolicy Bypass -NoExit -File \"%~dp0Install-ParsecVDD.ps1\"' -Verb RunAs"
exit /b
:RUN
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0Install-ParsecVDD.ps1"
echo.
echo Finished with exit code: %ERRORLEVEL%
pause
