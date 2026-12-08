# Headless smoke for models.json providers and --api-key (w1-wire-r2).
# A temp HOME holds ~/.pz/models.json with a custom openai-completions provider
# aimed at the loopback mock. pz runs twice: once with --api-key (the flag must
# win) and once without (the models.json apiKey must be sent). Keys are compared
# against the mock log and must never appear in pz's own output.
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
$pz = Join-Path $root 'zig-out\bin\pz.exe'
if (-not (Test-Path $pz)) { Write-Output 'SMOKE_FAIL pz.exe missing; run the build action first'; exit 2 }

$work = Join-Path $env:TEMP ('pz-w1-wire-r2-smoke-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
$homeDir = Join-Path $work 'home'
New-Item -ItemType Directory -Force -Path (Join-Path $homeDir '.pz') | Out-Null
$port = 18761
$mockLog = Join-Path $work 'mock.log'
$modelsKey = 'sk-models-json-key'
$flagKey = 'sk-cli-flag-key'
$models = '{"mock":{"baseUrl":"http://127.0.0.1:' + $port + '/v1","api":"openai-completions","apiKey":"' + $modelsKey + '","headers":{"X-Org":"acme"},"models":[{"id":"mock-model"}]}}'
[IO.File]::WriteAllText((Join-Path $homeDir '.pz\models.json'), $models, (New-Object System.Text.UTF8Encoding($false)))

$mockScript = Join-Path $PSScriptRoot 'w1-wire-r2-mock.ps1'
$mock = Start-Process powershell -PassThru -WindowStyle Hidden -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $mockScript, '-Port', "$port", '-Log', $mockLog, '-Requests', '2')
# Let the mock start listening; a probe connection here would count as a request.
Start-Sleep -Seconds 3

$env:HOME = $homeDir
$env:USERPROFILE = $homeDir
$failures = @()
try {
    $runs = @(
        @{ Name = 'flag'; Args = @('--print', 'ping', '--no-session', '--provider', 'mock', '--model', 'mock-model', '--api-key', $flagKey); Want = "Bearer $flagKey" },
        @{ Name = 'models'; Args = @('--print', 'ping', '--no-session', '--provider', 'mock', '--model', 'mock-model'); Want = "Bearer $modelsKey" }
    )
    foreach ($run in $runs) {
        $outFile = Join-Path $work ($run.Name + '.out')
        $errFile = Join-Path $work ($run.Name + '.err')
        $p = Start-Process -FilePath $pz -ArgumentList $run.Args -WorkingDirectory $root -RedirectStandardOutput $outFile -RedirectStandardError $errFile -PassThru -Wait -WindowStyle Hidden
        $out = if (Test-Path $outFile) { Get-Content $outFile -Raw } else { '' }
        $err = if (Test-Path $errFile) { Get-Content $errFile -Raw } else { '' }
        Write-Output ('RUN ' + $run.Name + ' exit=' + $p.ExitCode + ' stdout=' + $out.Trim())
        if ($p.ExitCode -ne 0) { $failures += ($run.Name + ' exit ' + $p.ExitCode) }
        if ($out -notmatch 'pong-from-mock') { $failures += ($run.Name + ' no pong in stdout') }
        foreach ($secret in @($flagKey, $modelsKey)) {
            if (($out + $err) -match [regex]::Escape($secret)) { $failures += ($run.Name + ' echoed a key') }
        }
    }
    $log = if (Test-Path $mockLog) { Get-Content $mockLog } else { @() }
    Write-Output '--- mock log ---'
    $log | ForEach-Object { Write-Output $_ }
    $lines = @($log | Where-Object { $_ -match '^REQ POST /v1/chat/completions HTTP/1\.1' })
    if ($lines.Count -ne 2) { $failures += ('mock saw ' + $lines.Count + ' chat requests, want 2') }
    if ($lines.Count -ge 1 -and $lines[0] -notmatch [regex]::Escape("auth=Bearer $flagKey")) { $failures += '--api-key did not win' }
    if ($lines.Count -ge 2 -and $lines[1] -notmatch [regex]::Escape("auth=Bearer $modelsKey")) { $failures += 'models.json apiKey not sent' }
    if (@($log | Where-Object { $_ -match 'x-org=acme' }).Count -ne 2) { $failures += 'declared x-org header missing' }
} finally {
    if ($mock -and -not $mock.HasExited) { Stop-Process -Id $mock.Id -Force -ErrorAction SilentlyContinue }
    $env:HOME = $null
    $env:USERPROFILE = $null
}

if ($failures.Count -eq 0) { Write-Output 'SMOKE_OK models.json custom provider, --api-key precedence, declared header' ; exit 0 }
Write-Output ('SMOKE_FAIL ' + ($failures -join '; '))
exit 1
