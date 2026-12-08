@echo off
rem One 245 queue slot for the slice: filtered unit tests, a parse check of the POSIX
rem PTY test (it cannot compile on Windows), then the Windows ConPTY smoke.
rem Each step prints its exit code. The POSIX PTY test is not run here: its Linux
rem target fails at baseline (see w1-ctrlp-verify.cmd).
set "ZIG=K:\sshtest\toolchain\zig-0.17.0\zig.exe"
call tools\wf\w1-ctrlp-filter.cmd
echo STEP filter rc=%ERRORLEVEL%
"%ZIG%" ast-check src\test\pty_harness.zig
echo STEP ast-check-pty rc=%ERRORLEVEL%
call tools\wf\w1-ctrlp-conpty.cmd
echo STEP conpty rc=%ERRORLEVEL%
exit /b 0
