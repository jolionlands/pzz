//! Slice C increment 1: the Pi-profile `ls` tool, a port of the installed Pi 0.85.1
//! `dist/core/tools/ls.js` (the spec; line numbers below are that file's).
//!
//!   * path: `resolveToCwd(path || ".", cwd)` (`ls.js:40`), the CORE-B resolver `pi_exec.targetOf`;
//!   * `Path not found: <abs>` when the path cannot be stat-ed (`ls.js:43-46`, `access(F_OK)`),
//!     `Not a directory: <abs>` when it is not a directory (`ls.js:48-52`, links followed),
//!     `Cannot read directory: <Node message>` when it cannot be read (`ls.js:54-61`);
//!   * entries sorted by `a.toLowerCase().localeCompare(b.toLowerCase())` (`ls.js:63`; `pi_collate.zig`),
//!     a stable sort, so ties keep the `readdir` order;
//!   * an entry whose `stat` fails is skipped and not counted, a directory (links followed) gets `/`
//!     (`ls.js:67-84`); the entry limit (`limit ?? 500`, an unclamped f64) stops the walk at the top of
//!     an iteration, so a limit equal to the count raises no notice (`ls.js:66-71`);
//!   * `(empty directory)` with no details when nothing was listed (`ls.js:86-89`);
//!   * the rows joined by `\n` go through `truncateHead` with the 50 KiB limit (`ls.js:90-93`);
//!     notices `N entries limit reached. Use limit=2N for more` and `50.0KB limit reached`, joined with
//!     `. ` and appended as `\n\n[...]` (`ls.js:96-106`); details `{entryLimitReached, truncation}`
//!     (`ls.js:94-111`).
//!
//! Directories are opened through `path_guard.openDirMode(.., false)`: owner ruling T3 (no cwd wall in a
//! Pi profile run), with the link floor and device-path rejection of the checked walk intact.
const std = @import("std");
const builtin = @import("builtin");
const iog = @import("iog");
const tools = @import("../tools.zig");
const jstext = @import("../jstext.zig");
const pi_exec = @import("pi_exec.zig");
const pi_search = @import("pi_search.zig");
const pi_collate = @import("pi_collate.zig");
const path_guard = @import("path_guard.zig");
const shared = @import("shared.zig");

const Allocator = std.mem.Allocator;

pub const default_limit: f64 = 500;
/// pz bounds (DV10, named errors): Pi would hold any number of entries in memory.
pub const max_entries: usize = 4_194_304;
pub const max_name_bytes: usize = 128 * 1024 * 1024;

/// The Pi `ls` arguments after validation: `{ path?: string, limit?: number }`.
pub const Args = struct {
    path: ?[]const u8 = null,
    limit: ?f64 = null,
    /// Node's absolute path when the loop already resolved it.
    resolved_abs: ?[]const u8 = null,
};

/// `Args` of the validated Pi arguments (`call.pi_args`, an object `{ path?, limit? }`; other
/// properties were already rejected or ignored by the schema check).
pub fn argsFromValue(value: std.json.Value) error{InvalidArgs}!Args {
    if (value != .object) return error.InvalidArgs;
    var args: Args = .{};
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

pub const Failed = pi_search.Failed;
pub const Ok = pi_search.Ok;
pub const Outcome = pi_search.Outcome;

pub const Error = error{ OutOfMemory, NoCwd, UnsupportedFileUrlAuthority };

const aborted_text = "Operation aborted";

const fail = pi_search.fail;

fn isCanceled(cancel: ?*tools.CancelSrc) bool {
    return if (cancel) |src| src.isCanceled() else false;
}

pub const Entry = struct {
    /// The name as the file system reports it (used to stat).
    raw: []u8,
    /// The name as Node decodes it (what Pi sorts and prints).
    shown: []u8,
};

/// Node decodes a name as UTF-8 with U+FFFD for invalid bytes; on Windows the names are UTF-16 and a
/// lone surrogate becomes U+FFFD when the result is encoded.
fn shownName(alloc: Allocator, raw: []const u8) Allocator.Error![]u8 {
    if (builtin.os.tag == .windows) {
        return pi_exec.hostText(alloc, raw) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidArgs => return replaceInvalid(alloc, raw),
        };
    }
    return replaceInvalid(alloc, raw);
}

fn replaceInvalid(alloc: Allocator, raw: []const u8) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    var decoder: pi_exec.Utf8Decoder = .{};
    try decoder.feed(alloc, &out, raw);
    try decoder.finish(alloc, &out);
    return out.toOwnedSlice(alloc);
}

fn freeEntries(alloc: Allocator, entries: *std.ArrayList(Entry)) void {
    for (entries.items) |entry| {
        alloc.free(entry.raw);
        alloc.free(entry.shown);
    }
    entries.deinit(alloc);
}

fn lessEntry(_: void, a: Entry, b: Entry) bool {
    return pi_collate.compare(a.shown, b.shown) == .lt;
}

fn lessRaw(_: void, a: Entry, b: Entry) bool {
    return std.mem.order(u8, a.raw, b.raw) == .lt;
}

/// Pi's order: libuv's `scandir` hands Node the names sorted by `alphasort` on POSIX (byte order in the
/// C locale Node runs in), and `Array.prototype.sort` is stable, so names that tie under the collation
/// (`a\x01b` and `ab`: a control character is ignorable) keep byte order. Windows lists in file system
/// order and the stable sort keeps whatever the listing gave.
pub fn sortEntries(entries: []Entry) void {
    if (builtin.os.tag != .windows) std.sort.block(Entry, entries, {}, lessRaw);
    std.sort.block(Entry, entries, {}, lessEntry);
}

/// The Node message of a failed `readdir`: `CODE: description, scandir 'path'`.
fn scandirMessage(alloc: Allocator, err: anyerror, abs: []const u8) Allocator.Error![]u8 {
    const code: []const u8 = switch (err) {
        error.AccessDenied, error.PermissionDenied => "EACCES",
        error.FileNotFound => "ENOENT",
        error.NotDir => "ENOTDIR",
        else => {
            return std.fmt.allocPrint(alloc, "EIO: i/o error, scandir '{s}'", .{abs});
        },
    };
    return pi_exec.nodeError(alloc, code, "scandir", abs);
}

/// Pi's `ls.execute`. `cwd` is the tool context's working directory, which is also the process's.
pub fn execute(alloc: Allocator, cwd: []const u8, home: ?[]const u8, args: Args, cancel: ?*tools.CancelSrc) Error!Outcome {
    if (isCanceled(cancel)) return fail(alloc, .exec, aborted_text, .{});
    const raw_path: []const u8 = if (args.path) |p| (if (p.len == 0) "." else p) else ".";
    const target = try pi_exec.targetOf(alloc, raw_path, args.resolved_abs, cwd, home);
    defer target.deinit(alloc);
    const limit = args.limit orelse default_limit;
    const abs = target.abs;

    // `exists` then `stat`: any failure to stat is "not found"; a path with NUL cannot exist.
    const host_abs = pi_exec.hostPath(alloc, abs) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidArgs => return fail(alloc, .not_found, "Path not found: {s}", .{abs}),
    };
    defer alloc.free(host_abs);
    const stat = iog.statFile(iog.cwd(), host_abs) catch return fail(alloc, .not_found, "Path not found: {s}", .{abs});
    if (stat.kind != .directory) return fail(alloc, .invalid_args, "Not a directory: {s}", .{abs});

    // Owner ruling T3: no cwd wall in a Pi profile run. The link floor and device rejection stay.
    var dir = path_guard.openDirMode(alloc, host_abs, .{ .iterate = true }, false) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            const message = try scandirMessage(alloc, err, abs);
            defer alloc.free(message);
            return fail(alloc, .io, "Cannot read directory: {s}", .{message});
        },
    };
    defer dir.close(iog.get());

    var entries: std.ArrayList(Entry) = .empty;
    defer freeEntries(alloc, &entries);
    var name_bytes: usize = 0;
    var it = dir.iterate();
    while (true) {
        const next = it.next(iog.get()) catch |err| {
            const message = try scandirMessage(alloc, err, abs);
            defer alloc.free(message);
            return fail(alloc, .io, "Cannot read directory: {s}", .{message});
        };
        const ent = next orelse break;
        if (entries.items.len >= max_entries or name_bytes +| ent.name.len > max_name_bytes) {
            return fail(alloc, .io, "pz: {s} has more than {d} entries or {d} bytes of names; ls cannot list it", .{ abs, max_entries, max_name_bytes });
        }
        if (entries.items.len % 1024 == 0 and isCanceled(cancel)) return fail(alloc, .exec, aborted_text, .{});
        name_bytes += ent.name.len;
        const raw = try alloc.dupe(u8, ent.name);
        errdefer alloc.free(raw);
        const shown = try shownName(alloc, ent.name);
        errdefer alloc.free(shown);
        try entries.append(alloc, .{ .raw = raw, .shown = shown });
    }
    if (isCanceled(cancel)) return fail(alloc, .exec, aborted_text, .{});

    sortEntries(entries.items);

    var acc: pi_search.HeadAccumulator = .{ .alloc = alloc };
    defer acc.deinit();
    var listed: usize = 0;
    var limit_reached = false;
    for (entries.items) |entry| {
        // `results.length >= effectiveLimit`, as f64.
        if (@as(f64, @floatFromInt(listed)) >= limit) {
            limit_reached = true;
            break;
        }
        if (listed % 1024 == 0 and isCanceled(cancel)) return fail(alloc, .exec, aborted_text, .{});
        const entry_stat = dir.statFile(iog.get(), entry.raw, .{}) catch continue;
        try acc.appendRow(entry.shown);
        if (entry_stat.kind == .directory) try acc.append("/");
        listed += 1;
    }
    if (listed == 0) {
        const text = try alloc.dupe(u8, "(empty directory)");
        return .{ .ok = .{ .text = text } };
    }

    return pi_search.finish(alloc, &acc, .{ .limit_reached = limit_reached, .limit = limit, .key = "entryLimitReached", .label = "entries" });
}

/// What the tool handler returns to the loop for `outcome` (the text is copied; the caller still owns
/// `outcome`). `now_ms` stamps the result as the other Pi tools do.
pub fn toResult(alloc: Allocator, call_id: []const u8, now_ms: i64, outcome: Outcome) error{OutOfMemory}!tools.Result {
    const text = switch (outcome) {
        .ok => |ok| ok.text,
        .failed => |f| f.text,
    };
    const chunk = try alloc.dupe(u8, text);
    var res = shared.buildResult(alloc, call_id, now_ms, chunk, std.math.maxInt(usize), chunk.len) catch |err| {
        alloc.free(chunk);
        return err;
    };
    errdefer shared.deinitResult(alloc, res);
    switch (outcome) {
        .ok => |ok| if (ok.details_json) |json| {
            res.details_json = try alloc.dupe(u8, json);
            res.details_owned = true;
        },
        .failed => |f| res.final = .{ .failed = .{ .kind = f.kind, .msg = res.out[0].chunk } },
    }
    return res;
}

/// The Pi `ls` handler for the tool registry. The call carries the validated arguments in `args`; the
/// loop (or `builtin.zig`) maps `{path, limit}` of the model's JSON onto `Args`.
pub const Handler = struct {
    alloc: Allocator,
    now_ms: i64 = 0,

    pub fn run(self: Handler, call: tools.Call, args: Args) !tools.Result {
        const context = call.context orelse return error.InvalidArgs;
        const home: ?[]const u8 = if (context.pi) |pi| pi.home else null;
        const outcome = execute(self.alloc, context.cwd, home, args, call.cancel) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.NoCwd => return error.Io,
            error.UnsupportedFileUrlAuthority => return error.UnsupportedFileUrlAuthority,
        };
        defer outcome.deinit(self.alloc);
        return toResult(self.alloc, call.id, self.now_ms, outcome);
    }

    pub fn deinitResult(self: Handler, res: tools.Result) void {
        shared.deinitResult(self.alloc, res);
    }
};
