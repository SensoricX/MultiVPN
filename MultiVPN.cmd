@echo off
setlocal DisableDelayedExpansion
set "MULTIVPN_SCRIPT=%~dp0MultiVpn.ps1"
set "MULTIVPN_POWERSHELL=%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe"
if exist "%SystemRoot%\Sysnative\WindowsPowerShell\v1.0\powershell.exe" set "MULTIVPN_POWERSHELL=%SystemRoot%\Sysnative\WindowsPowerShell\v1.0\powershell.exe"
"%MULTIVPN_POWERSHELL%" -NoLogo -NoProfile -WindowStyle Hidden -Command "$scriptPath=$env:MULTIVPN_SCRIPT; $arguments='-NoLogo -NoProfile -STA -WindowStyle Hidden -File '+[char]34+$scriptPath+[char]34; Start-Process -FilePath ([Diagnostics.Process]::GetCurrentProcess().MainModule.FileName) -WorkingDirectory ([IO.Path]::GetDirectoryName($scriptPath)) -Verb RunAs -WindowStyle Hidden -ArgumentList $arguments -ErrorAction Stop"
exit /b %errorlevel%
