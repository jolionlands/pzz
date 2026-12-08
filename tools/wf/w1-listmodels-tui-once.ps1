# Runs `pz --offline` once with a single command on stdin and stops it after -Seconds.
# The TUI takes one input line and then keeps running, so a run cannot end on its own.
# Output goes to zig-out\smoke-tui-once.txt. Used by smoke step 14 of slice w1-listmodels.
param(
    [Parameter(Mandatory = $true)][string]$Line,
    [int]$Seconds = 15
)
$in = "zig-out\smoke-tui-in.txt"
$out = "zig-out\smoke-tui-once.txt"
$err = "zig-out\smoke-tui-once.err"
[IO.File]::WriteAllText((Join-Path (Get-Location) $in), $Line + "`r`n", [Text.Encoding]::ASCII)
$p = Start-Process -FilePath "zig-out\bin\pz.exe" -ArgumentList "--offline" -RedirectStandardInput $in -RedirectStandardOutput $out -RedirectStandardError $err -PassThru -WindowStyle Hidden
if ($p.WaitForExit($Seconds * 1000)) {
    "TUI_EXIT rc=$($p.ExitCode) line=$Line"
} else {
    Stop-Process -Id $p.Id -Force
    "TUI_STOPPED pid=$($p.Id) after ${Seconds}s line=$Line"
}
