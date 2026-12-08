@echo off
rem W1-E ConPTY smoke: build pz.exe, then drive Ctrl+P / Shift+Ctrl+P in a real pseudo console.
set "ZIG=K:\sshtest\toolchain\zig-0.17.0\zig.exe"
"%ZIG%" build --summary all
if errorlevel 1 exit /b 1
C:\Python313\python.exe tools\wf\w1-ctrlp-conpty.py zig-out\bin\pz.exe
exit /b %ERRORLEVEL%
