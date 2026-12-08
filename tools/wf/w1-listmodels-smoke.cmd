@echo off
rem Headless smoke for slice w1-listmodels. Run on 245 from the worktree root
rem after `wrun.ps1 w1-listmodels build`: exit 0 means every check passed.
setlocal
set PZ=zig-out\bin\pz.exe
set OUT=zig-out\smoke-out.txt
set FAIL=0

rem 1. --list-models with a search prints the matching rows and exits 0.
"%PZ%" --list-models claude-opus > %OUT% 2>&1
set RC=%ERRORLEVEL%
echo [1] --list-models claude-opus rc=%RC%
type %OUT%
if not "%RC%"=="0" set FAIL=1
findstr /c:"claude-opus-4" %OUT% >nul || set FAIL=1
findstr /c:"gpt-4o" %OUT% >nul && set FAIL=1

rem 2. --list-models with no search lists the built-in table, exit 0.
"%PZ%" --list-models > %OUT% 2>&1
set RC=%ERRORLEVEL%
echo [2] --list-models rc=%RC%
type %OUT%
if not "%RC%"=="0" set FAIL=1
findstr /c:"gpt-4o" %OUT% >nul || set FAIL=1

rem 3. A malformed --models pattern is a usage error: exit 2 with a clear reason.
"%PZ%" --models "anthropic/" > %OUT% 2>&1
set RC=%ERRORLEVEL%
echo [3] --models anthropic/ rc=%RC%
type %OUT%
if not "%RC%"=="2" set FAIL=1
findstr /c:"error code: EmptyPattern" %OUT% >nul || set FAIL=1
findstr /c:"a --models pattern is empty" %OUT% >nul || set FAIL=1

rem 4. A --models list with no usable pattern is a usage error: exit 2.
"%PZ%" --models "," > %OUT% 2>&1
set RC=%ERRORLEVEL%
echo [4] --models "," rc=%RC%
type %OUT%
if not "%RC%"=="2" set FAIL=1
findstr /c:"error code: EmptyList" %OUT% >nul || set FAIL=1

rem 5. An unknown --thinking level is a usage error: exit 1 (only --models pattern errors exit 2).
"%PZ%" --thinking turbo --version > %OUT% 2>&1
set RC=%ERRORLEVEL%
echo [5] --thinking turbo rc=%RC%
type %OUT%
if not "%RC%"=="1" set FAIL=1
findstr /c:"error code: InvalidThinking" %OUT% >nul || set FAIL=1

rem 6. --thinking and a :thinking model suffix together: usage error, exit 1.
"%PZ%" --model gpt-x:high --thinking low --version > %OUT% 2>&1
set RC=%ERRORLEVEL%
echo [6] --model gpt-x:high --thinking low rc=%RC%
type %OUT%
if not "%RC%"=="1" set FAIL=1
findstr /c:"error code: ModelThinkingConflict" %OUT% >nul || set FAIL=1

rem 7. A :thinking suffix alone parses and --version still runs: exit 0.
"%PZ%" --model gpt-x:xhigh --version > %OUT% 2>&1
set RC=%ERRORLEVEL%
echo [7] --model gpt-x:xhigh --version rc=%RC%
type %OUT%
if not "%RC%"=="0" set FAIL=1

rem 8. --offline --upgrade is refused before any download: exit 1.
"%PZ%" --offline --upgrade > %OUT% 2>&1
set RC=%ERRORLEVEL%
echo [8] --offline --upgrade rc=%RC%
type %OUT%
if not "%RC%"=="1" set FAIL=1
findstr /c:"error code: OfflineUpgradeRefused" %OUT% >nul || set FAIL=1

rem 9. --offline --version still works offline: exit 0.
"%PZ%" --offline --version > %OUT% 2>&1
set RC=%ERRORLEVEL%
echo [9] --offline --version rc=%RC%
type %OUT%
if not "%RC%"=="0" set FAIL=1
findstr /c:"pz " %OUT% >nul || set FAIL=1

rem 10. PZ_OFFLINE with a value that is neither true nor false is refused: exit 1.
set PZ_OFFLINE=maybe
"%PZ%" --version > %OUT% 2>&1
set RC=%ERRORLEVEL%
set PZ_OFFLINE=
echo [10] PZ_OFFLINE=maybe rc=%RC%
type %OUT%
if not "%RC%"=="1" set FAIL=1
findstr /c:"error code: InvalidOfflineEnv" %OUT% >nul || set FAIL=1

rem 11. --help documents --offline.
"%PZ%" --help > %OUT% 2>&1
set RC=%ERRORLEVEL%
echo [11] --help rc=%RC%
if not "%RC%"=="0" set FAIL=1
findstr /c:"--offline" %OUT% >nul || set FAIL=1

rem 12. models.json under HOME: its custom rows appear in --list-models. The
rem fixture is written under zig-out (gitignored). Last, because it points HOME
rem and USERPROFILE at the fixture home.
if not exist zig-out\smoke-home\.pz mkdir zig-out\smoke-home\.pz
echo {"localmock":{"baseUrl":"http://127.0.0.1:9/v1","api":"openai-completions","models":[{"id":"mock-7b","name":"Mock 7B"}]}}> zig-out\smoke-home\.pz\models.json
set HOME=%CD%\zig-out\smoke-home
set USERPROFILE=%CD%\zig-out\smoke-home
"%PZ%" --list-models mock > %OUT% 2>&1
set RC=%ERRORLEVEL%
echo [12] --list-models mock with models.json rc=%RC%
type %OUT%
if not "%RC%"=="0" set FAIL=1
findstr /c:"localmock" %OUT% >nul || set FAIL=1
findstr /c:"mock-7b" %OUT% >nul || set FAIL=1

rem 13. --list-models with a malformed search names the search, not --models: exit 1.
"%PZ%" --list-models "anthropic/" > %OUT% 2>&1
set RC=%ERRORLEVEL%
echo [13] --list-models anthropic/ rc=%RC%
type %OUT%
if not "%RC%"=="1" set FAIL=1
findstr /c:"--list-models" %OUT% >nul || set FAIL=1
findstr /c:"--models" %OUT% >nul && set FAIL=1

rem 14. Offline TUI refusals: /share, /upgrade and /login are refused, and /tools
rem cannot bring back the web tool. The TUI takes one input line and then keeps
rem running, so each command is its own run, stopped by PID after 15 seconds.
set TUI=powershell -NoProfile -ExecutionPolicy Bypass -File tools\wf\w1-listmodels-tui-once.ps1
set TUIOUT=zig-out\smoke-tui-once.txt
echo [14] --offline TUI refusals
%TUI% -Line "/share" > %OUT% 2>&1
type %TUIOUT% >> %OUT%
findstr /c:"offline: /share is off" %TUIOUT% >nul || set FAIL=1
%TUI% -Line "/upgrade" >> %OUT% 2>&1
type %TUIOUT% >> %OUT%
findstr /c:"offline: /upgrade is off" %TUIOUT% >nul || set FAIL=1
%TUI% -Line "/login anthropic" >> %OUT% 2>&1
type %TUIOUT% >> %OUT%
findstr /c:"offline: /login is off" %TUIOUT% >nul || set FAIL=1
%TUI% -Line "/tools all" >> %OUT% 2>&1
type %TUIOUT% >> %OUT%
findstr /c:"offline: the web tool is off" %TUIOUT% >nul || set FAIL=1
findstr /c:",web" /c:", web" %TUIOUT% >nul && set FAIL=1
findstr /c:"TUI_" /c:"offline:" /c:"tools set" %OUT%

rem 15. Offline RPC: upgrade and login return an rpc_error line, and tools cannot bring
rem back the web tool. Commands come on stdin, one JSON object per line.
(
  echo {"id":"1","cmd":"tools","tools":"all"}
  echo {"id":"2","cmd":"upgrade"}
  echo {"id":"3","cmd":"login","arg":"anthropic"}
  echo {"id":"4","cmd":"quit"}
) > zig-out\smoke-offline-rpc.txt
"%PZ%" --offline --mode rpc < zig-out\smoke-offline-rpc.txt > %OUT% 2>&1
set RC=%ERRORLEVEL%
echo [15] --offline RPC refusals rc=%RC%
type %OUT%
findstr /c:"offline: /upgrade is off" %OUT% >nul || set FAIL=1
findstr /c:"offline: /login is off" %OUT% >nul || set FAIL=1
findstr /c:",web" /c:", web" %OUT% >nul && set FAIL=1

if "%FAIL%"=="0" (
  echo W1-LISTMODELS SMOKE PASS
  exit /b 0
) else (
  echo W1-LISTMODELS SMOKE FAIL
  exit /b 1
)
