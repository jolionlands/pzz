//! Windows Plan commands use an OS-selected PowerShell and fixed Microsoft
//! cmdlet assemblies. No process environment or executable search is inherited.
const std = @import("std");
const builtin = @import("builtin");
const iog = @import("iog");
const tools = @import("../tools.zig");
const classifier = @import("plan_shell.zig");

extern "kernel32" fn GetSystemDirectoryW(buffer: [*]u16, size: u32) callconv(.winapi) u32;

pub const Prepared = struct {
    argv: [][]const u8,
    cwd: ?[]const u8,
};

pub fn validate(args: tools.Call.BashArgs) error{Denied}!void {
    // POSIX execution is deliberately unsupported until trusted executable,
    // startup and environment guarantees equivalent to this backend are proven.
    if (builtin.os.tag != .windows) return error.Denied;
    if (args.env.len != 0 or !classifier.isReadOnly(args.cmd, .powershell)) return error.Denied;
    if (args.cwd) |cwd| if (!validCwd(cwd)) return error.Denied;
}

fn validCwd(path: []const u8) bool {
    if (path.len == 0 or !std.unicode.utf8ValidateSlice(path)) return false;
    for (path) |c| if (c < 32 or c == 127) return false;
    if (path.len >= 2 and std.fs.path.isSep(path[0]) and std.fs.path.isSep(path[1])) return false;
    if (std.mem.indexOfScalar(u8, path, ':')) |colon| {
        if (colon != 1 or !std.ascii.isAlphabetic(path[0]) or path.len < 3 or
            !std.fs.path.isSep(path[2]) or std.mem.indexOfScalar(u8, path[2..], ':') != null) return false;
    }
    return true;
}

/// env must be newly initialized. workspace is the caller's canonical,
/// confined filesystem directory. The returned strings are independently owned.
pub fn prepare(alloc: std.mem.Allocator, env: *std.process.Environ.Map, workspace: []const u8, command: []const u8) !Prepared {
    if (builtin.os.tag != .windows) return error.Denied;
    try validate(.{ .cmd = command, .cwd = workspace });
    if (env.keys().len != 0) return error.Denied;
    var wide: [32768]u16 = undefined;
    const len = GetSystemDirectoryW(&wide, wide.len);
    if (len == 0 or len >= wide.len) return error.Denied;
    const system = try std.unicode.utf16LeToUtf8Alloc(alloc, wide[0..len]);
    defer alloc.free(system);
    const windows = std.fs.path.dirname(system) orelse return error.Denied;
    const home = try std.fs.path.join(alloc, &.{ system, "WindowsPowerShell", "v1.0" });
    errdefer alloc.free(home);
    const executable = try std.fs.path.join(alloc, &.{ home, "powershell.exe" });
    defer alloc.free(executable);
    const file = try iog.cwd().openFile(iog.get(), executable, .{});
    file.close(iog.get());

    try env.put("SystemRoot", windows);
    try env.put("WINDIR", windows);
    try env.put("PATH", system);
    try env.put("PSModulePath", "");
    // Microsoft documents NUL as the Windows PowerShell 5.1 cache-disable path.
    try env.put("PSModuleAnalysisCachePath", "NUL");
    try env.put("PSDisableModuleAnalysisCacheCleanup", "1");

    const script = try scriptAlloc(alloc, windows, workspace, command);
    defer alloc.free(script);
    const source = [_][]const u8{ executable, "-NoLogo", "-NoProfile", "-NonInteractive", "-Command", script };
    const argv = try alloc.alloc([]const u8, source.len);
    var filled: usize = 0;
    errdefer {
        for (argv[0..filled]) |arg| alloc.free(arg);
        alloc.free(argv);
    }
    for (source, 0..) |arg, index| {
        argv[index] = try alloc.dupe(u8, arg);
        filled += 1;
    }
    return .{ .argv = argv, .cwd = home };
}

// Only a fixed ASCII alphabet enters PowerShell source. Decoded strings are
// passed as data, including cwd: PowerShell recognizes non-ASCII quote syntax.
fn dataAlloc(alloc: std.mem.Allocator, raw: []const u8) ![]u8 {
    const encoded = try alloc.alloc(u8, std.base64.standard.Encoder.calcSize(raw.len));
    defer alloc.free(encoded);
    _ = std.base64.standard.Encoder.encode(encoded, raw);
    return std.fmt.allocPrint(alloc, "([Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('{s}')))", .{encoded});
}

const Word = struct { text: []const u8, quoted: bool };
const Words = struct {
    buf: [8192]u8 = undefined,
    items: [128]Word = undefined,
    used: usize = 0,
    count: usize = 0,
};

// The classifier has already admitted this whole-token literal grammar. Decode
// it without a shell parser or evaluation; do not carry the original tail into
// source. The bounds match the allocation-free classifier's limits.
fn literalWords(raw: []const u8, out: *Words) error{Denied}!void {
    if (raw.len > out.buf.len) return error.Denied;
    var at: usize = 0;
    while (at < raw.len) {
        while (at < raw.len and (raw[at] == ' ' or raw[at] == '\t')) : (at += 1) {}
        if (at == raw.len) break;
        if (out.count == out.items.len) return error.Denied;
        const start = out.used;
        const quote: ?u8 = switch (raw[at]) {
            '\'', '"' => raw[at],
            else => null,
        };
        if (quote) |q| {
            at += 1;
            var closed = false;
            while (at < raw.len) {
                const c = raw[at];
                if (c == q) {
                    if (q == '\'' and at + 1 < raw.len and raw[at + 1] == '\'') {
                        out.buf[out.used] = q;
                        out.used += 1;
                        at += 2;
                        continue;
                    }
                    at += 1;
                    closed = true;
                    break;
                }
                out.buf[out.used] = c;
                out.used += 1;
                at += 1;
            }
            if (!closed or (at < raw.len and raw[at] != ' ' and raw[at] != '\t')) return error.Denied;
        } else {
            while (at < raw.len and raw[at] != ' ' and raw[at] != '\t') : (at += 1) {
                out.buf[out.used] = raw[at];
                out.used += 1;
            }
        }
        out.items[out.count] = .{ .text = out.buf[start..out.used], .quoted = quote != null };
        out.count += 1;
    }
    if (out.count == 0) return error.Denied;
}

fn switchOption(option: []const u8) bool {
    for ([_][]const u8{
        "-raw",         "-asbytestream",  "-recurse",  "-force",  "-name",       "-file",
        "-directory",   "-hidden",        "-readonly", "-system", "-isvalid",    "-relative",
        "-simplematch", "-casesensitive", "-list",     "-quiet",  "-allmatches", "-notmatch",
    }) |flag| if (std.ascii.eqlIgnoreCase(option, flag)) return true;
    return false;
}

fn invocationAlloc(alloc: std.mem.Allocator, args: []const Word) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);
    try out.appendSlice(alloc, "$named=@{};$positional=@();\n");
    var at: usize = 0;
    while (at < args.len) : (at += 1) {
        const word = args[at];
        if (!word.quoted and std.mem.startsWith(u8, word.text, "-")) {
            const key = try dataAlloc(alloc, word.text[1..]);
            defer alloc.free(key);
            if (switchOption(word.text)) {
                try out.print(alloc, "$named.Add({s},$true);\n", .{key});
            } else {
                at += 1;
                if (at == args.len) return error.Denied;
                const value = try dataAlloc(alloc, args[at].text);
                defer alloc.free(value);
                if (std.ascii.eqlIgnoreCase(word.text, "-literalpath")) {
                    // Windows PowerShell 5.1 incorrectly leaves backticks in
                    // relative LiteralPath reads beneath a bracket-bearing cwd.
                    // PathIntrinsics returns the native absolute literal path
                    // while retaining PowerShell home/root/drive semantics.
                    try out.print(alloc,
                        \\$value={s};$provider=$null;$drive=$null;
                        \\$value=$ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($value,[ref]$provider,[ref]$drive);
                        \\if($provider.ImplementingType -ne $fs){{throw 'Non-filesystem Plan path'}}
                        \\$named.Add({s},$value);
                        \\
                    , .{ value, key });
                } else {
                    try out.print(alloc, "$named.Add({s},{s});\n", .{ key, value });
                }
            }
        } else {
            const value = try dataAlloc(alloc, word.text);
            defer alloc.free(value);
            try out.print(alloc, "$positional+=,{s};\n", .{value});
        }
    }
    try out.appendSlice(alloc, "& $cmd @named @positional");
    return out.toOwnedSlice(alloc);
}

fn scriptAlloc(alloc: std.mem.Allocator, windows: []const u8, workspace: []const u8, command: []const u8) ![]u8 {
    var words: Words = .{};
    try literalWords(command, &words);
    const name = try dataAlloc(alloc, words.items[0].text);
    defer alloc.free(name);
    const location = try dataAlloc(alloc, workspace);
    defer alloc.free(location);
    const gac = try std.fs.path.join(alloc, &.{ windows, "Microsoft.NET", "assembly", "GAC_MSIL", "" });
    defer alloc.free(gac);
    // Keep a separator on the boundary; similarly prefixed user paths are not
    // protected GAC locations. Windows roots here come exclusively from WinAPI.
    const gac_boundary = try std.fmt.allocPrint(alloc, "{s}\\", .{std.mem.trimEnd(u8, gac, "\\/")});
    defer alloc.free(gac_boundary);
    const protected = try dataAlloc(alloc, gac_boundary);
    defer alloc.free(protected);
    const invocation = try invocationAlloc(alloc, words.items[1..words.count]);
    defer alloc.free(invocation);
    return std.fmt.allocPrint(alloc,
        \\$ErrorActionPreference='Stop';$ProgressPreference='SilentlyContinue';
        \\$PSModuleAutoLoadingPreference='None';$PSDefaultParameterValues=@{{}};
        \\$gac={s};$workspace={s};$name={s};
        \\$m=[Reflection.Assembly]::Load('Microsoft.PowerShell.Commands.Management, Version=3.0.0.0, Culture=neutral, PublicKeyToken=31bf3856ad364e35');
        \\$u=[Reflection.Assembly]::Load('Microsoft.PowerShell.Commands.Utility, Version=3.0.0.0, Culture=neutral, PublicKeyToken=31bf3856ad364e35');
        \\foreach($a in @($m,$u)){{
        \\  $p=[IO.Path]::GetFullPath($a.Location);
        \\  if(-not $p.StartsWith($gac,[StringComparison]::OrdinalIgnoreCase)){{throw 'Untrusted Plan cmdlet assembly'}}
        \\}}
        \\Microsoft.PowerShell.Core\Import-Module -Name $m.Location -ErrorAction Stop;
        \\Microsoft.PowerShell.Core\Import-Module -Name $u.Location -ErrorAction Stop;
        \\$fs=[Microsoft.PowerShell.Commands.FileSystemProvider];
        \\foreach($d in $ExecutionContext.SessionState.Drive.GetAll()){{
        \\  if($d.Name.Length -eq 1 -and [char]::IsLetter($d.Name,0) -and $d.Provider.ImplementingType -ne $fs){{throw 'Non-filesystem Plan drive'}}
        \\}}
        \\$provider=$null;$drive=$null;
        \\$resolved=$ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($workspace,[ref]$provider,[ref]$drive);
        \\if($provider.ImplementingType -ne $fs){{throw 'Non-filesystem Plan location'}}
        \\$loc=$ExecutionContext.InvokeCommand.GetCommand('Set-Location',[Management.Automation.CommandTypes]::Cmdlet);
        \\if($null -eq $loc -or $loc.ImplementingType.Assembly -ne $m){{throw 'Untrusted Plan location cmdlet'}}
        \\& $loc -LiteralPath $workspace -ErrorAction Stop;
        \\if($ExecutionContext.SessionState.Path.CurrentLocation.Provider.ImplementingType -ne $fs){{throw 'Non-filesystem Plan location'}}
        \\$cmd=$ExecutionContext.InvokeCommand.GetCommand($name,[Management.Automation.CommandTypes]::Cmdlet);
        \\$expected=if($name -eq 'Select-String'){{$u}}else{{$m}};
        \\if($null -eq $cmd -or $cmd.ImplementingType.Assembly -ne $expected){{throw 'Untrusted Plan read cmdlet'}}
        \\{s}
    , .{ protected, location, name, invocation });
}
