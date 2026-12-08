//! Fail-closed shell subset for Plan. This is an execution guard, not a shell rewriter.
const std = @import("std");
pub const Shell = enum { posix, powershell };

pub fn isReadOnly(command: []const u8, shell: Shell) bool {
    var parsed: Parsed = .{};
    if (!tokenize(command, shell, &parsed)) return false;
    if (parsed.count == 0 or parsed.tokens[0].quoted) return false;
    const args = parsed.tokens[1..parsed.count];
    return switch (shell) {
        .posix => posix(parsed.tokens[0].text, args),
        .powershell => powershell(parsed.tokens[0].text, args),
    };
}

const Token = struct { text: []const u8, quoted: bool };
const Parsed = struct {
    buf: [8192]u8 = undefined,
    tokens: [128]Token = undefined,
    used: usize = 0,
    count: usize = 0,
};

// Only whole-token quotes are accepted. No concatenation, escaping, expansion,
// pipelines, redirects, comments or shell statements are admitted. Quoted glob
// patterns remain literal shell arguments and are interpreted only by the
// admitted read utility. The intentionally bounded parser never allocates.
fn tokenize(raw: []const u8, shell: Shell, out: *Parsed) bool {
    if (raw.len > out.buf.len or !std.unicode.utf8ValidateSlice(raw)) return false;
    if (shell == .powershell and !plainPsUnicode(raw)) return false;
    for (raw) |c| switch (c) {
        0...8, 10...31, 127, ';', '|', '&', '<', '>', '$', '`' => return false,
        else => {},
    };
    var cursor: usize = 0;
    while (cursor < raw.len) {
        while (cursor < raw.len and (raw[cursor] == ' ' or raw[cursor] == '\t')) : (cursor += 1) {}
        if (cursor == raw.len) break;
        if (out.count == out.tokens.len) return false;
        const start = out.used;
        const quote: ?u8 = switch (raw[cursor]) {
            '\'', '"' => raw[cursor],
            else => null,
        };
        if (quote) |q| {
            cursor += 1;
            var closed = false;
            while (cursor < raw.len) {
                const c = raw[cursor];
                if (c == q) {
                    if (shell == .powershell and q == '\'' and cursor + 1 < raw.len and raw[cursor + 1] == '\'') {
                        out.buf[out.used] = q;
                        out.used += 1;
                        cursor += 2;
                        continue;
                    }
                    cursor += 1;
                    closed = true;
                    break;
                }
                if (shell == .posix and c == '\\') return false;
                out.buf[out.used] = c;
                out.used += 1;
                cursor += 1;
            }
            if (!closed or (cursor < raw.len and raw[cursor] != ' ' and raw[cursor] != '\t')) return false;
        } else {
            while (cursor < raw.len and raw[cursor] != ' ' and raw[cursor] != '\t') : (cursor += 1) {
                const c = raw[cursor];
                switch (c) {
                    '\'', '"', '*', '?', '[', ']', '{', '}', '(', ')', '~', '#', '!' => return false,
                    '\\' => if (shell == .posix) return false,
                    '@' => if (shell == .powershell) return false,
                    else => {},
                }
                out.buf[out.used] = c;
                out.used += 1;
            }
        }
        const value = out.buf[start..out.used];
        if (shell == .powershell and std.mem.indexOf(u8, value, "::") != null) return false;
        out.tokens[out.count] = .{ .text = value, .quoted = quote != null };
        out.count += 1;
    }
    return true;
}

// PowerShell recognizes additional Unicode whitespace, quotes and dashes as
// syntax. Keep international filenames but reject these ambiguous lexemes even
// inside quotes, rather than accidentally treating an option or newline as data.
fn plainPsUnicode(raw: []const u8) bool {
    var at: usize = 0;
    while (at < raw.len) {
        const len = std.unicode.utf8ByteSequenceLength(raw[at]) catch return false;
        const cp = std.unicode.utf8Decode(raw[at..][0..len]) catch return false;
        switch (cp) {
            0x80...0x9f, 0xa0, 0x1680, 0x180e, 0x2000...0x202f, 0x205f, 0x2060...0x206f, 0x2212, 0x3000, 0xfeff => return false,
            else => {},
        }
        at += len;
    }
    return true;
}

const Cmd = enum { pwd, ls, cat, head, tail, wc, grep, rg, find, stat, uname, whoami };
const commands = std.StaticStringMap(Cmd).initComptime(.{
    .{ "pwd", .pwd },   .{ "ls", .ls },     .{ "cat", .cat },     .{ "head", .head },
    .{ "tail", .tail }, .{ "wc", .wc },     .{ "grep", .grep },   .{ "rg", .rg },
    .{ "find", .find }, .{ "stat", .stat }, .{ "uname", .uname }, .{ "whoami", .whoami },
});
const Value = enum { flag, text, path, number, color, devices, directories, invalid };

fn posix(name: []const u8, args: []const Token) bool {
    const cmd = commands.get(name) orelse return false;
    if (cmd == .find) return find(args);
    var ended = false;
    var no_config = false;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i].text;
        if (!ended and std.mem.eql(u8, arg, "--")) {
            ended = true;
            continue;
        }
        if (ended or arg.len == 0 or arg[0] != '-' or std.mem.eql(u8, arg, "-")) {
            if (cmd == .pwd or cmd == .uname or cmd == .whoami) return false;
            continue;
        }
        if (std.mem.startsWith(u8, arg, "--")) {
            const eq = std.mem.indexOfScalar(u8, arg, '=');
            const option = arg[0 .. eq orelse arg.len];
            const kind = longOption(cmd, option);
            if (kind == .invalid) return false;
            if (kind == .flag) {
                if (eq != null) return false;
            } else {
                const value = if (eq) |n| arg[n + 1 ..] else blk: {
                    i += 1;
                    if (i == args.len) return false;
                    break :blk args[i].text;
                };
                if (!validValue(kind, value)) return false;
            }
            if (cmd == .rg and std.mem.eql(u8, option, "--no-config")) no_config = true;
            continue;
        }
        var at: usize = 1;
        while (at < arg.len) : (at += 1) {
            const kind = shortOption(cmd, arg[at]);
            if (kind == .invalid) return false;
            if (kind == .flag) continue;
            const value = if (at + 1 < arg.len) arg[at + 1 ..] else blk: {
                i += 1;
                if (i == args.len) return false;
                break :blk args[i].text;
            };
            if (!validValue(kind, value)) return false;
            break;
        }
    }
    // RIPGREP_CONFIG_PATH may otherwise enable a user-configured preprocessor.
    // Git is absent from the command table: its read verbs can refresh the index,
    // invoke fsmonitor/pagers/diff helpers, or execute repository configuration.
    return cmd != .rg or no_config;
}

fn shortOption(cmd: Cmd, c: u8) Value {
    return switch (cmd) {
        .pwd => switch (c) {
            'L', 'P' => .flag,
            else => .invalid,
        },
        .ls => if (std.mem.indexOfScalar(u8, "laAhFdprRStU1ngGioBvs", c) != null) .flag else .invalid,
        .cat => if (std.mem.indexOfScalar(u8, "AbenstuvET", c) != null) .flag else .invalid,
        .head, .tail => switch (c) {
            'n', 'c' => .number,
            'q', 'v' => .flag,
            else => .invalid,
        },
        .wc => if (std.mem.indexOfScalar(u8, "clmwL", c) != null) .flag else .invalid,
        .grep => switch (c) {
            'n', 'F', 'H', 'h', 'i', 'I', 'l', 'L', 'r', 'R', 's', 'c', 'v', 'w', 'x', 'o', 'E', 'G', 'z', 'Z', 'q', 'a', 'b' => .flag,
            'e', 'f' => .text,
            'A', 'B', 'C', 'm' => .number,
            else => .invalid,
        },
        .rg => switch (c) {
            'n', 'F', 'H', 'i', 'I', 'l', 'L', 's', 'S', 'c', 'v', 'w', 'x', 'o', 'U', 'q', 'a', 'b', 'u' => .flag,
            'g', 't', 'T', 'e', 'f' => .text,
            'A', 'B', 'C', 'm' => .number,
            else => .invalid,
        },
        .stat => switch (c) {
            'L', 'f', 't' => .flag,
            'c' => .text,
            else => .invalid,
        },
        .uname => if (std.mem.indexOfScalar(u8, "asnrvmpio", c) != null) .flag else .invalid,
        .find, .whoami => .invalid,
    };
}

fn longOption(cmd: Cmd, option: []const u8) Value {
    // Sorting the explicit 27-option ripgrep map exceeds the default comptime
    // budget. This quota affects table construction only, never execution.
    @setEvalBranchQuota(5000);
    return switch (cmd) {
        .pwd => (std.StaticStringMap(Value).initComptime(.{ .{ "--logical", .flag }, .{ "--physical", .flag } })).get(option) orelse .invalid,
        .ls => (std.StaticStringMap(Value).initComptime(.{
            .{ "--all", .flag },            .{ "--almost-all", .flag },      .{ "--directory", .flag }, .{ "--recursive", .flag },
            .{ "--human-readable", .flag }, .{ "--numeric-uid-gid", .flag }, .{ "--color", .color },
        })).get(option) orelse .invalid,
        .cat => (std.StaticStringMap(Value).initComptime(.{
            .{ "--number", .flag },    .{ "--number-nonblank", .flag }, .{ "--show-all", .flag },
            .{ "--show-ends", .flag }, .{ "--show-tabs", .flag },       .{ "--squeeze-blank", .flag },
        })).get(option) orelse .invalid,
        .head, .tail => (std.StaticStringMap(Value).initComptime(.{
            .{ "--lines", .number }, .{ "--bytes", .number }, .{ "--quiet", .flag }, .{ "--silent", .flag }, .{ "--verbose", .flag },
        })).get(option) orelse .invalid,
        .wc => (std.StaticStringMap(Value).initComptime(.{
            .{ "--lines", .flag }, .{ "--words", .flag }, .{ "--chars", .flag }, .{ "--bytes", .flag }, .{ "--max-line-length", .flag },
        })).get(option) orelse .invalid,
        .grep => (std.StaticStringMap(Value).initComptime(.{
            .{ "--line-number", .flag },     .{ "--fixed-strings", .flag },      .{ "--ignore-case", .flag },
            .{ "--recursive", .flag },       .{ "--files-with-matches", .flag }, .{ "--files-without-match", .flag },
            .{ "--count", .flag },           .{ "--invert-match", .flag },       .{ "--word-regexp", .flag },
            .{ "--line-regexp", .flag },     .{ "--only-matching", .flag },      .{ "--no-messages", .flag },
            .{ "--include", .text },         .{ "--exclude", .text },            .{ "--exclude-dir", .text },
            .{ "--regexp", .text },          .{ "--file", .text },               .{ "--max-count", .number },
            .{ "--after-context", .number }, .{ "--before-context", .number },   .{ "--context", .number },
            .{ "--devices", .devices },      .{ "--directories", .directories },
        })).get(option) orelse .invalid,
        .rg => (std.StaticStringMap(Value).initComptime(.{
            .{ "--no-config", .flag },          .{ "--line-number", .flag },         .{ "--fixed-strings", .flag },
            .{ "--ignore-case", .flag },        .{ "--smart-case", .flag },          .{ "--case-sensitive", .flag },
            .{ "--files", .flag },              .{ "--hidden", .flag },              .{ "--no-ignore", .flag },
            .{ "--files-with-matches", .flag }, .{ "--files-without-match", .flag }, .{ "--count", .flag },
            .{ "--count-matches", .flag },      .{ "--json", .flag },                .{ "--no-messages", .flag },
            .{ "--glob", .text },               .{ "--iglob", .text },               .{ "--type", .text },
            .{ "--type-not", .text },           .{ "--regexp", .text },              .{ "--file", .text },
            .{ "--max-count", .number },        .{ "--max-depth", .number },         .{ "--after-context", .number },
            .{ "--before-context", .number },   .{ "--context", .number },           .{ "--color", .color },
        })).get(option) orelse .invalid,
        .stat => (std.StaticStringMap(Value).initComptime(.{
            .{ "--dereference", .flag }, .{ "--file-system", .flag }, .{ "--terse", .flag }, .{ "--format", .text },
        })).get(option) orelse .invalid,
        .uname, .whoami, .find => .invalid,
    };
}

fn validValue(kind: Value, value: []const u8) bool {
    if (value.len == 0 or value[0] == '-') return false;
    return switch (kind) {
        .text => true,
        .path => filesystemPath(value),
        .number => number(value),
        .color => (std.StaticStringMap(void).initComptime(.{ .{ "always", {} }, .{ "never", {} }, .{ "auto", {} } })).has(value),
        .devices => std.mem.eql(u8, value, "skip"),
        .directories => (std.StaticStringMap(void).initComptime(.{ .{ "skip", {} }, .{ "recurse", {} } })).has(value),
        .flag, .invalid => false,
    };
}

fn filesystemPath(value: []const u8) bool {
    const colon = std.mem.indexOfScalar(u8, value, ':') orelse return true;
    // Relative paths and drive-letter filesystem paths are supported. Provider
    // drives, provider-qualified names, ADS and extended namespaces are denied.
    return colon == 1 and std.ascii.isAlphabetic(value[0]) and value.len >= 3 and
        (value[2] == '/' or value[2] == '\\') and std.mem.indexOfScalar(u8, value[2..], ':') == null;
}

fn number(value: []const u8) bool {
    if (value.len == 0) return false;
    for (value) |c| if (!std.ascii.isDigit(c)) return false;
    return true;
}

fn find(args: []const Token) bool {
    const options = std.StaticStringMap(Value).initComptime(.{
        .{ "-maxdepth", .number }, .{ "-mindepth", .number },
        .{ "-name", .text },       .{ "-iname", .text },
        .{ "-path", .text },       .{ "-ipath", .text },
        .{ "-type", .text },       .{ "-print", .flag },
        .{ "-print0", .flag },     .{ "-empty", .flag },
    });
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i].text;
        if (arg.len == 0) return false;
        if (arg[0] != '-') continue;
        const kind = options.get(arg) orelse return false;
        if (kind == .flag) continue;
        i += 1;
        if (i == args.len or !validValue(kind, args[i].text)) return false;
        if (std.mem.eql(u8, arg, "-type") and
            (args[i].text.len != 1 or std.mem.indexOfScalar(u8, "fdlbcps", args[i].text[0]) == null)) return false;
    }
    return true;
}

const PsCmd = enum { location, content, children, item, exists, resolve, search };
const ps_commands = std.StaticStringMap(PsCmd).initComptime(.{
    .{ "get-location", .location }, .{ "get-content", .content }, .{ "get-childitem", .children },
    .{ "get-item", .item },         .{ "test-path", .exists },    .{ "resolve-path", .resolve },
    .{ "select-string", .search },
});

fn lower(raw: []const u8, buf: []u8) ?[]const u8 {
    if (raw.len > buf.len) return null;
    for (raw, 0..) |c, i| {
        if (c > 127) return null;
        buf[i] = std.ascii.toLower(c);
    }
    return buf[0..raw.len];
}

fn powershell(name: []const u8, args: []const Token) bool {
    var name_buf: [64]u8 = undefined;
    const cmd = ps_commands.get(lower(name, &name_buf) orelse return false) orelse return false;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i].text;
        if (arg.len == 0 or arg[0] != '-') {
            if (cmd == .location or !filesystemPath(arg)) return false;
            continue;
        }
        var option_buf: [64]u8 = undefined;
        const option = lower(arg, &option_buf) orelse return false;
        const kind = psOption(cmd, option);
        if (kind == .invalid) return false;
        if (kind == .flag) continue;
        i += 1;
        if (i == args.len or !validValue(kind, args[i].text)) return false;
        if (cmd == .exists and std.mem.eql(u8, option, "-pathtype")) {
            var value_buf: [16]u8 = undefined;
            const value = lower(args[i].text, &value_buf) orelse return false;
            if (!(std.StaticStringMap(void).initComptime(.{ .{ "any", {} }, .{ "container", {} }, .{ "leaf", {} } })).has(value)) return false;
        }
    }
    return true;
}

fn psOption(cmd: PsCmd, option: []const u8) Value {
    if (cmd != .location and (std.StaticStringMap(void).initComptime(.{ .{ "-path", {} }, .{ "-literalpath", {} } })).has(option)) return .path;
    return switch (cmd) {
        .content => (std.StaticStringMap(Value).initComptime(.{
            .{ "-totalcount", .number }, .{ "-tail", .number },       .{ "-readcount", .number },
            .{ "-raw", .flag },          .{ "-asbytestream", .flag }, .{ "-delimiter", .text },
        })).get(option) orelse .invalid,
        .children => (std.StaticStringMap(Value).initComptime(.{
            .{ "-filter", .text },    .{ "-include", .text }, .{ "-exclude", .text },  .{ "-depth", .number },
            .{ "-recurse", .flag },   .{ "-force", .flag },   .{ "-name", .flag },     .{ "-file", .flag },
            .{ "-directory", .flag }, .{ "-hidden", .flag },  .{ "-readonly", .flag }, .{ "-system", .flag },
        })).get(option) orelse .invalid,
        .item => (std.StaticStringMap(Value).initComptime(.{.{ "-force", .flag }})).get(option) orelse .invalid,
        .exists => (std.StaticStringMap(Value).initComptime(.{ .{ "-pathtype", .text }, .{ "-isvalid", .flag } })).get(option) orelse .invalid,
        .resolve => (std.StaticStringMap(Value).initComptime(.{.{ "-relative", .flag }})).get(option) orelse .invalid,
        .search => (std.StaticStringMap(Value).initComptime(.{
            .{ "-pattern", .text },  .{ "-simplematch", .flag }, .{ "-casesensitive", .flag },
            .{ "-list", .flag },     .{ "-quiet", .flag },       .{ "-allmatches", .flag },
            .{ "-notmatch", .flag },
        })).get(option) orelse .invalid,
        .location => .invalid,
    };
}

test "plan shell permits explicit simple POSIX reads and quoted filenames" {
    for ([_][]const u8{
        "pwd",                                                    "ls -la",                                          "ls --color=never 'literal directory'", "cat -- 'literal file.txt'",
        "head -n 40 src/main.zig",                                "tail -n 20 -- src/main.zig",                      "wc -l src/main.zig",                   "grep -n -F -- 'needle text' 'literal file.txt'",
        "rg --no-config -n --fixed-strings -- 'needle text' src", "find . -maxdepth 3 -type f -name '*.zig' -print", "stat -- 'literal file.txt'",           "uname -a",
        "whoami",
    }) |command| try std.testing.expect(isReadOnly(command, .posix));
}

test "plan shell rejects POSIX expansion chaining executors unsafe options and unknown effects" {
    for ([_][]const u8{
        "",                          "  ",                              "ls; touch marker",                                "ls && touch marker",                       "ls | cat",                      "ls\ncat file",                "ls\r\ncat file",
        "cat $(touch injected)",     "cat `touch injected`",            "cat <(touch injected)",                           "cat > marker",                             "cat < input",                   "cat \"$HOME/file\"",          "ls ${HOME}",
        "ls *",                      "ls file?",                        "ls {a,b}",                                        "ls [ab]",                                  "ls ~",                          "ls # comment",                "cat 'unterminated",
        "cat \"unterminated",        "cat escaped\\ file",              "cat file\x00name",                                "cat file\x1bname",                         "find . -delete",                "find . -exec touch {} +",     "find . -ok touch {} \\;",
        "find . -fprintf marker %p", "rg --pre=touch pattern .",        "rg --pre touch pattern .",                        "rg --hostname-bin touch pattern .",        "rg pattern .",                  "rg --no-config -z pattern .", "grep --devices=read pattern /dev/zero",
        "sort -o marker input",      "diff --output=marker a b",        "file --exec touch",                               "awk 'BEGIN {system(\"touch injected\")}'", "sed -n '1e touch marker' file", "xargs cat",                   "env rm file",
        "bash -c ls",                "powershell -Command Get-Content", "python --version",                                "node --version",                           "curl https://example.test",     "git diff --ext-diff",         "git -c core.fsmonitor=touch status",
        "git status",                "git log --no-pager",              "git --no-pager diff --no-ext-diff --no-textconv", "ls --unknown-option",                      "cat --output marker file",      "./cat file",                  "/bin/cat file",
        "FOO=bar ls",                "command ls",                      "ls 2>&1",                                         "ls &",                                     "ls || true",
    }) |command| try std.testing.expect(!isReadOnly(command, .posix));
}

test "plan shell permits PowerShell read cmdlets with literal arguments" {
    for ([_][]const u8{
        "Get-Location",                                          "Get-Content -LiteralPath 'literal file.txt'",                                   "get-content -literalpath \"literal file.txt\" -TotalCount 40",
        "Get-ChildItem -LiteralPath 'C:\\repo' -Force -Name",    "Get-ChildItem -Path 'src/*.zig' -Recurse -File",                                "Get-Item -LiteralPath 'C:\\repo\\src'",
        "Test-Path -LiteralPath 'C:\\repo' -PathType Container", "Select-String -LiteralPath 'src/main.zig' -Pattern 'hello world' -SimpleMatch", "Resolve-Path -LiteralPath 'C:\\repo'",
    }) |command| try std.testing.expect(isReadOnly(command, .powershell));
}

test "plan shell rejects PowerShell evaluation redirection aliases and unsafe parameters" {
    for ([_][]const u8{
        "Get-Content $(Set-Content marker bad)",                   "Get-Content \"$env:HOME/file\"",                                      "Get-Content `\"quoted`\"",
        "Get-Content file; Set-Content marker bad",                "Get-Content file | Set-Content marker",                               "Get-Content file > marker",
        "& Get-Content file",                                      ". script.ps1",                                                        "Get-Content file\nSet-Content marker bad",
        "Get-Content @{Path='file'}",                              "Get-Content (Join-Path repo file)",                                   "Get-Content -LiteralPath file -Wait",
        "Get-ChildItem -OutVariable captured",                     "Get-Content -LiteralPath file -ErrorAction {Set-Content marker bad}", "Set-Content file bad",
        "Remove-Item file",                                        "Invoke-Expression 'Get-Content file'",                                "ForEach-Object {Get-Content file}",
        "Get-Content -lp file",                                    "cat file",                                                            "ls",
        "Get-Content -LiteralPath 'Registry::HKEY_LOCAL_MACHINE'", "Get-Content -LiteralPath 'file\x00name'",                             "cmd /c dir",
        "Get-Content file\u{2028}Set-Content marker bad",
        "Get-Content file –Wait",
        "Get-Content file\u{a0}–Wait",
    }) |command| try std.testing.expect(!isReadOnly(command, .powershell));
}

test "plan shell rejects PowerShell provider paths beyond the filesystem" {
    for ([_][]const u8{
        "Get-Item -LiteralPath 'Env:PATH'",                 "Get-ChildItem -LiteralPath 'HKLM:\\Software'",
        "Get-Content -LiteralPath 'Variable:PID'",          "Get-Item -LiteralPath 'Cert:\\CurrentUser'",
        "Get-Item 'Function:prompt'",                       "Get-Item 'CustomDrive:\\entry'",
        "Get-Content -LiteralPath 'C:\\repo\\file:stream'", "Get-Item -LiteralPath 'C:relative'",
        "Get-Item -LiteralPath '\\\\?\\C:\\repo'",
    }) |command| try std.testing.expect(!isReadOnly(command, .powershell));
    for ([_][]const u8{
        "Get-Content -LiteralPath 'C:\\répo\\élève.txt'",
        "Get-Content -LiteralPath 'file''s name.txt'",
        "Select-String -LiteralPath 'src/main.zig' -Pattern 'https://host:path' -SimpleMatch",
    }) |command| try std.testing.expect(isReadOnly(command, .powershell));
}

test "plan shell metacharacter insertion cannot widen the admitted command subset" {
    const zc = @import("zcheck");
    try zc.check(struct {
        fn prop(args: struct { pick: u8, offset: u8 }) bool {
            const unsafe = ";|&<>$`\n\r\x00\x1b";
            var command = [_]u8{ 'l', 's', ' ', 'f', 'i', 'l', 'e', 'x', 'x', 'x', 'x', 'x' };
            command[3 + @as(usize, args.offset % 9)] = unsafe[args.pick % unsafe.len];
            const ps = "Get-Content filexxxxxxxx";
            var ps_command: [ps.len]u8 = undefined;
            @memcpy(&ps_command, ps);
            ps_command[12 + @as(usize, args.offset % (ps.len - 12))] = unsafe[args.pick % unsafe.len];
            return !isReadOnly(&command, .posix) and !isReadOnly(&ps_command, .powershell);
        }
    }.prop, .{ .iterations = 256, .seed = 0x1020 });
}
