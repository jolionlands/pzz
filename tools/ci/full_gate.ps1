# Full gate with a record (plan P2.2), Windows side. The POSIX twin is full_gate.sh; both write
# the same record and judge it by the same rules.
#
# Runs the whole test suite once in a tree and writes a gate record: a small JSON file that says
# what was tested (the git tree), where, how many tests ran, and whether the gate is green. The
# install script (tools/install/install-laptop.ps1) refuses a commit without a green record
# from each gate host.
#
# The gate is red when
#   - the build exits with anything but 0, or a test failed, crashed or leaked;
#   - the log has no "Build Summary" line with a test count, or its counts do not add up;
#   - fewer tests ran than in the baseline and no -Reason says why;
#   - there is no baseline to compare with.
#
# A tree on a gate host is usually an extracted `git archive`, without git. Then -Tree names the
# git tree, and -Archive names the tar it was extracted from: its sha256 and the commit that git
# wrote into its header go into the record, so the installing side can make the same archive
# again and see that this is what was tested.
#
#   full_gate.ps1 -Source C:\pz\trees\b2 -Zig C:\pz\zig-0.17.0\zig.exe -GitHash dev -Tree <40 hex> -Archive C:\pz\trees\b2.tar
#   full_gate.ps1 -FromLog C:\pz\integ-logs\b2.log -ExitCode 0 -Tree <40 hex> -Archive ... -Out C:\pz\gates
#
# -FromLog writes the record for a run that already happened (for example one started through a
# scheduled task); -ExitCode is that run's exit code, or the word timeout.
#
# Exit: 0 green, 1 red (the record is written either way), 2 the gate could not be run.
# Windows PowerShell 5.1 and later.
param(
    [string]$Source = '',
    [string]$Zig = 'zig',
    [string]$GitHash = '',
    [string]$Tree = '',
    [string]$Commit = '',
    [string]$Archive = '',
    [string]$Out = '',
    [string]$Log = '',
    [string]$Baseline = '',
    [int]$BaselineExecuted = -1,
    [string[]]$Reason = @(),
    [int]$TimeoutSec = 2400,
    [int]$Jobs = 0,
    [string]$FromLog = '',
    [string]$ExitCode = '',
    [string]$Platform = '',
    [string]$HostName = '',
    [string]$ZigVersion = '',
    [string]$Started = '',
    [string]$Finished = ''
)
$ErrorActionPreference = 'Stop'

function Stop-Gate([string]$Message) {
    [Console]::Error.WriteLine("full_gate: $Message")
    exit 2
}

function Get-Now { (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ') }

# Text that goes into the record has to be one printable line.
function Assert-Plain([string]$Name, [string]$Value) {
    if ($Value -match '[\x00-\x1f\x7f]') { Stop-Gate "$Name may not hold control characters" }
}

function ConvertTo-JsonString([string]$Text) {
    '"' + $Text.Replace('\', '\\').Replace('"', '\"') + '"'
}

function ConvertTo-JsonList([string[]]$Items) {
    '[' + ((@($Items) | ForEach-Object { ConvertTo-JsonString $_ }) -join ', ') + ']'
}

function Test-Green([string]$Path) {
    [System.IO.File]::ReadAllText($Path) -match '"verdict"\s*:\s*"green"'
}

function Get-Sha256([string]$Path) {
    (Get-FileHash -Algorithm SHA256 -LiteralPath $Path).Hash.ToLowerInvariant()
}

if (-not $Platform) {
    $arch = switch ($env:PROCESSOR_ARCHITECTURE) { 'AMD64' { 'x86_64' } 'ARM64' { 'aarch64' } default { "$env:PROCESSOR_ARCHITECTURE".ToLowerInvariant() } }
    $Platform = "windows-$arch"
}
if (-not $HostName) { $HostName = $env:COMPUTERNAME }
if ($Baseline -and $BaselineExecuted -ge 0) { Stop-Gate 'give -Baseline or -BaselineExecuted, not both' }

# --- the archive the tree came from ----------------------------------------------------------

$archiveSha = ''
if ($Archive) {
    if (-not (Test-Path -LiteralPath $Archive -PathType Leaf)) { Stop-Gate "no such archive: $Archive" }
    $Archive = (Resolve-Path -LiteralPath $Archive).Path
    # `git archive` of a commit starts with a pax header that holds "comment=<commit>".
    $stream = [System.IO.File]::OpenRead($Archive)
    try {
        $head = New-Object byte[] 1024
        $read = $stream.Read($head, 0, $head.Length)
    } finally { $stream.Dispose() }
    $text = [System.Text.Encoding]::ASCII.GetString($head, 0, $read)
    if ($text -notmatch 'comment=([0-9a-f]{40})') { Stop-Gate "the archive does not name a commit in its header (make it with: git archive --format=tar <commit>): $Archive" }
    $named = $Matches[1]
    if ($Commit -and $Commit -ne $named) { Stop-Gate "-Commit is $Commit, the archive was made from $named" }
    $Commit = $named
    $archiveSha = Get-Sha256 $Archive
}

# --- the run ---------------------------------------------------------------------------------

$exitNumber = 0
$timedOut = $false
if ($FromLog) {
    if (-not (Test-Path -LiteralPath $FromLog -PathType Leaf)) { Stop-Gate "no such log: $FromLog" }
    if ($ExitCode -eq 'timeout') { $timedOut = $true; $exitNumber = -1 }
    elseif ($ExitCode -match '^-?\d+$') { $exitNumber = [int]$ExitCode }
    else { Stop-Gate "-FromLog needs -ExitCode with the build's exit code, or the word timeout" }
    if (-not $Out) { Stop-Gate '-FromLog needs -Out' }
    $Log = $FromLog
    if (-not $Finished) { $Finished = Get-Now }
    if (-not $Started) { $Started = $Finished }
} else {
    if (-not $Source) { $Source = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path }
    if (-not (Test-Path -LiteralPath (Join-Path $Source 'build.zig'))) { Stop-Gate "no build.zig in $Source" }
    if (-not $GitHash) { Stop-Gate 'a run needs -GitHash (it is passed to the build as -Dgit-hash)' }
    if (-not $Out) { $Out = Join-Path $Source 'docs\gates' }
    if (-not $Log) { $Log = Join-Path ([System.IO.Path]::GetTempPath()) ("full_gate-{0}.log" -f ([Guid]::NewGuid().ToString('N'))) }
    try { $ZigVersion = (& $Zig version | Select-Object -First 1) } catch { Stop-Gate "cannot run $Zig" }
    if (-not $ZigVersion) { Stop-Gate "cannot run $Zig" }
    $arguments = "build test -Dgit-hash=$GitHash --summary all"
    if ($Jobs -gt 0) { $arguments = "build test -Dgit-hash=$GitHash -j$Jobs --summary all" }
    $Started = Get-Now
    [Console]::Error.WriteLine("full_gate: zig $arguments in $Source, log $Log")
    $process = Start-Process -FilePath $Zig -ArgumentList $arguments -WorkingDirectory $Source -NoNewWindow -PassThru `
        -RedirectStandardOutput "$Log.out" -RedirectStandardError $Log
    $null = $process.Handle # Windows PowerShell 5.1: without a cached handle ExitCode reads back empty.
    if ($process.WaitForExit($TimeoutSec * 1000)) {
        $exitNumber = $process.ExitCode
    } else {
        # End what is still running, by process id, the whole tree.
        & taskkill.exe /PID $process.Id /T /F | Out-Null
        $timedOut = $true
        $exitNumber = -1
    }
    $Finished = Get-Now
}
if ($Tree -notmatch '^[0-9a-f]{40}$') { Stop-Gate '-Tree needs the 40-digit git tree of what was tested' }
if ($Commit -and $Commit -notmatch '^[0-9a-f]{40}$') { Stop-Gate '-Commit needs the 40-digit commit' }
if ($Platform -match '[/\\ ]') { Stop-Gate '-Platform may not hold a slash or a space' }
Assert-Plain '-Platform' $Platform
Assert-Plain '-HostName' $HostName
Assert-Plain '-GitHash' $GitHash
Assert-Plain '-ZigVersion' $ZigVersion
Assert-Plain '-Started' $Started
Assert-Plain '-Finished' $Finished
foreach ($item in $Reason) {
    Assert-Plain '-Reason' $item
    if (-not $item.Trim()) { Stop-Gate '-Reason may not be empty' }
}
$null = New-Item -ItemType Directory -Force -Path $Out
# .NET reads relative paths against the process's folder, which need not be PowerShell's.
$Out = (Resolve-Path -LiteralPath $Out).Path
$Log = (Resolve-Path -LiteralPath $Log).Path
$commandLine = "zig build test -Dgit-hash=$GitHash --summary all"

# --- what the log says -----------------------------------------------------------------------

$lines = [System.IO.File]::ReadAllLines($Log)
$summaryAt = -1
for ($i = 0; $i -lt $lines.Count; $i++) { if ($lines[$i].StartsWith('Build Summary:')) { $summaryAt = $i } }
$haveSummary = $false
$passed = 0; $total = 0; $skipped = 0; $failed = 0
# What the summary counts besides passed and skipped, in its own words: "1 failed", "1 crashed".
$notOk = @()
if ($summaryAt -ge 0 -and $lines[$summaryAt] -match '(\d+)/(\d+) tests passed(.*)$') {
    $haveSummary = $true
    $passed = [int]$Matches[1]; $total = [int]$Matches[2]
    $rest = $Matches[3]
    if ($rest -match '\((.*)\)') {
        foreach ($part in ($Matches[1] -split ',')) {
            if ($part -notmatch '^\s*(\d+) (.+?)\s*$') { continue }
            $count = [int]$Matches[1]
            $word = $Matches[2]
            switch ($word) {
                'skipped' { $skipped = $count }
                # A test that leaked has also passed or failed: it is named, not added.
                'leaked' { $notOk += "$count tests leaked" }
                default { $failed += $count; $notOk += "$count tests $word" }
            }
        }
    }
}
$executed = $total - $skipped

# The step tree follows the summary line; a failing run also prints its test lines before it.
$binaries = @()
$binariesPass = 0; $binariesTotal = 0
for ($i = $summaryAt + 1; $summaryAt -ge 0 -and $i -lt $lines.Count; $i++) {
    $line = $lines[$i]
    if ($line -notmatch 'run test.*\d pass') { continue }
    $p = 0; $s = 0; $f = 0; $t = 0
    if ($line -match '(\d+) pass') { $p = [int]$Matches[1] }
    if ($line -match '(\d+) skip') { $s = [int]$Matches[1] }
    if ($line -match '(\d+) fail') { $f = [int]$Matches[1] }
    if ($line -match '\((\d+) total\)') { $t = [int]$Matches[1] }
    # Whatever is neither passed nor skipped (failed, crashed, ...) counts as failed.
    if ($t -gt 0) { $f = $t - $p - $s }
    $binaries += "{`"pass`": $p, `"skip`": $s, `"fail`": $f, `"total`": $t}"
    $binariesPass += $p; $binariesTotal += $t
}

# --- the baseline ----------------------------------------------------------------------------

$baselineRecord = ''
if (-not $Baseline -and $BaselineExecuted -lt 0) {
    # Record names carry the finish time, so the last name is the newest record.
    $candidates = @(Get-ChildItem -LiteralPath $Out -Filter "$Platform-*.json" -File | Sort-Object Name -Descending)
    foreach ($candidate in $candidates) {
        if (Test-Green $candidate.FullName) { $Baseline = $candidate.FullName; break }
    }
}
if ($Baseline) {
    if (-not (Test-Path -LiteralPath $Baseline -PathType Leaf)) { Stop-Gate "no such baseline record: $Baseline" }
    $Baseline = (Resolve-Path -LiteralPath $Baseline).Path
    if (-not (Test-Green $Baseline)) { Stop-Gate "the baseline record is not green: $Baseline" }
    if ([System.IO.File]::ReadAllText($Baseline) -notmatch '"tests_executed"\s*:\s*(\d+)') { Stop-Gate "the baseline record has no tests_executed: $Baseline" }
    $BaselineExecuted = [int]$Matches[1]
    $baselineRecord = Split-Path -Leaf $Baseline
}

# --- the verdict -----------------------------------------------------------------------------

$problems = @()
if ($timedOut) { $problems += "the run did not end in its time and was ended" }
elseif ($exitNumber -ne 0) { $problems += "the build exited with $exitNumber" }
if (-not $haveSummary) {
    $problems += 'the log has no Build Summary line with a test count'
} else {
    $problems += $notOk
    if ($passed + $skipped + $failed -ne $total) { $problems += "the summary does not add up: $passed passed, $skipped skipped, $failed failed of $total" }
    if ($binariesTotal -ne $total -or $binariesPass -ne $passed) { $problems += "the test binaries add up to $binariesPass passed of $binariesTotal, the summary says $passed of $total" }
    if ($BaselineExecuted -lt 0) {
        $problems += 'no baseline: pass -Baseline or -BaselineExecuted'
    } elseif ($executed -lt $BaselineExecuted -and @($Reason).Count -eq 0) {
        $problems += "$($BaselineExecuted - $executed) fewer tests ran than in the baseline ($executed against $BaselineExecuted) and no -Reason says why"
    }
}
$verdict = if ($problems.Count -eq 0) { 'green' } else { 'red' }

$baselineText = if ($BaselineExecuted -lt 0) { 'null' } else { "$BaselineExecuted" }
$stamp = $Finished.Replace(':', '').Replace('-', '')
$record = Join-Path $Out ("{0}-{1}-{2}.json" -f $Platform, $stamp, $Tree.Substring(0, 12))
$body = @(
    '{'
    '  "schema": 1,'
    "  `"verdict`": `"$verdict`","
    "  `"platform`": $(ConvertTo-JsonString $Platform),"
    "  `"host`": $(ConvertTo-JsonString $HostName),"
    "  `"tree`": `"$Tree`","
    "  `"commit`": `"$Commit`","
    "  `"git_hash`": $(ConvertTo-JsonString $GitHash),"
    "  `"archive_sha256`": `"$archiveSha`","
    "  `"zig`": $(ConvertTo-JsonString $ZigVersion),"
    "  `"command`": $(ConvertTo-JsonString $commandLine),"
    "  `"started`": $(ConvertTo-JsonString $Started),"
    "  `"finished`": $(ConvertTo-JsonString $Finished),"
    "  `"exit`": $exitNumber,"
    "  `"tests_passed`": $passed,"
    "  `"tests_skipped`": $skipped,"
    "  `"tests_failed`": $failed,"
    "  `"tests_total`": $total,"
    "  `"tests_executed`": $executed,"
    "  `"binaries`": [$($binaries -join ', ')],"
    "  `"baseline_record`": $(ConvertTo-JsonString $baselineRecord),"
    "  `"baseline_executed`": $baselineText,"
    "  `"reasons`": $(ConvertTo-JsonList $Reason),"
    "  `"problems`": $(ConvertTo-JsonList $problems),"
    "  `"log_sha256`": `"$(Get-Sha256 $Log)`""
    '}'
) -join "`n"
[System.IO.File]::WriteAllText($record, $body + "`n", (New-Object System.Text.UTF8Encoding($false)))

$baselineShown = if ($BaselineExecuted -lt 0) { 'none' } else { "$BaselineExecuted" }
Write-Output "full_gate: ${verdict}: $passed passed, $skipped skipped, $failed failed of $total; baseline executed $baselineShown; record $record"
foreach ($problem in $problems) { Write-Output "full_gate: red: $problem" }
if ($verdict -eq 'green') { exit 0 } else { exit 1 }
