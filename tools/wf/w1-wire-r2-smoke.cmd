@echo off
rem w1-wire-r2 run: zig build check, build pz, the models.json smoke, then the
rem full test suite. Each step writes its full output under %TEMP%; the lines
rem that matter are echoed here. Run from the worktree root.
set "ZIG=K:\sshtest\toolchain\zig-0.17.0\zig.exe"
set "OUT=%TEMP%\w1-wire-r2-run"
if not exist "%OUT%" mkdir "%OUT%"

"%ZIG%" build check --summary all > "%OUT%\check.txt" 2>&1
echo CHECK_RC=%ERRORLEVEL%
if %ERRORLEVEL% NEQ 0 (
  findstr /i /c:"error" "%OUT%\check.txt"
  exit /b 1
)

"%ZIG%" build --summary all > "%OUT%\build.txt" 2>&1
echo BUILD_RC=%ERRORLEVEL%
if %ERRORLEVEL% NEQ 0 (
  findstr /i /c:"error" "%OUT%\build.txt"
  exit /b 1
)

powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0w1-wire-r2-smoke.ps1"
echo SMOKE_RC=%ERRORLEVEL%

"%ZIG%" build test --summary all > "%OUT%\test.txt" 2>&1
set "TRC=%ERRORLEVEL%"
echo TEST_RC=%TRC%
findstr /i /c:"fail" /c:"error:" "%OUT%\test.txt"
echo TEST_TAIL_BEGIN
powershell -NoProfile -Command "Get-Content -Tail 25 '%OUT%\test.txt'"
exit /b %TRC%
