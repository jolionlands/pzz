@echo off
set "ZIG=K:\sshtest\toolchain\zig-0.17.0\zig.exe"
"%ZIG%" build check --summary all -Dtarget=x86_64-linux
exit /b %ERRORLEVEL%
