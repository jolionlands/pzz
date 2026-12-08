param(
    [string]$Repo = 'C:\tmp\pzwf\w\int-1019',
    [string]$StageRoot = 'C:\tmp\pzwf\rel',
    [string]$PublishRoot = 'Z:\pz',
    [string]$CacheDir = 'C:\tmp\pzwf\zcache-rel',
    [switch]$SkipPublish
)

# Builds the pz release binaries for both Windows targets, stages them under
# $StageRoot, and publishes them to $PublishRoot with a SHA256SUMS file.
#
# Each target gets its own -p prefix so the two builds never overwrite each
# other's artifacts.

$ErrorActionPreference = 'Stop'
$zig = 'C:\zig\zig-x86_64-windows-0.17.0\zig.exe'
if (-not (Test-Path $zig)) { throw "zig not found at $zig" }

$targets = @(
    @{ name = 'x86_64-windows'; triple = 'x86_64-windows' },
    @{ name = 'aarch64-windows'; triple = 'aarch64-windows' }
)

Set-Location $Repo
$head = (git rev-parse --short HEAD).Trim()
$dirty = (git status --porcelain | Measure-Object).Count
if ($dirty -gt 0) { Write-Warning "the tree is dirty ($dirty changed paths); the release is not reproducible" }

$env:ZIG_GLOBAL_CACHE_DIR = $CacheDir
$built = @()

foreach ($t in $targets) {
    $prefix = Join-Path $StageRoot $t.name
    # The target goes in a double-quoted string on purpose: an unquoted
    # `-Dtarget=$($t.triple)` is not interpolated the way it looks in
    # PowerShell 5.1's native-argument parser, and zig then reads the
    # target as a bare "$".
    $target = [string]$t.triple
    Write-Output "=== building $($t.name) at $head ==="
    # The build writes to files, not to a pipe. A native command that fills a
    # pipe nobody reads blocks forever, and the build runner waits for it: a
    # build that stops with no compiler child is that, not a hung compiler.
    $out_log = Join-Path $StageRoot "$($t.name).build.out.log"
    $err_log = Join-Path $StageRoot "$($t.name).build.err.log"
    $proc = Start-Process -FilePath $zig -ArgumentList @(
        'build', '-Doptimize=ReleaseFast', "-Dtarget=$target", "-Dgit-hash=$head", '-p', $prefix
    ) -NoNewWindow -Wait -PassThru -RedirectStandardOutput $out_log -RedirectStandardError $err_log
    if ($proc.ExitCode -ne 0) {
        Get-Content $err_log -Tail 40 -ErrorAction SilentlyContinue | ForEach-Object { Write-Output $_ }
        throw "build failed for $($t.name)"
    }
    $exe = Join-Path $prefix 'bin\pz.exe'
    if (-not (Test-Path $exe)) { throw "missing $exe" }
    $built += [pscustomobject]@{
        name = $t.name
        exe  = $exe
        size = (Get-Item $exe).Length
        hash = (Get-FileHash -Algorithm SHA256 $exe).Hash.ToLowerInvariant()
    }
}

$built | Format-Table -AutoSize | Out-String -Width 160

if ($SkipPublish) { Write-Output 'SKIPPED the publish step'; exit 0 }

foreach ($b in $built) {
    $dir = Join-Path $PublishRoot (Join-Path $b.name 'bin')
    if (-not (Test-Path $dir)) { [System.IO.Directory]::CreateDirectory($dir) | Out-Null }
    [System.IO.File]::Copy($b.exe, (Join-Path $dir 'pz.exe'), $true)
    Write-Output "published $($b.name) -> $dir\pz.exe"
}

$sums = Join-Path $PublishRoot 'SHA256SUMS.txt'
$lines = foreach ($b in $built) { "$($b.hash)  $($b.name)/bin/pz.exe" }
[System.IO.File]::WriteAllText($sums, (($lines -join "`n") + "`n"))
Write-Output "wrote $sums"

# Verify the published artifacts against the sums.
foreach ($b in $built) {
    $pub = Join-Path $PublishRoot (Join-Path $b.name 'bin\pz.exe')
    $pubHash = (Get-FileHash -Algorithm SHA256 $pub).Hash.ToLowerInvariant()
    if ($pubHash -ne $b.hash) { throw "published artifact mismatch for $($b.name)" }
    Write-Output "verified $($b.name) $pubHash"
}

# The published binary must actually run.
$hostExe = Join-Path $PublishRoot 'x86_64-windows\bin\pz.exe'
if ((Get-CimInstance Win32_Process).Name -contains 'x86_64' -or $true) {
    $ver_log = Join-Path $StageRoot 'published.version.log'
    $vp = Start-Process -FilePath $hostExe -ArgumentList @('--version') -NoNewWindow -Wait -PassThru -RedirectStandardOutput $ver_log -RedirectStandardError (Join-Path $StageRoot 'published.version.err.log')
    $v = (Get-Content $ver_log -Raw -ErrorAction SilentlyContinue)
    Write-Output "published x86_64-windows --version -> $($v.Trim())"
    if ($vp.ExitCode -ne 0) { throw "the published binary did not run" }
}
