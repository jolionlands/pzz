@echo off
rem Unit tests of the args and cli modules this slice changed. The full `zig build test`
rem binary aborts at a runtime test that predates this slice, so its later tests never
rem run. This root reaches args.zig and cli.zig without runtime.zig. The module flags
rem mirror the build's own pz command line; the generated option files come from the
rem worktree's build cache.
setlocal
set Z=K:\sshtest\toolchain\zig-0.17.0\zig.exe
echo test { _ = @import("app/args.zig"); _ = @import("app/cli.zig"); } > src\unit_app_root.zig
%Z% test -Mroot=src\unit_app_root.zig --dep iog --dep ohsnap --dep zcheck -Miog=src\iog.zig --dep config --dep pretty --dep diffz --dep mvzr -Mohsnap=vendor/ohsnap\src\ohsnap.zig -Mzcheck=vendor\zcheck\src\zcheck.zig -Mconfig=.zig-cache\o\bcb6ad930bafa24c09418a630b9cb89b\options.zig -Mpretty=vendor/pretty\src\pretty.zig -Mdiffz=vendor/muad_diff\src\dmp.zig -Mmvzr=vendor/mvzr\src\mvzr.zig -lc -lws2_32
set RC=%ERRORLEVEL%
echo APP_UNIT_TESTS_RC=%RC%
exit /b %RC%
