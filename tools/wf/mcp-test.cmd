@echo off
rem Runs only the MCP client tests (zig build test-mcp) on 245 and echoes zig's exit code,
rem so the wrun log shows the result even when the wrapper's ExitCode is not reported.
K:\sshtest\toolchain\zig-0.17.0\zig.exe build test-mcp --summary all
echo MCP_TEST_EXIT=%ERRORLEVEL%
exit /b %ERRORLEVEL%
