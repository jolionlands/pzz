# Runs the unit-test binaries that the newest `check` built, without the zig build mutex.
# The Zig 0.17 test runner has no name filter (it accepts only --seed, --cache-dir and --listen),
# so each binary runs whole, with a time limit per binary. Run on 245 via:
#   powershell -NoProfile -ExecutionPolicy Bypass -File K:\sshtest\wf\w1-picker-r2\tools\wf\w1-picker-r2-tests.ps1
# The search stays one directory deep under each zig cache's o\ folder, so it does not walk the whole cache.
$ErrorActionPreference = 'Continue'
$env:PZ_DISABLE_BROWSER_OPEN = '1'
$wt = 'K:\sshtest\wf\w1-picker-r2'
Set-Location $wt
$roots = @("$wt\.zig-cache\o", 'K:\sshtest\zcache\w1-picker-r2\o')
$all = @()
foreach ($r in $roots) {
  if (Test-Path $r) {
    foreach ($d in (Get-ChildItem -Path $r -Directory -ErrorAction SilentlyContinue)) {
      $all += Get-ChildItem -Path $d.FullName -Filter 'test*.exe' -File -ErrorAction SilentlyContinue
    }
  }
}
# Only the binaries from the newest `check` run: those written within 10 minutes of the newest one.
$newest = ($all | Sort-Object LastWriteTime -Descending | Select-Object -First 1).LastWriteTime
$exes = @($all | Where-Object { $_.LastWriteTime -gt $newest.AddMinutes(-10) } | Sort-Object FullName -Unique)
'test binaries from the newest check: ' + $exes.Count
$bad = 0
foreach ($e in $exes) {
  $tag = $e.Directory.Name.Substring(0, 8)
  $outf = Join-Path $env:TEMP ('pzt-' + $tag + '.out')
  $errf = Join-Path $env:TEMP ('pzt-' + $tag + '.err')
  $p = Start-Process -FilePath $e.FullName -WorkingDirectory $wt -PassThru -NoNewWindow -RedirectStandardOutput $outf -RedirectStandardError $errf
  if (-not $p.WaitForExit(900000)) {
    & taskkill /T /F /PID $p.Id | Out-Null
    $bad++
    '[' + $tag + '] TIMEOUT after 15 min (hung test; see the .err file for the last test name)'
  } else {
    $rc = $p.ExitCode
    if ($rc -ne 0) { $bad++ }
    '[' + $tag + '] rc=' + $rc
  }
  $lines = @()
  if (Test-Path $errf) { $lines += Get-Content -Path $errf -ErrorAction SilentlyContinue }
  if (Test-Path $outf) { $lines += Get-Content -Path $outf -ErrorAction SilentlyContinue }
  $hits = @($lines | Where-Object { $_ -match 'FAIL|panic|error:|leak|passed;|All \d+ tests passed|skipped' })
  foreach ($h in ($hits | Select-Object -Last 12)) { '  ' + $h.ToString().Substring(0, [Math]::Min(300, $h.ToString().Length)) }
}
'FULL_RUNS_DONE failing_binaries=' + $bad
