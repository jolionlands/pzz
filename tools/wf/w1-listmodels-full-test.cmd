@echo off
rem Full unit-test suite for slice w1-listmodels, with the output captured to a file
rem so the runner log shows the summary and any failures.
setlocal
K:\sshtest\toolchain\zig-0.17.0\zig.exe build test --summary all > zig-out\full-test.txt 2>&1
set RC=%ERRORLEVEL%
echo FULL_TEST_RC=%RC%
findstr /i /c:"failed" /c:"error" /c:"passed" /c:"steps" /c:"skipped" zig-out\full-test.txt
exit /b %RC%
