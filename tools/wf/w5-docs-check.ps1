# W5-DOCS check: the documentation gate for slice w5-docs.
#
# Reads the ported pages under docs/ and checks them against the tree and
# against the built binary:
#
#   1. every `--flag` the pages mention exists in the source;
#   2. every `pz <command>` word the pages mention exists in the source;
#   3. every `/slash` command the pages document exists in the source;
#   4. every relative markdown link resolves to a file that exists;
#   5. no page links to pi's documentation as if it were pz's;
#   6. every flag `pz --help` prints is documented in docs/usage.md.
#
# The link checks run over every page under docs/. The command checks run over
# the ported pages, which are listed below: the other pages under docs/ are
# design notes and proofs, and they quote flags that belong to other tools.
#
# Prints one FAIL line per problem and a summary. Exit 0 only when everything
# passes. Run from the worktree root after `zig build`.
$ErrorActionPreference = 'Stop'

$root = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
$docsDir = Join-Path $root 'docs'
$srcDir = Join-Path $root 'src'
$exe = Join-Path $root 'zig-out\bin\pz.exe'

# The pages this slice wrote. The command checks run over these.
$portedPages = @(
    'compaction.md', 'containerization.md', 'custom-provider.md', 'development.md',
    'environment-variables.md', 'extensions.md', 'index.md', 'json.md',
    'keybindings.md', 'llama-cpp.md', 'mcp.md', 'models.md', 'packages.md',
    'prompt-templates.md', 'providers.md', 'quickstart.md', 'rpc-mode.md',
    'sdk.md', 'security.md', 'session-format.md', 'sessions.md', 'settings.md',
    'shell-aliases.md', 'skills.md', 'terminal-setup.md', 'termux.md',
    'themes.md', 'tools.md', 'tmux.md', 'tui.md', 'usage.md', 'windows.md'
)

$script:failures = 0
function Fail { param([string]$Msg) $script:failures++; Write-Output "FAIL $Msg" }

if (-not (Test-Path $exe)) {
    Write-Output "DOCS CHECK FAIL: missing $exe (run the build first)"
    exit 2
}
if (-not (Test-Path $docsDir)) {
    Write-Output "DOCS CHECK FAIL: missing $docsDir"
    exit 2
}

# ── The source is the authority ─────────────────────────────────────────────

$srcFiles = Get-ChildItem -Path $srcDir -Recurse -Filter *.zig -File
$srcText = ($srcFiles | ForEach-Object { [IO.File]::ReadAllText($_.FullName) }) -join "`n"

# Every `--flag` that appears in a string literal in the source.
$knownFlags = New-Object 'System.Collections.Generic.HashSet[string]'
foreach ($m in [regex]::Matches($srcText, '"(--[a-z][a-z0-9-]*)"')) {
    [void]$knownFlags.Add($m.Groups[1].Value)
}
foreach ($m in [regex]::Matches($srcText, '\.\{ "(--[a-z0-9-]+)"')) {
    [void]$knownFlags.Add($m.Groups[1].Value)
}

# The slash commands: the map in src/app/resources.zig is the authority.
$slashText = [IO.File]::ReadAllText((Join-Path $srcDir 'app\resources.zig'))
$knownSlash = New-Object 'System.Collections.Generic.HashSet[string]'
foreach ($m in [regex]::Matches($slashText, '\.\{ "([a-z][a-z0-9_-]*)", \.(@"[a-z_]+"|[a-z_]+) \}')) {
    [void]$knownSlash.Add($m.Groups[1].Value)
}

# The pages that document the built-in slash commands. The other pages name a
# slash command only to say that pz does not have it, or to name a prompt
# template the user would write, and neither is a built-in command.
$slashPages = @('usage.md', 'tui.md', 'sessions.md', 'quickstart.md',
    'skills.md', 'settings.md', 'keybindings.md', 'tools.md', 'security.md')

# The command words: the modes, the subcommands and the subcommand actions.
$knownCommands = New-Object 'System.Collections.Generic.HashSet[string]'
foreach ($w in @('tui', 'interactive', 'print', 'text', 'json', 'rpc',
        'update', 'install', 'remove', 'uninstall', 'list', 'config', 'mcp', 'auth',
        'print-api-key', 'print-bearer-token', 'check', 'approve')) {
    [void]$knownCommands.Add($w)
}

# Flags of other programs that a page may legitimately quote.
$foreignFlags = @('--noprofile', '--norc')

# ── The help text of the binary ─────────────────────────────────────────────

$helpText = & $exe --help 2>&1 | Out-String
if ($LASTEXITCODE -ne 0) {
    Fail "pz --help exited $LASTEXITCODE"
}

# ── The pages ───────────────────────────────────────────────────────────────

function Get-CodeRegions {
    param([string]$Text)
    $sb = New-Object Text.StringBuilder
    foreach ($m in [regex]::Matches($Text, '(?ms)^```[^\n]*\n(.*?)^```')) {
        [void]$sb.AppendLine($m.Groups[1].Value)
    }
    foreach ($m in [regex]::Matches($Text, '`([^`\n]+)`')) {
        [void]$sb.AppendLine($m.Groups[1].Value)
    }
    return $sb.ToString()
}

$pages = Get-ChildItem -Path $docsDir -Filter *.md -File | Sort-Object Name
Write-Output ("pages: {0}" -f $pages.Count)

$piHosts = @('pi.dev', 'github.com/badlogic/pi-mono', 'npmjs.com',
    'unpkg.com', 'jsdelivr.net', 'github.com/@earendil-works')

foreach ($page in $pages) {
    $text = [IO.File]::ReadAllText($page.FullName)
    $rel = 'docs/' + $page.Name
    $isPorted = $portedPages -contains $page.Name

    if ($isPorted) {
        $code = Get-CodeRegions $text

        # 1. Every `--flag` in the page exists in the source.
        foreach ($m in [regex]::Matches($text, '(?<![\w-])(--[a-z][a-z0-9-]*[a-z0-9]|--[a-z])(?![\w-])')) {
            $flag = $m.Groups[1].Value
            if ($foreignFlags -contains $flag) { continue }
            if (-not $knownFlags.Contains($flag)) {
                Fail "$rel mentions the flag $flag, which the source does not define"
            }
        }

        # 2. Every `pz <word>` at the start of a command names a known command.
        foreach ($m in [regex]::Matches($code, '(?m)^\s*pz ([a-z][a-z0-9-]*)(?![\w-])')) {
            $word = $m.Groups[1].Value
            if (-not $knownCommands.Contains($word)) {
                Fail "$rel mentions the command 'pz $word', which the source does not define"
            }
        }

        # 3. Every `/slash` command the page documents as a command exists.
        #    A `/name` that is followed by a colon is a resource command
        #    (`/skill:<name>`), not a built-in one. Only the pages that
        #    document the built-in set are checked.
        if ($slashPages -contains $page.Name) {
            foreach ($m in [regex]::Matches($code, '(?m)(?:^|\s)/([a-z][a-z0-9-]*)(?=\s|$)')) {
                $name = $m.Groups[1].Value
                if (-not $knownSlash.Contains($name)) {
                    Fail "$rel mentions the slash command /$name, which the source does not define"
                }
            }
        }
    }

    # 4. Every relative link resolves.
    foreach ($m in [regex]::Matches($text, '\]\(([^)\s]+)\)')) {
        $target = $m.Groups[1].Value
        if ($target -match '^[a-zA-Z][a-zA-Z0-9+.-]*:') { continue }   # a URL
        if ($target.StartsWith('#')) { continue }                       # an anchor
        $target = $target.Split('#')[0]
        if ($target -eq '') { continue }
        $resolved = Join-Path $docsDir $target
        if (-not (Test-Path $resolved)) {
            Fail "$rel links to $target, which does not exist"
        }
    }

    # 5. No link to pi's documentation.
    foreach ($m in [regex]::Matches($text, '\]\(([^)\s]+)\)')) {
        $target = $m.Groups[1].Value
        foreach ($piHost in $piHosts) {
            if ($target -like "*$piHost*") {
                Fail "$rel links to pi's documentation: $target"
            }
        }
        if ($target -match 'pi-coding-agent') {
            Fail "$rel links to pi's package: $target"
        }
    }
}

# 6. Every flag `pz --help` prints is documented in docs/usage.md.
$usageText = [IO.File]::ReadAllText((Join-Path $docsDir 'usage.md'))
$helpFlags = New-Object 'System.Collections.Generic.HashSet[string]'
foreach ($m in [regex]::Matches($helpText, '(?<![\w-])(--[a-z][a-z0-9-]*[a-z0-9]|--[a-z])(?![\w-])')) {
    [void]$helpFlags.Add($m.Groups[1].Value)
}
foreach ($flag in $helpFlags) {
    if ($usageText -notlike "*$flag*") {
        Fail "pz --help prints $flag, which docs/usage.md does not mention"
    }
}

if ($script:failures -gt 0) {
    Write-Output ("DOCS CHECK: {0} problem(s)" -f $script:failures)
    exit 1
}
Write-Output "DOCS CHECK PASS"
exit 0
