# W1-A per-test run on 245: runs each slice test by its exact name against every
# test binary that `zig build check` left in the zig cache, with a 120 s limit per
# run, so a hang names the test. One line per run goes to w1-auth-tests.log in the
# worktree. A name that is in no binary exits 0 with zero tests run, so read the tail.
$ErrorActionPreference = 'Continue'

$root = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
$log = Join-Path $root 'w1-auth-tests.log'
$bins = @(Get-ChildItem -Path (Join-Path $root '.zig-cache\o') -Recurse -Filter 'test.exe' -ErrorAction SilentlyContinue)

$names = @(
    'auth opens the subcommand at argv[0] or after global flags',
    'a flag value named auth is not the subcommand',
    'auth after a mode word or prompt keeps its old meaning',
    'isSubcommand only matches a leading auth token',
    'parse reads the print-api-key action and its provider',
    'parse reads the print-bearer-token action',
    'parse accepts the inlined --provider=VALUE form',
    'parse rejects a bare auth subcommand',
    'parse rejects an unknown auth action',
    'parse reports a missing provider distinctly from an empty one',
    'parse rejects duplicate providers and stray tokens',
    'run prints exactly the api key plus one newline',
    'run prints exactly the bearer token plus one newline',
    'run emits no trailing bytes past the newline',
    'run reports an unknown provider before anything is resolved',
    'run distinguishes a missing api key from a missing bearer token',
    'run treats a resolver empty key as no key',
    'run never resolves when the provider argument is missing',
    'render refuses a buffer that cannot hold the key and its newline',
    'Kind action words round-trip through the parser',
    'print-api-key prints the stored api key and nothing else',
    'print-bearer-token prints the stored OAuth access token and nothing else',
    'an expired OAuth token is refused, not printed',
    'an API key is not a bearer token and an OAuth token is not an API key',
    'an unknown provider is an error and prints nothing',
    'no HOME means no stored credential and no models.json',
    'a custom provider prints the literal models.json apiKey',
    'an apiKey that names an env var reads it through the injected lookup',
    'a !command apiKey runs through the runner, and a failing command is an error',
    'a bare ! apiKey and a !command that prints nothing each fail',
    'a stored credential wins over the models.json apiKey for the same name',
    'a corrupt auth file fails closed instead of printing a guess',
    'an oversized auth file is an error, not a fall-through to models.json',
    'a malformed models.json is an error, not an empty registry',
    'failure text names the provider and the reason',
    'failure text for the command and expiry cases',
    'lookup reads a variable named at run time and reports an unset one as null',
    'lookup reads a name longer than its buffer as unset',
    'utf16ToUtf8Bounded bounds the UTF-8 bytes, not the UTF-16 units',
    'runCmdTrimAlloc returns the output of a command that exits 0, trimmed at EOF',
    'runCmdTrimAlloc fails closed on output past the cap instead of returning a prefix',
    'runCmdTrimAlloc returns null for a command that exits non-zero'
)

Set-Content -Path $log -Value ('start ' + (Get-Date).ToString('s') + ' binaries=' + $bins.Count) -Encoding utf8
foreach ($name in $names) {
    foreach ($b in $bins) {
        $out = Join-Path $env:TEMP ('w1t-' + [guid]::NewGuid().ToString('N') + '.txt')
        $p = Start-Process -FilePath $b.FullName -ArgumentList ('--test-filter "' + $name + '"') -PassThru -WindowStyle Hidden -RedirectStandardOutput $out -RedirectStandardError ($out + '.err')
        if ($p.WaitForExit(120000)) {
            $rc = $p.ExitCode
        } else {
            Stop-Process -Id $p.Id -Force
            $rc = 'TIMEOUT'
        }
        $tail = (Get-Content -Path $out, ($out + '.err') -ErrorAction SilentlyContinue | Select-Object -Last 2) -join ' | '
        Add-Content -Path $log -Value ('rc={0} bin={1} test={2} tail={3}' -f $rc, $b.Name, $name, $tail) -Encoding utf8
        Remove-Item -Path $out, ($out + '.err') -ErrorAction SilentlyContinue
    }
}
$bad = @(Get-Content -Path $log | Where-Object { $_ -match '^rc=(?!0 )' })
Add-Content -Path $log -Value ('done ' + (Get-Date).ToString('s') + ' nonzero=' + $bad.Count) -Encoding utf8
Write-Output ('W1-AUTH TESTS: names=' + $names.Count + ' binaries=' + $bins.Count + ' nonzero=' + $bad.Count)
$bad | ForEach-Object { Write-Output $_ }
exit $bad.Count
