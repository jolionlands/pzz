@echo off
rem Builds and runs only the leftovers slice's named tests. The Zig 0.17 test
rem runner has no --test-filter flag, so the filters go to the build step.
set PZ_DISABLE_BROWSER_OPEN=1
K:\sshtest\toolchain\zig-0.17.0\zig.exe build test --summary all --test-filter "endpoint url composition property" --test-filter "endpoint rejects unusable" --test-filter "atomicWriteAt" --test-filter "denies hardlinked leaf" --test-filter "denies replaced leaf" --test-filter "retry state persists" --test-filter "recvDeadline propagates" --test-filter "waitForAskTxn surfaces" --test-filter "wake interrupts blocking wait" --test-filter "delay trip flips" --test-filter "live turn ask handoff" --test-filter "ask ui cancel frees" --test-filter "input watcher join wakes promptly" --test-filter "runtime tui non-tty /resume restores session"
echo LEFTOVERS_FILTER_RC=%ERRORLEVEL%
