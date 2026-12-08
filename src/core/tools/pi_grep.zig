//! Slice C increment 4: the Pi-profile `grep` tool, a port of the installed Pi 0.85.1
//! `dist/core/tools/grep.js` (the spec; line numbers below are that file's).
//!
//!   * `ensureTool("rg")` first; none found: `ripgrep (rg) is not available and could not be downloaded`
//!     (`:52-56`; pz never downloads, T11); then `resolveToCwd(path || ".")`; a `stat` failure is
//!     `Path not found: <abs>` (`:57-66`);
//!   * `context = context && context > 0 ? context : 0`, `limit = Math.max(1, limit ?? 100)` (`:67-68`);
//!   * argv `--no-config --json --line-number --color=never --hidden`, `--ignore-case`, `--fixed-strings`,
//!     `--glob <glob>` for a non-empty glob, then `-- <pattern> <searchPath>` (`:93-101`; `--no-config` is
//!     Pi 1.4.0 `grep.js:93-95`, so `RIPGREP_CONFIG_PATH` cannot change the tool's contract);
//!   * every stdout line (`readline` splitting) is JSON; only `match` events count: `matchCount` rises before
//!     the path check, a match is kept when `data.path.text` is non-empty and `line_number` is a number, and
//!     at `matchCount >= limit` the walk stops (Pi kills rg; pz lets it finish and ignores the rest) (`:153-175`);
//!   * after rg exits, unless the limit stopped it, an exit code other than 0 and 1 is the error `stderr.trim()`
//!     or `ripgrep exited with code N` (`:186-190`); no match is `No matches found` (`:191-194`);
//!   * rows: context 0 and `lines.text` present: the text with `\r\n` to `\n`, all `\r` removed, one trailing
//!     `\n` removed, `truncateLine`d (`:197-207`); otherwise the whole file is read as UTF-8, `\r\n` and `\r`
//!     become `\n`, and a window of `context` lines around the match is printed, match rows `path:n: text`,
//!     context rows `path-n- text`, an unreadable file `path:n: (unable to read file)` (`:78-92,128-150`);
//!   * display path: relative to the search directory with `/`, unless empty or starting with `..`, then the
//!     basename; a file search always prints the basename (`:69-77`);
//!   * `truncateHead` at 50 KiB, notices `N matches limit reached. Use limit=2N for more, or refine pattern`,
//!     `50.0KB limit reached`, `Some lines truncated to 500 chars. Use read tool to see full lines`; details
//!     `{matchLimitReached, truncation, linesTruncated}` (`:213-236`).
//!
//! Documented deviations (review of Slice C, root ruling):
//!   * DV-G1, context reads keep the link floor. The context rows read the file through
//!     `path_guard.openFileMode(.., cwd_wall = false)`, exactly like pz's Pi `read` tool: a file with more than one
//!     hard link, a device or a FIFO is refused. Pi (`fsReadFile`) would read it. The observable text is Pi's own
//!     unreadable-file row: `<path>:<n>: (unable to read file)`.
//!   * DV-G2, rg is run through `pi_proc.runStreaming`: stdout and stderr are drained together, the child is killed
//!     at the match limit and on abort, but the whole output of a child that is NOT stopped is capped (256 MiB
//!     stdout, 4 MiB stderr) with a named `pz:` error (DV10).
//!   * Not in scope (pre-existing for every Pi file tool): `path_guard` has no macOS backend, so a Pi-profile `ls`,
//!     `grep` context read or `read` fails on macOS; Windows and Linux are the targets.
const std = @import("std");
const builtin = @import("builtin");
const iog = @import("iog");
const tools = @import("../tools.zig");
const jstext = @import("../jstext.zig");
const pi_exec = @import("pi_exec.zig");
const pi_search = @import("pi_search.zig");
const pi_proc = @import("pi_proc.zig");
const pi_find = @import("pi_find.zig");
const path_guard = @import("path_guard.zig");

const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const is_windows = builtin.os.tag == .windows;

pub const default_limit: f64 = 100;
/// pz bounds (DV10): one rg JSON line, and the files read for context rows.
pub const max_json_line_bytes: usize = 16 * 1024 * 1024;
pub const max_cache_bytes: usize = 64 * 1024 * 1024;

pub const Args = struct {
    pattern: []const u8,
    path: ?[]const u8 = null,
    glob: ?[]const u8 = null,
    ignore_case: bool = false,
    literal: bool = false,
    context: ?f64 = null,
    limit: ?f64 = null,
    resolved_abs: ?[]const u8 = null,
};

pub const Outcome = pi_search.Outcome;
pub const Deps = pi_find.Deps;
pub const Error = pi_find.Error;

fn numberOf(value: Value) error{InvalidArgs}!f64 {
    return switch (value) {
        .integer => |n| @floatFromInt(n),
        .float => |n| n,
        .number_string => |text| std.fmt.parseFloat(f64, text) catch return error.InvalidArgs,
        else => error.InvalidArgs,
    };
}

pub fn argsFromValue(value: Value) error{InvalidArgs}!Args {
    if (value != .object) return error.InvalidArgs;
    const pattern = value.object.get("pattern") orelse return error.InvalidArgs;
    if (pattern != .string) return error.InvalidArgs;
    var args: Args = .{ .pattern = pattern.string };
    if (value.object.get("path")) |v| switch (v) {
        .string => |text| args.path = text,
        .null => {},
        else => return error.InvalidArgs,
    };
    if (value.object.get("glob")) |v| switch (v) {
        .string => |text| args.glob = text,
        .null => {},
        else => return error.InvalidArgs,
    };
    inline for (.{ .{ "ignoreCase", "ignore_case" }, .{ "literal", "literal" } }) |pair| {
        if (value.object.get(pair[0])) |v| switch (v) {
            .bool => |b| @field(args, pair[1]) = b,
            .null => {},
            else => return error.InvalidArgs,
        };
    }
    if (value.object.get("context")) |v| {
        if (v != .null) args.context = try numberOf(v);
    }
    if (value.object.get("limit")) |v| {
        if (v != .null) args.limit = try numberOf(v);
    }
    return args;
}

/// The arguments Pi gives rg (without the executable), `grep.js:93-101`.
pub fn buildArgs(alloc: Allocator, args: Args, search_path: []const u8) Allocator.Error!pi_find.Argv {
    var list: std.ArrayList([]u8) = .empty;
    errdefer {
        for (list.items) |item| alloc.free(item);
        list.deinit(alloc);
    }
    // Pi 1.4.0 grep.js:93-95: `--no-config` keeps the tool contract independent of ambient user config
    // like RIPGREP_CONFIG_PATH.
    const fixed = [_][]const u8{ "--no-config", "--json", "--line-number", "--color=never", "--hidden" };
    for (fixed) |text| try list.append(alloc, try alloc.dupe(u8, text));
    if (args.ignore_case) try list.append(alloc, try alloc.dupe(u8, "--ignore-case"));
    if (args.literal) try list.append(alloc, try alloc.dupe(u8, "--fixed-strings"));
    if (args.glob) |glob| if (glob.len > 0) {
        try list.append(alloc, try alloc.dupe(u8, "--glob"));
        try list.append(alloc, try alloc.dupe(u8, glob));
    };
    try list.append(alloc, try alloc.dupe(u8, "--"));
    try list.append(alloc, try alloc.dupe(u8, args.pattern));
    try list.append(alloc, try alloc.dupe(u8, search_path));
    return .{ .items = try list.toOwnedSlice(alloc) };
}

const Match = struct {
    path: []u8,
    line_number: f64,
    text: ?[]u8,
};

fn freeMatches(alloc: Allocator, matches: *std.ArrayList(Match)) void {
    for (matches.items) |m| {
        alloc.free(m.path);
        if (m.text) |t| alloc.free(t);
    }
    matches.deinit(alloc);
}

/// File lines for context rows: the whole file, UTF-8 with U+FFFD, `\r\n` and `\r` as `\n`, split on `\n`.
const FileLines = struct {
    buf: []u8,
    lines: [][]const u8,

    fn deinit(self: FileLines, alloc: Allocator) void {
        alloc.free(self.buf);
        alloc.free(self.lines);
    }
};

const Cache = struct {
    alloc: Allocator,
    map: std.StringHashMapUnmanaged(FileLines) = .empty,
    bytes: usize = 0,

    fn deinit(self: *Cache) void {
        self.clear();
        self.map.deinit(self.alloc);
    }

    fn clear(self: *Cache) void {
        var it = self.map.iterator();
        while (it.next()) |entry| {
            self.alloc.free(entry.key_ptr.*);
            entry.value_ptr.deinit(self.alloc);
        }
        self.map.clearRetainingCapacity();
        self.bytes = 0;
    }

    /// The lines of `path`; empty when the file cannot be read (Pi caches `[]`).
    fn get(self: *Cache, path: []const u8) error{ OutOfMemory, TooLarge }![]const []const u8 {
        if (self.map.get(path)) |hit| return hit.lines;
        const loaded = try loadLines(self.alloc, path);
        errdefer loaded.deinit(self.alloc);
        if (self.bytes + loaded.buf.len > max_cache_bytes) self.clear();
        const key = try self.alloc.dupe(u8, path);
        errdefer self.alloc.free(key);
        try self.map.put(self.alloc, key, loaded);
        self.bytes += loaded.buf.len;
        return loaded.lines;
    }
};

fn loadLines(alloc: Allocator, path: []const u8) error{ OutOfMemory, TooLarge }!FileLines {
    const empty: FileLines = .{ .buf = try alloc.alloc(u8, 0), .lines = try alloc.alloc([]const u8, 0) };
    errdefer empty.deinit(alloc);
    const host = pi_exec.hostPath(alloc, path) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidArgs => return empty,
    };
    defer alloc.free(host);
    const file = path_guard.openFileMode(alloc, host, .{ .mode = .read_only }, false) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return empty,
    };
    defer file.close(iog.get());
    const raw = iog.readFileAllocHandle(alloc, file, pi_exec.max_file_bytes) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.StreamTooLong => return error.TooLarge,
        else => return empty,
    };
    defer alloc.free(raw);
    // TextDecoder("utf-8"): BOM kept, invalid sequences U+FFFD.
    var decoded: std.ArrayList(u8) = .empty;
    errdefer decoded.deinit(alloc);
    var decoder: pi_exec.Utf8Decoder = .{};
    try decoder.feed(alloc, &decoded, raw);
    try decoder.finish(alloc, &decoded);
    // `\r\n` -> `\n`, then `\r` -> `\n`, in place.
    var w: usize = 0;
    var r: usize = 0;
    const text = decoded.items;
    while (r < text.len) : (r += 1) {
        const c = text[r];
        if (c == '\r') {
            if (r + 1 < text.len and text[r + 1] == '\n') r += 1;
            text[w] = '\n';
        } else text[w] = c;
        w += 1;
    }
    decoded.items.len = w;
    const buf = try decoded.toOwnedSlice(alloc);
    errdefer alloc.free(buf);
    var count: usize = 1;
    for (buf) |c| {
        if (c == '\n') count += 1;
    }
    const lines = try alloc.alloc([]const u8, count);
    errdefer alloc.free(lines);
    var it = std.mem.splitScalar(u8, buf, '\n');
    var i: usize = 0;
    while (it.next()) |piece| : (i += 1) lines[i] = piece;
    alloc.free(empty.buf);
    alloc.free(empty.lines);
    return .{ .buf = buf, .lines = lines };
}

/// `String(n)` for a JS number.
fn jsNumber(buf: *[64]u8, n: f64) []const u8 {
    return jstext.numberText(buf, n) catch "NaN";
}

const Formatter = struct {
    alloc: Allocator,
    search_path: []const u8,
    is_directory: bool,
    context: f64,
    cache: Cache,
    acc: pi_search.HeadAccumulator,
    lines_truncated: bool = false,

    fn deinit(self: *Formatter) void {
        self.cache.deinit();
        self.acc.deinit();
    }

    /// `formatPath` (`grep.js:69-77`).
    fn displayPath(self: *Formatter, file: []const u8) Allocator.Error![]u8 {
        if (self.is_directory) {
            const relative = try pi_search.nodeRelative(self.alloc, self.search_path, file, is_windows);
            errdefer self.alloc.free(relative);
            if (relative.len > 0 and !std.mem.startsWith(u8, relative, "..")) {
                if (is_windows) std.mem.replaceScalar(u8, relative, '\\', '/');
                return relative;
            }
            self.alloc.free(relative);
        }
        return self.alloc.dupe(u8, pi_search.nodeBasename(file, is_windows));
    }

    fn pushRow(self: *Formatter, comptime match_row: bool, shown: []const u8, number: f64, text: []const u8) Allocator.Error!void {
        const cut = try pi_search.truncateLine(self.alloc, text);
        defer self.alloc.free(cut.text);
        if (cut.truncated) self.lines_truncated = true;
        var nb: [64]u8 = undefined;
        const row = if (match_row)
            try std.fmt.allocPrint(self.alloc, "{s}:{s}: {s}", .{ shown, jsNumber(&nb, number), cut.text })
        else
            try std.fmt.allocPrint(self.alloc, "{s}-{s}- {s}", .{ shown, jsNumber(&nb, number), cut.text });
        defer self.alloc.free(row);
        try self.acc.appendRow(row);
    }

    fn formatMatch(self: *Formatter, m: Match) error{ OutOfMemory, TooLarge }!void {
        const shown = try self.displayPath(m.path);
        defer self.alloc.free(shown);
        if (self.context == 0 and m.text != null) {
            // `\r\n` -> `\n`, every `\r` removed, one trailing `\n` removed.
            var clean: std.ArrayList(u8) = .empty;
            defer clean.deinit(self.alloc);
            for (m.text.?) |c| {
                if (c != '\r') try clean.append(self.alloc, c);
            }
            const body = if (clean.items.len > 0 and clean.items[clean.items.len - 1] == '\n') clean.items[0 .. clean.items.len - 1] else clean.items;
            try self.pushRow(true, shown, m.line_number, body);
            return;
        }
        const lines = try self.cache.get(m.path);
        if (lines.len == 0) {
            var nb: [64]u8 = undefined;
            const row = try std.fmt.allocPrint(self.alloc, "{s}:{s}: (unable to read file)", .{ shown, jsNumber(&nb, m.line_number) });
            defer self.alloc.free(row);
            try self.acc.appendRow(row);
            return;
        }
        const len: f64 = @floatFromInt(lines.len);
        const start = if (self.context > 0) @max(1.0, m.line_number - self.context) else m.line_number;
        const end = if (self.context > 0) @min(len, m.line_number + self.context) else m.line_number;
        var current = start;
        while (current <= end) : (current += 1) {
            const index = current - 1;
            var text: []const u8 = "";
            if (index >= 0 and index < len and @floor(index) == index) text = lines[@intFromFloat(index)];
            // `lineText.replace(/\r/g, "")`: none are left after the line normalization.
            if (current == m.line_number) {
                try self.pushRow(true, shown, current, text);
            } else {
                try self.pushRow(false, shown, current, text);
            }
        }
    }
};

/// Counts rg's `match` events as its stdout arrives (the same event test as `format`), so the child can be
/// stopped at the limit without waiting for the rest of the tree.
const Watch = struct {
    limit: f64,
    count: f64 = 0,
    /// Bytes of stdout already counted: always up to and including a line feed.
    processed: usize = 0,

    fn onData(data: ?*anyopaque, stdout: []const u8) bool {
        const self: *Watch = @ptrCast(@alignCast(data.?));
        const end = (std.mem.lastIndexOfScalar(u8, stdout, '\n') orelse return false) + 1;
        if (end <= self.processed) return false;
        var lines: pi_search.Lines = .{ .text = stdout[self.processed..end] };
        while (lines.next()) |line| {
            if (jstext.trim(line).len == 0 or line.len > max_json_line_bytes) continue;
            if (!isMatchEvent(line)) continue;
            self.count += 1;
            if (self.count >= self.limit) return true;
        }
        self.processed = end;
        return false;
    }
};

fn isMatchEvent(line: []const u8) bool {
    var buffer: [4096]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&buffer);
    // A line too big for the scratch buffer is parsed on the heap-free path below: only `type` matters.
    const event = std.json.parseFromSliceLeaky(Value, fixed.allocator(), line, .{}) catch return isMatchEventHeap(line);
    return eventIsMatch(event);
}

fn isMatchEventHeap(line: []const u8) bool {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const event = std.json.parseFromSliceLeaky(Value, arena.allocator(), line, .{}) catch return false;
    return eventIsMatch(event);
}

fn eventIsMatch(event: Value) bool {
    if (event != .object) return false;
    const kind = event.object.get("type") orelse return false;
    return kind == .string and std.mem.eql(u8, kind.string, "match");
}

fn isCanceled(cancel: ?*tools.CancelSrc) bool {
    return if (cancel) |src| src.isCanceled() else false;
}

const aborted_text = "Operation aborted";

/// Pi's `grep.execute`.
pub fn execute(alloc: Allocator, cwd: []const u8, home: ?[]const u8, args: Args, deps: Deps, cancel: ?*tools.CancelSrc) Error!Outcome {
    if (isCanceled(cancel)) return pi_search.fail(alloc, .exec, aborted_text, .{});
    const rg_path = (try pi_proc.locate(alloc, deps.bin_dir, deps.path_env, .rg)) orelse
        return pi_search.fail(alloc, .not_found, "ripgrep (rg) is not available and could not be downloaded", .{});
    defer alloc.free(rg_path);
    const raw_path: []const u8 = if (args.path) |p| (if (p.len == 0) "." else p) else ".";
    const target = try pi_exec.targetOf(alloc, raw_path, args.resolved_abs, cwd, home);
    defer target.deinit(alloc);
    const search_path = target.abs;

    const host_abs = pi_exec.hostPath(alloc, search_path) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidArgs => return pi_search.fail(alloc, .not_found, "Path not found: {s}", .{search_path}),
    };
    defer alloc.free(host_abs);
    const stat = iog.statFile(iog.cwd(), host_abs) catch return pi_search.fail(alloc, .not_found, "Path not found: {s}", .{search_path});
    const is_directory = stat.kind == .directory;

    const context: f64 = if (args.context) |c| (if (c > 0) c else 0) else 0;
    const limit: f64 = @max(1.0, args.limit orelse default_limit);

    const argv_args = try buildArgs(alloc, args, search_path);
    defer argv_args.deinit(alloc);
    for (argv_args.items, 0..) |item, index| {
        if (std.mem.indexOfScalar(u8, item, 0) != null) {
            const name = try std.fmt.allocPrint(alloc, "args[{d}]", .{index});
            defer alloc.free(name);
            const text = pi_exec.nulError(alloc, name, item) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.InvalidArgs => return pi_search.fail(alloc, .invalid_args, "pz: the argument cannot be passed to ripgrep", .{}),
            };
            return .{ .failed = .{ .text = text, .kind = .invalid_args } };
        }
    }
    if (is_windows and pi_find.windowsCommandLineUnits(rg_path, argv_args.items) + 1 > pi_find.max_command_units) {
        return pi_search.fail(alloc, .exec, "spawn ENAMETOOLONG", .{});
    }
    const argv = try alloc.alloc([]const u8, argv_args.items.len + 1);
    defer alloc.free(argv);
    argv[0] = rg_path;
    for (argv_args.items, 1..) |item, i| argv[i] = item;
    // Pi streams rg's stdout and kills rg at the match limit (`grep.js:114-119,154-173`) or on abort (`:182-185`).
    var watch: Watch = .{ .limit = limit };
    const streamed = deps.runner.stream(alloc, argv, .{ .data = &watch, .on_data = Watch.onData, .cancel = cancel }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.SpawnFailed => return pi_search.fail(alloc, .exec, "Failed to run ripgrep: {s}", .{deps.runner.spawnMessage()}),
        error.OutputTooLarge => return pi_search.fail(alloc, .io, "pz: ripgrep printed more than {d} bytes; refine the pattern", .{pi_proc.max_stdout_bytes}),
    };
    const ran = streamed.run;
    defer ran.deinit(alloc);
    if (streamed.end == .canceled or isCanceled(cancel)) return pi_search.fail(alloc, .exec, aborted_text, .{});
    return format(alloc, search_path, is_directory, context, limit, ran);
}

/// Everything after rg exits, from its captured output (`grep.js:114-236`).
pub fn format(alloc: Allocator, search_path: []const u8, is_directory: bool, context: f64, limit: f64, ran: pi_proc.RunResult) error{OutOfMemory}!Outcome {
    var matches: std.ArrayList(Match) = .empty;
    defer freeMatches(alloc, &matches);
    var match_count: f64 = 0;
    var limit_reached = false;
    var lines: pi_search.Lines = .{ .text = ran.stdout };
    while (lines.next()) |line| {
        if (jstext.trim(line).len == 0 or match_count >= limit) continue;
        if (line.len > max_json_line_bytes) return pi_search.fail(alloc, .io, "pz: ripgrep printed a line over {d} bytes", .{max_json_line_bytes});
        var arena = std.heap.ArenaAllocator.init(alloc);
        defer arena.deinit();
        const event = std.json.parseFromSliceLeaky(Value, arena.allocator(), line, .{}) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => continue,
        };
        if (event != .object) continue;
        const kind = event.object.get("type") orelse continue;
        if (kind != .string or !std.mem.eql(u8, kind.string, "match")) continue;
        match_count += 1;
        const data = event.object.get("data") orelse Value{ .null = {} };
        if (data == .object) {
            const path_text: ?[]const u8 = blk: {
                const p = data.object.get("path") orelse break :blk null;
                if (p != .object) break :blk null;
                const t = p.object.get("text") orelse break :blk null;
                break :blk if (t == .string and t.string.len > 0) t.string else null;
            };
            const number: ?f64 = blk: {
                const n = data.object.get("line_number") orelse break :blk null;
                break :blk switch (n) {
                    .integer => |i| @as(f64, @floatFromInt(i)),
                    .float => |f| f,
                    else => null,
                };
            };
            const text: ?[]const u8 = blk: {
                const l = data.object.get("lines") orelse break :blk null;
                if (l != .object) break :blk null;
                const t = l.object.get("text") orelse break :blk null;
                break :blk if (t == .string) t.string else null;
            };
            if (path_text != null and number != null) {
                const owned_path = try alloc.dupe(u8, path_text.?);
                errdefer alloc.free(owned_path);
                const owned_text: ?[]u8 = if (text) |t| try alloc.dupe(u8, t) else null;
                errdefer if (owned_text) |t| alloc.free(t);
                try matches.append(alloc, .{ .path = owned_path, .line_number = number.?, .text = owned_text });
            }
        }
        if (match_count >= limit) limit_reached = true;
    }
    if (!limit_reached and (ran.code == null or (ran.code.? != 0 and ran.code.? != 1))) {
        const trimmed = jstext.trim(ran.stderr);
        if (trimmed.len > 0) return .{ .failed = .{ .text = try alloc.dupe(u8, trimmed), .kind = .exec } };
        if (ran.code) |code| return pi_search.fail(alloc, .exec, "ripgrep exited with code {d}", .{code});
        return pi_search.fail(alloc, .exec, "ripgrep exited with code null", .{});
    }
    if (match_count == 0) return pi_search.okText(alloc, "No matches found");

    var formatter: Formatter = .{
        .alloc = alloc,
        .search_path = search_path,
        .is_directory = is_directory,
        .context = context,
        .cache = .{ .alloc = alloc },
        .acc = .{ .alloc = alloc },
    };
    defer formatter.deinit();
    for (matches.items) |m| {
        formatter.formatMatch(m) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.TooLarge => return pi_search.fail(alloc, .io, "pz: {s} is larger than {d} bytes; grep cannot print its context", .{ m.path, pi_exec.max_file_bytes }),
        };
    }
    return pi_search.finish(alloc, &formatter.acc, .{
        .limit_reached = limit_reached,
        .limit = limit,
        .key = "matchLimitReached",
        .label = "matches",
        .hint = ", or refine pattern",
        .lines_truncated = formatter.lines_truncated,
    });
}
