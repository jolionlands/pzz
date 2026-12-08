# withlock.ps1 - run one command while holding the host-wide zig build mutex on desk 245.
# Usage (any shell on 245):
#   powershell -NoProfile -ExecutionPolicy Bypass -File K:\sshtest\pz-tools\withlock.ps1 -Cache K:\sshtest\zcache\<task> -Cmd "K:\sshtest\toolchain\zig-0.17.0\zig.exe build test --summary all > build-test.log 2>&1"
# -Cache sets ZIG_GLOBAL_CACHE_DIR for the wrapped command (use a per-worker directory).
# -Cmd is written to a temporary .cmd file and run by cmd.exe, so quoting and redirects work as in cmd.
# Exit code: the wrapped command's exit code, or 124 if the lock was not acquired within 2 hours.
param(
    [Parameter(Mandatory = $true)][string] $Cmd,
    [string] $Cache = ""
)
if ($Cache -ne "") { $env:ZIG_GLOBAL_CACHE_DIR = $Cache }
$cacheDir = Join-Path (Get-Location) ".zig-cache"
New-Item -ItemType Directory -Force -Path $cacheDir | Out-Null
$batch = Join-Path $cacheDir ("withlock-" + [guid]::NewGuid().ToString("N") + ".cmd")
[System.IO.File]::WriteAllText($batch, ("@echo off`r`n" + $Cmd + "`r`nexit /b %ERRORLEVEL%`r`n"), [System.Text.Encoding]::ASCII)
$sem = New-Object System.Threading.Semaphore(3, 3, "Global\pz-zig-build-slots")
$acquired = $false
$code = 1
try {
    try {
        $acquired = $sem.WaitOne(7200000)
    } catch [System.Threading.AbandonedMutexException] {
        $acquired = $true
    }
    if ($acquired) {
        & cmd.exe /d /c $batch
        $code = $LASTEXITCODE
    } else {
        [Console]::Error.WriteLine("withlock: timed out waiting for the zig build lock")
        $code = 124
    }
} finally {
    if ($acquired) { [void]$sem.Release() }
    $sem.Dispose()
    Remove-Item -LiteralPath $batch -ErrorAction SilentlyContinue
}
exit $code
