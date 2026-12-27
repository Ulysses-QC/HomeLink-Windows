@echo off
setlocal
set "HOMELINK_STOP=%~dp0Stop.ps1"
powershell.exe -NoProfile -Command "Start-Process powershell.exe -Verb RunAs -ArgumentList ('-NoProfile -ExecutionPolicy Bypass -File '+[char]34+$env:HOMELINK_STOP+[char]34) -Wait"
pause
