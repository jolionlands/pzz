# W1-A smoke run: drives zig-out\bin\pz.exe `auth` against a temp HOME that holds a
# mock credential store (.pz\auth.json) and a models.json. Checks exact stdout bytes,
# stderr text and exit codes. Prints one PASS/FAIL line per case. Exit 0 only when all pass.
$ErrorActionPreference = 'Stop'

$root = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
$exe = Join-Path $root 'zig-out\bin\pz.exe'
if (-not (Test-Path $exe)) {
    Write-Output "SMOKE FAIL: missing $exe (run the build action first)"
    exit 2
}

$sandbox = Join-Path $env:TEMP ('pzauth-smoke-' + [guid]::NewGuid().ToString('N'))
$homeDir = Join-Path $sandbox 'home'
New-Item -ItemType Directory -Force -Path (Join-Path $homeDir '.pz') | Out-Null
$utf8 = New-Object Text.UTF8Encoding $false

# A 5000-byte file: `!cmd /c type` on it prints more than the 4096-byte key cap.
$bigPath = Join-Path $sandbox 'big.txt'
[IO.File]::WriteAllText($bigPath, ('x' * 5000), $utf8)
$bigJson = $bigPath.Replace('\', '\\')

# google's token expired in 1970; anthropic's is valid until the year 2286.
[IO.File]::WriteAllText((Join-Path $homeDir '.pz\auth.json'),
    '{"openai":{"type":"api_key","key":"sk-smoke-stored-openai"},' +
    '"anthropic":{"type":"oauth","access":"oa-smoke-access","refresh":"r","expires":9999999999999},' +
    '"google":{"type":"oauth","access":"oa-smoke-expired","refresh":"r","expires":123}}',
    $utf8)
[IO.File]::WriteAllText((Join-Path $homeDir '.pz\models.json'),
    '{"acme":{"baseUrl":"https://api.acme.test/v1","api":"openai-completions","apiKey":"sk-smoke-literal-acme"},' +
    '"envk":{"baseUrl":"https://env.test/v1","api":"openai-completions","apiKey":"PZ_SMOKE_ACME_KEY"},' +
    '"unsetk":{"baseUrl":"https://unset.test/v1","api":"openai-completions","apiKey":"PZ_SMOKE_UNSET_VAR"},' +
    '"cmdk":{"baseUrl":"https://cmd.test/v1","api":"openai-completions","apiKey":"!cmd /c echo sk-smoke-cmd"},' +
    '"bare":{"baseUrl":"https://bare.test/v1","api":"openai-completions","apiKey":"!"},' +
    '"silent":{"baseUrl":"https://silent.test/v1","api":"openai-completions","apiKey":"!cmd /c rem"},' +
    '"big":{"baseUrl":"https://big.test/v1","api":"openai-completions","apiKey":"!cmd /c type ' + $bigJson + '"},' +
    '"openai":{"baseUrl":"https://proxy.test/v1","api":"openai-completions","apiKey":"sk-smoke-models-openai"}}',
    $utf8)

function Invoke-Pz {
    param([string[]]$PzArgs, [hashtable]$Env = @{})
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $exe
    $psi.Arguments = ($PzArgs -join ' ')
    $psi.UseShellExecute = $false
    $psi.RedirectStandardInput = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.EnvironmentVariables['HOME'] = $homeDir
    $psi.EnvironmentVariables['USERPROFILE'] = $homeDir
    foreach ($k in $Env.Keys) { $psi.EnvironmentVariables[$k] = $Env[$k] }
    $p = [System.Diagnostics.Process]::Start($psi)
    $p.StandardInput.Close()
    $ms = New-Object IO.MemoryStream
    $p.StandardOutput.BaseStream.CopyTo($ms)
    $err = $p.StandardError.ReadToEnd()
    $p.WaitForExit()
    [pscustomobject]@{
        Code   = $p.ExitCode
        Stdout = [Text.Encoding]::UTF8.GetString($ms.ToArray())
        Stderr = $err
    }
}

$script:failures = 0
$script:cases = 0
function Check {
    param([string]$Name, $Got, [int]$WantCode, [string]$WantOut, [string]$WantErr)
    $script:cases++
    $ok = ($Got.Code -eq $WantCode) -and ($Got.Stdout -ceq $WantOut)
    if ($WantCode -eq 0 -and $Got.Stderr -ne '') { $ok = $false }
    if ($WantErr -ne '') { $ok = $ok -and ($Got.Stderr -like "*$WantErr*") }
    if ($ok) {
        Write-Output "PASS $Name"
    } else {
        $script:failures++
        Write-Output ("FAIL {0}: code={1} (want {2}) stdout=[{3}] stderr=[{4}]" -f $Name, $Got.Code, $WantCode, $Got.Stdout, $Got.Stderr)
    }
}

$nl = "`n"
Write-Output "exe: $exe"
Write-Output "home: $homeDir"

Check 'print-api-key prints the stored key only' `
    (Invoke-Pz @('auth', 'print-api-key', '--provider', 'openai')) 0 ('sk-smoke-stored-openai' + $nl) ''
Check 'print-bearer-token prints the stored OAuth token only' `
    (Invoke-Pz @('auth', 'print-bearer-token', '--provider', 'anthropic')) 0 ('oa-smoke-access' + $nl) ''
Check 'print-bearer-token refuses an expired OAuth token (exit 1, nothing on stdout)' `
    (Invoke-Pz @('auth', 'print-bearer-token', '--provider', 'google')) 1 '' 'has expired'
Check 'global flag before the subcommand' `
    (Invoke-Pz @('--no-config', 'auth', 'print-api-key', '--provider', 'openai')) 0 ('sk-smoke-stored-openai' + $nl) ''
Check 'models.json literal apiKey' `
    (Invoke-Pz @('auth', 'print-api-key', '--provider', 'acme')) 0 ('sk-smoke-literal-acme' + $nl) ''
Check 'models.json env-name apiKey reads the environment' `
    (Invoke-Pz @('auth', 'print-api-key', '--provider', 'envk') @{ PZ_SMOKE_ACME_KEY = 'sk-smoke-from-env' }) 0 ('sk-smoke-from-env' + $nl) ''
Check 'stored api key wins over the models.json apiKey for the same name' `
    (Invoke-Pz @('auth', 'print-api-key', '--provider', 'openai')) 0 ('sk-smoke-stored-openai' + $nl) ''
Check 'models.json !command apiKey runs the command and prints its output' `
    (Invoke-Pz @('auth', 'print-api-key', '--provider', 'cmdk')) 0 ('sk-smoke-cmd' + $nl) ''
Check 'models.json env-name apiKey that is unset exits 1 with the apiKey message' `
    (Invoke-Pz @('auth', 'print-api-key', '--provider', 'unsetk')) 1 '' 'names an environment variable that is unset or empty'
Check 'models.json bare ! apiKey exits 1 with its own message' `
    (Invoke-Pz @('auth', 'print-api-key', '--provider', 'bare')) 1 '' "a bare '!' with no command"
Check '!command that prints nothing exits 1 with its own message' `
    (Invoke-Pz @('auth', 'print-api-key', '--provider', 'silent')) 1 '' 'printed no key'
Check '!command output past the 4096-byte cap fails closed (no partial key)' `
    (Invoke-Pz @('auth', 'print-api-key', '--provider', 'big')) 1 '' 'printed more than 4096 bytes'
Check 'bearer token for a models.json-only provider exits 1' `
    (Invoke-Pz @('auth', 'print-bearer-token', '--provider', 'cmdk')) 1 '' 'no OAuth token stored'
Check 'unknown provider exits 1 with an error on stderr only' `
    (Invoke-Pz @('auth', 'print-api-key', '--provider', 'nope')) 1 '' 'unknown provider "nope"'
Check 'bearer token for an api-key-only provider exits 1' `
    (Invoke-Pz @('auth', 'print-bearer-token', '--provider', 'openai')) 1 '' 'no OAuth token stored'
Check 'missing --provider is a usage error (exit 2)' `
    (Invoke-Pz @('auth', 'print-api-key')) 2 '' '--provider <name> is required'
Check 'a parse error before auth (--max-turns x) keeps stdout empty' `
    (Invoke-Pz @('--max-turns', 'x', 'auth', 'print-api-key', '--provider', 'openai')) 1 '' 'parse arguments failed'
Check 'an unknown flag before auth keeps stdout empty' `
    (Invoke-Pz @('--bogus', 'auth', 'print-api-key', '--provider', 'openai')) 1 '' 'parse arguments failed'
Check 'a global --provider before auth is a usage error (exit 2, stdout empty)' `
    (Invoke-Pz @('--provider', 'openai', 'auth', 'print-api-key')) 2 '' 'go after the action'
Check '--list-models with a search still lists (flag value stays a search)' `
    (Invoke-Pz @('--list-models', 'auth')) 0 ('No models match "auth".' + $nl) ''

Write-Output ("SMOKE: {0}/{1} passed" -f ($script:cases - $script:failures), $script:cases)
if ($script:failures -gt 0) { exit 1 } else { exit 0 }
