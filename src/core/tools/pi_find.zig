//! Slice C increment 3: the Pi-profile `find` tool, a port of the installed Pi 0.85.1
//! `dist/core/tools/find.js` (the spec; line numbers below are that file's).
//!
//!   * `searchPath = resolveToCwd(path || ".")` (`:65`), no existence check: fd reports a bad path (`:101`);
//!   * `ensureTool("fd")` after the abort check; none found: `fd is not available and could not be downloaded`
//!     (`:119-127`; pz never downloads, T11);
//!   * argv `--glob --color=never --hidden`, `--no-require-git` when no `<ancestor>/.git` exists up to the root,
//!     `--max-results String(limit ?? 1000)`, and for a pattern with `/`: `--full-path`, a `**/` prefix unless it
//!     starts with `/` or `**/` or equals `**`, and on Windows every `/` becomes `[/\\]` (`:128-161`);
//!   * stdout split like `readline`; fd failure with no output is the error `stderr.trim()` or
//!     `fd exited with code N` (`:183-196`); no output is `No files found matching pattern` (`:197-203`);
//!   * each line `replace(/\r$/, "").trim()`, empty ones skipped, made relative to the search path with `/`
//!     separators and a kept trailing separator (`:11-16`, `:204-210`);
//!   * notices `N results limit reached. Use limit=2N for more, or refine pattern` when the result count
//!     reaches the limit and `50.0KB limit reached`; details `{resultLimitReached, truncation}` (`:211-226`).
//! fd runs to completion here (Pi kills nothing in find either); which results survive `--max-results`
//! is fd's own (parallel walk) choice, as in Pi (DV8).
const std = @import("std");
const builtin = @import("builtin");
const iog = @import("iog");
const tools = @import("../tools.zig");
const jstext = @import("../jstext.zig");
const pi_exec = @import("pi_exec.zig");
const pi_search = @import("pi_search.zig");
const pi_proc = @import("pi_proc.zig");

const Allocator = std.mem.Allocator;
const is_windows = builtin.os.tag == .windows;

pub const default_limit: f64 = 1000;

pub const Args = struct {
    pattern: []const u8,
    path: ?[]const u8 = null,
    limit: ?f64 = null,
    resolved_abs: ?[]const u8 = null,
};

pub const Outcome = pi_search.Outcome;

pub const Deps = struct {
    runner: pi_proc.Runner = pi_proc.std_runner,
    /// `<profile>/bin`.
    bin_dir: ?[]const u8 = null,
    /// The `PATH` text of the process environment.
    path_env: ?[]const u8 = null,
};

pub const Error = error{ OutOfMemory, NoCwd, UnsupportedFileUrlAuthority };

pub fn argsFromValue(value: std.json.Value) error{InvalidArgs}!Args {
    if (value != .object) return error.InvalidArgs;
    const pattern = value.object.get("pattern") orelse return error.InvalidArgs;
    if (pattern != .string) return error.InvalidArgs;
    var args: Args = .{ .pattern = pattern.string };
    if (value.object.get("path")) |path| switch (path) {
        .string => |text| args.path = text,
        .null => {},
        else => return error.InvalidArgs,
    };
    if (value.object.get("limit")) |limit| switch (limit) {
        .integer => |n| args.limit = @floatFromInt(n),
        .float => |n| args.limit = n,
        .number_string => |text| args.limit = std.fmt.parseFloat(f64, text) catch return error.InvalidArgs,
        .null => {},
        else => return error.InvalidArgs,
    };
    return args;
}

/// `relativizeFindResultPath(resultPath, searchPath)` (`find.js:11-16`) on the platform's `node:path`.
pub fn relativize(alloc: Allocator, result: []const u8, search_path: []const u8, windows: bool) Allocator.Error![]u8 {
    // Node: endsWith(sep) || (sep == "\\" && endsWith("/")); on POSIX only "/" counts.
    const trailing = result.len > 0 and (result[result.len - 1] == '/' or (windows and result[result.len - 1] == '\\'));
    const absolute = if (windows) isAbsoluteWin(result) else (result.len > 0 and result[0] == '/');
    var relative: []u8 = undefined;
    if (absolute) {
        relative = try pi_search.nodeRelative(alloc, search_path, result, windows);
    } else {
        relative = try alloc.dupe(u8, result);
    }
    errdefer alloc.free(relative);
    if (windows) std.mem.replaceScalar(u8, relative, '\\', '/');
    if (trailing and !std.mem.endsWith(u8, relative, "/")) {
        const grown = try alloc.alloc(u8, relative.len + 1);
        @memcpy(grown[0..relative.len], relative);
        grown[relative.len] = '/';
        alloc.free(relative);
        return grown;
    }
    return relative;
}

fn isAbsoluteWin(path: []const u8) bool {
    if (path.len == 0) return false;
    if (path[0] == '\\' or path[0] == '/') return true;
    return path.len >= 3 and std.ascii.isAlphabetic(path[0]) and path[1] == ':' and (path[2] == '\\' or path[2] == '/');
}

pub const Argv = struct {
    items: [][]u8,

    pub fn deinit(self: Argv, alloc: Allocator) void {
        for (self.items) |item| alloc.free(item);
        alloc.free(self.items);
    }
};

/// The arguments Pi gives fd (without the executable), `find.js:128-161`.
pub fn buildArgs(alloc: Allocator, pattern: []const u8, search_path: []const u8, limit: f64, inside_git: bool, windows: bool) (Allocator.Error || error{InvalidNumber})!Argv {
    var list: std.ArrayList([]u8) = .empty;
    errdefer {
        for (list.items) |item| alloc.free(item);
        list.deinit(alloc);
    }
    const fixed = [_][]const u8{ "--glob", "--color=never", "--hidden" };
    for (fixed) |text| try list.append(alloc, try alloc.dupe(u8, text));
    if (!inside_git) try list.append(alloc, try alloc.dupe(u8, "--no-require-git"));
    try list.append(alloc, try alloc.dupe(u8, "--max-results"));
    var number: [64]u8 = undefined;
    const limit_text = jstext.numberText(&number, limit) catch return error.InvalidNumber;
    try list.append(alloc, try alloc.dupe(u8, limit_text));
    var effective: []u8 = undefined;
    if (std.mem.indexOfScalar(u8, pattern, '/') != null) {
        try list.append(alloc, try alloc.dupe(u8, "--full-path"));
        const prefix = !std.mem.startsWith(u8, pattern, "/") and !std.mem.startsWith(u8, pattern, "**/") and !std.mem.eql(u8, pattern, "**");
        const base = if (prefix) try std.fmt.allocPrint(alloc, "**/{s}", .{pattern}) else try alloc.dupe(u8, pattern);
        defer alloc.free(base);
        if (windows) {
            effective = try std.mem.replaceOwned(u8, alloc, base, "/", "[/\\\\]");
        } else effective = try alloc.dupe(u8, base);
    } else effective = try alloc.dupe(u8, pattern);
    errdefer alloc.free(effective);
    try list.append(alloc, try alloc.dupe(u8, "--"));
    try list.append(alloc, effective);
    try list.append(alloc, try alloc.dupe(u8, search_path));
    return .{ .items = try list.toOwnedSlice(alloc) };
}

fn pathHasGit(alloc: Allocator, dir: []const u8) Allocator.Error!bool {
    const trimmed = std.mem.trimEnd(u8, dir, "/\\");
    const candidate = try std.fmt.allocPrint(alloc, "{s}{c}.git", .{ trimmed, std.fs.path.sep });
    defer alloc.free(candidate);
    const host = pi_exec.hostPath(alloc, candidate) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidArgs => return false,
    };
    defer alloc.free(host);
    _ = iog.statFile(iog.cwd(), host) catch return false;
    return true;
}

/// Is `search_path` or any ancestor holding a `.git` entry (of any kind), as `find.js:133-145` probes.
pub fn insideGitRepo(alloc: Allocator, search_path: []const u8) Allocator.Error!bool {
    var current: []const u8 = search_path;
    while (true) {
        if (try pathHasGit(alloc, current)) return true;
        const parent = std.fs.path.dirname(current) orelse return false;
        if (parent.len == current.len) return false;
        current = parent;
    }
}

/// The length of the CreateProcessW command line Node builds for `file` and `args` (libuv's quoting), in
/// UTF-16 units. Windows refuses 32,767 and more units: Node answers `spawn ENAMETOOLONG`.
pub fn windowsCommandLineUnits(file: []const u8, args: []const []const u8) usize {
    var total: usize = quotedUnits(file);
    for (args) |arg| total += 1 + quotedUnits(arg);
    return total;
}

fn utf16Len(text: []const u8) usize {
    var n: usize = 0;
    var i: usize = 0;
    while (i < text.len) {
        const len = std.unicode.utf8ByteSequenceLength(text[i]) catch 1;
        const step = @min(len, text.len - i);
        n += if (step == 4) 2 else 1;
        i += step;
    }
    return n;
}

fn quotedUnits(arg: []const u8) usize {
    if (arg.len == 0) return 2;
    if (std.mem.indexOfAny(u8, arg, " \t\"") == null) return utf16Len(arg);
    if (std.mem.indexOfAny(u8, arg, "\"\\") == null) return utf16Len(arg) + 2;
    // Quote, double the backslashes that precede a quote, escape the quotes.
    var units: usize = 2;
    var backslashes: usize = 0;
    var i: usize = 0;
    while (i < arg.len) {
        const c = arg[i];
        if (c == '\\') {
            backslashes += 1;
            units += 1;
            i += 1;
            continue;
        }
        if (c == '"') {
            units += backslashes + 1 + 1;
        } else units += utf16Len(arg[i..][0 .. std.unicode.utf8ByteSequenceLength(c) catch 1]);
        backslashes = 0;
        i += std.unicode.utf8ByteSequenceLength(c) catch 1;
    }
    return units + backslashes;
}

pub const max_command_units: usize = 32767;

fn isCanceled(cancel: ?*tools.CancelSrc) bool {
    return if (cancel) |src| src.isCanceled() else false;
}

const aborted_text = "Operation aborted";

/// Pi's `find.execute`.
pub fn execute(alloc: Allocator, cwd: []const u8, home: ?[]const u8, args: Args, deps: Deps, cancel: ?*tools.CancelSrc) Error!Outcome {
    if (isCanceled(cancel)) return pi_search.fail(alloc, .exec, aborted_text, .{});
    const raw_path: []const u8 = if (args.path) |p| (if (p.len == 0) "." else p) else ".";
    const target = try pi_exec.targetOf(alloc, raw_path, args.resolved_abs, cwd, home);
    defer target.deinit(alloc);
    const limit = args.limit orelse default_limit;
    const search_path = target.abs;

    const fd_path = (try pi_proc.locate(alloc, deps.bin_dir, deps.path_env, .fd)) orelse
        return pi_search.fail(alloc, .not_found, "fd is not available and could not be downloaded", .{});
    defer alloc.free(fd_path);
    if (isCanceled(cancel)) return pi_search.fail(alloc, .exec, aborted_text, .{});

    const inside_git = try insideGitRepo(alloc, search_path);
    const argv_args = buildArgs(alloc, args.pattern, search_path, limit, inside_git, is_windows) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidNumber => return pi_search.fail(alloc, .invalid_args, "pz: the limit is not a number", .{}),
    };
    defer argv_args.deinit(alloc);

    // Node refuses an argument with NUL before it spawns; a command line over the Windows limit fails to spawn.
    for (argv_args.items, 0..) |item, index| {
        if (std.mem.indexOfScalar(u8, item, 0) != null) {
            const name = try std.fmt.allocPrint(alloc, "args[{d}]", .{index});
            defer alloc.free(name);
            const text = pi_exec.nulError(alloc, name, item) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.InvalidArgs => return pi_search.fail(alloc, .invalid_args, "pz: the argument cannot be passed to fd", .{}),
            };
            return .{ .failed = .{ .text = text, .kind = .invalid_args } };
        }
    }
    if (is_windows and windowsCommandLineUnits(fd_path, argv_args.items) + 1 > max_command_units) {
        return pi_search.fail(alloc, .exec, "spawn ENAMETOOLONG", .{});
    }

    const argv = try alloc.alloc([]const u8, argv_args.items.len + 1);
    defer alloc.free(argv);
    argv[0] = fd_path;
    for (argv_args.items, 1..) |item, i| argv[i] = item;
    const ran = deps.runner.run(alloc, argv) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.SpawnFailed => return pi_search.fail(alloc, .exec, "Failed to run fd: {s}", .{deps.runner.spawnMessage()}),
        error.OutputTooLarge => return pi_search.fail(alloc, .io, "pz: fd printed more than {d} bytes; refine the pattern", .{pi_proc.max_stdout_bytes}),
    };
    defer ran.deinit(alloc);
    if (isCanceled(cancel)) return pi_search.fail(alloc, .exec, aborted_text, .{});
    return format(alloc, search_path, limit, ran);
}

/// Everything after fd exits (`find.js:183-226`), from its captured output.
pub fn format(alloc: Allocator, search_path: []const u8, limit: f64, ran: pi_proc.RunResult) error{OutOfMemory}!Outcome {
    // `lines.join("\n")` is empty when there is no line, or one empty line.
    var any_output = false;
    var scan: pi_search.Lines = .{ .text = ran.stdout };
    var count: usize = 0;
    while (scan.next()) |line| {
        count += 1;
        if (line.len > 0 or count > 1) any_output = true;
    }
    if (ran.code == null or ran.code.? != 0) {
        if (!any_output) {
            const trimmed = jstext.trim(ran.stderr);
            if (trimmed.len > 0) return .{ .failed = .{ .text = try alloc.dupe(u8, trimmed), .kind = .exec } };
            if (ran.code) |code| return pi_search.fail(alloc, .exec, "fd exited with code {d}", .{code});
            return pi_search.fail(alloc, .exec, "fd exited with code null", .{});
        }
    }
    if (!any_output) return pi_search.okText(alloc, "No files found matching pattern");

    var acc: pi_search.HeadAccumulator = .{ .alloc = alloc };
    defer acc.deinit();
    var kept: usize = 0;
    var lines: pi_search.Lines = .{ .text = ran.stdout };
    while (lines.next()) |raw| {
        const no_cr = if (raw.len > 0 and raw[raw.len - 1] == '\r') raw[0 .. raw.len - 1] else raw;
        const line = jstext.trim(no_cr);
        if (line.len == 0) continue;
        const relative = try relativize(alloc, line, search_path, is_windows);
        defer alloc.free(relative);
        try acc.appendRow(relative);
        kept += 1;
    }
    return pi_search.finish(alloc, &acc, .{
        .limit_reached = @as(f64, @floatFromInt(kept)) >= limit,
        .limit = limit,
        .key = "resultLimitReached",
        .label = "results",
        .hint = ", or refine pattern",
    });
}
