@echo off
rem Unit tests touched by the W1-E slice. Zig 0.17's `zig build` has no --test-filter
rem flag; build.zig reads -Dtest-filter and applies it to the unit-test artifacts.
set "ZIG=K:\sshtest\toolchain\zig-0.17.0\zig.exe"
"%ZIG%" build test "-Dtest-filter=cycle " --summary all
if errorlevel 1 exit /b 1
"%ZIG%" build test "-Dtest-filter=enabled_models from a settings" --summary all
if errorlevel 1 exit /b 1
"%ZIG%" build test "-Dtest-filter=parse rejects" --summary all
if errorlevel 1 exit /b 1
"%ZIG%" build test "-Dtest-filter=parse strips" --summary all
exit /b %ERRORLEVEL%
