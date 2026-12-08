@echo off
rem W1-A smoke run on 245: wrun.ps1 w1-auth run -Cmd tools\wf\w1-auth-smoke.cmd
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0w1-auth-smoke.ps1"
exit /b %ERRORLEVEL%
