@echo off
rem W1-A per-test run on 245: wrun.ps1 w1-auth run -Cmd tools\wf\w1-auth-tests.cmd (after check)
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0w1-auth-tests.ps1"
exit /b %ERRORLEVEL%
