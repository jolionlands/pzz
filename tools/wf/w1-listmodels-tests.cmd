@echo off
rem Targeted unit tests for slice w1-listmodels, selected by test-name filter.
rem The full `zig build test` suite is run once at the end, separately.
setlocal
K:\sshtest\toolchain\zig-0.17.0\zig.exe build test --summary all --test-filter offline --test-filter list-models --test-filter usage --test-filter verbose --test-filter thinking --test-filter "cli carries" --test-filter "report explains" --test-filter "PI_OFFLINE"
exit /b %ERRORLEVEL%
