@echo off
rem Targeted runtime tests for slice w5-net-r2 (win_poll, oauth_callback, event_loop).
rem Each group is a separate zig test run with a label, so a hang shows as the last label.
rem Run on 245 via: wrun.ps1 w5-net-r2 run -TimeoutMin 60 -Cmd tools\wf\w5net-tests.cmd
set ZIG=K:\sshtest\toolchain\zig-0.17.0\zig.exe
set ROOT=-Mroot=tools\wf\w5net_root.zig --dep iog -Miog=src\iog.zig -lc -lws2_32
echo W5NET GROUP map
%ZIG% test %ROOT% --test-filter map
echo W5NET GROUP_RC map=%ERRORLEVEL%
echo W5NET GROUP kernel
%ZIG% test %ROOT% --test-filter kernel
echo W5NET GROUP_RC kernel=%ERRORLEVEL%
echo W5NET GROUP bridged
%ZIG% test %ROOT% --test-filter bridged
echo W5NET GROUP_RC bridged=%ERRORLEVEL%
echo W5NET GROUP all
%ZIG% test %ROOT%
echo W5NET GROUP_RC all=%ERRORLEVEL%
