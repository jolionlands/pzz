@echo off
rem W3-B ConPTY smoke: build pz.exe, then drive the resource commands in a real pseudo console.
set "ZIG=C:\zig\zig-x86_64-windows-0.17.0\zig.exe"
"%ZIG%" build --summary all
if errorlevel 1 exit /b 1
python tools\wf\w3-resources-conpty.py zig-out\bin\pz.exe
exit /b %ERRORLEVEL%
