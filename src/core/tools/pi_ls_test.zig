//! Slice C increment 1: what the model receives from `ls` in a Pi-profile run, replayed from the
//! installed Pi 0.85.1 `ls` tool (`dist/core/tools/ls.js`).
//!
//! `pi_ls_reference_posix.json` / `pi_ls_reference_win32.json` are the output of
//! `tools/slice_c_oracle/ls_oracle.mjs` (recorded on macOS arm64 and Windows 11 arm64, Node 25.9.0,
//! ICU 78.2); `ls_oracle.mjs --check` re-records and compares byte for byte. Every case recreates its
//! fixture in a test directory, makes it the working directory and compares the text, the error flag
//! and `details` (key order included) with Pi's.
const std = @import("std");
const builtin = @import("builtin");
const iog = @import("iog");
const tools = @import("../tools.zig");
const path_guard = @import("path_guard.zig");
const pi_ls = @import("pi_ls.zig");

const Allocator = std.mem.Allocator;
const Value = std.json.Value;

const is_windows = builtin.os.tag == .windows;
const reference = if (is_windows) @embedFile("pi_ls_reference_win32.json") else @embedFile("pi_ls_reference_posix.json");
/// Cases recorded for this platform (the link cases are POSIX only).
const case_count: usize = if (is_windows) 34 else 37;

/// A case pz answers differently, and what it answers instead. The replay still runs the case and
/// requires exactly this text, so an exception cannot hide a regression.
const Exception = struct { name: []const u8, why: []const u8, text: []const u8 };

const exceptions = [_]Exception{
    .{
        .name = "x-ls-sort-nonascii",
        .why = "DV7 (owner ruling T11/D7): ICU sorts the emoji before every letter; pz's approximation orders symbols after CJK",
        .text = "\u{c5}\n\u{e4}\ne\n\u{e9}\n\u{130}\nn\n\u{f1}\no\nz\n\u{65e5}\u{672c}\n\u{1f600}",
    },
};

fn exceptionFor(name: []const u8) ?Exception {
    for (exceptions) |e| if (std.mem.eql(u8, e.name, name)) return e;
    return null;
}

fn replaceAll(alloc: Allocator, text: []const u8, needle: []const u8, with: []const u8) ![]u8 {
    return std.mem.replaceOwned(u8, alloc, text, needle, with);
}

/// Pi's `norm`: the case directory becomes `$CWD`, in both separator spellings.
fn normalize(alloc: Allocator, text: []const u8, cwd: []const u8) ![]u8 {
    const first = try replaceAll(alloc, text, cwd, "$CWD");
    defer alloc.free(first);
    const forward = try alloc.dupe(u8, cwd);
    defer alloc.free(forward);
    std.mem.replaceScalar(u8, forward, '\\', '/');
    return replaceAll(alloc, first, forward, "$CWD");
}

fn ensureParent(dir: std.Io.Dir, rel: []const u8) !void {
    if (std.fs.path.dirname(rel)) |parent| try dir.createDirPath(iog.get(), parent);
}

fn decodeBase64(alloc: Allocator, text: []const u8) ![]u8 {
    const decoder = std.base64.standard.Decoder;
    const out = try alloc.alloc(u8, try decoder.calcSizeForSlice(text));
    errdefer alloc.free(out);
    try decoder.decode(out, text);
    return out;
}

fn applySetup(arena: Allocator, parent_dir: std.Io.Dir, case_dir_in: std.Io.Dir, ops: []const Value) !void {
    for (ops) |op| {
        const kind = op.object.get("op").?.string;
        var rel = op.object.get("path").?.string;
        // A path that starts with "../" lies beside the case directory (the T3 outside-cwd cases).
        var case_dir = case_dir_in;
        if (std.mem.startsWith(u8, rel, "../")) {
            case_dir = parent_dir;
            rel = rel[3..];
        }
        if (std.mem.eql(u8, kind, "dir")) {
            try case_dir.createDirPath(iog.get(), rel);
        } else if (std.mem.eql(u8, kind, "file")) {
            try ensureParent(case_dir, rel);
            const data = try decodeBase64(arena, op.object.get("base64").?.string);
            try case_dir.writeFile(iog.get(), .{ .sub_path = rel, .data = data });
        } else if (std.mem.eql(u8, kind, "files")) {
            if (rel.len > 0) try case_dir.createDirPath(iog.get(), rel);
            for (op.object.get("names").?.array.items) |name| {
                const sub = if (rel.len == 0) name.string else try std.fs.path.join(arena, &.{ rel, name.string });
                try case_dir.writeFile(iog.get(), .{ .sub_path = sub, .data = "" });
            }
        } else if (std.mem.eql(u8, kind, "link")) {
            if (is_windows) return error.LinkCaseOnWindows;
            try case_dir.symLink(iog.get(), op.object.get("target").?.string, rel, .{ .is_directory = true });
        } else return error.UnknownSetupOp;
    }
}

/// Structural equality in which object key order matters (it is the order of `JSON.stringify`).
fn sameJson(a: Value, b: Value) bool {
    switch (a) {
        .integer => |x| return switch (b) {
            .integer => |y| x == y,
            .float => |y| @as(f64, @floatFromInt(x)) == y,
            else => false,
        },
        .float => |x| return switch (b) {
            .float => |y| x == y,
            .integer => |y| x == @as(f64, @floatFromInt(y)),
            else => false,
        },
        .string => |x| return b == .string and std.mem.eql(u8, x, b.string),
        .bool => |x| return b == .bool and x == b.bool,
        .null => return b == .null,
        .array => |x| {
            if (b != .array or x.items.len != b.array.items.len) return false;
            for (x.items, b.array.items) |l, r| if (!sameJson(l, r)) return false;
            return true;
        },
        .object => |x| {
            if (b != .object or x.count() != b.object.count()) return false;
            for (x.keys(), x.values(), b.object.keys(), b.object.values()) |lk, lv, rk, rv| {
                if (!std.mem.eql(u8, lk, rk) or !sameJson(lv, rv)) return false;
            }
            return true;
        },
        .number_string => |x| return b == .number_string and std.mem.eql(u8, x, b.number_string),
    }
}

fn limitOf(args: Value) ?f64 {
    const v = args.object.get("limit") orelse return null;
    return switch (v) {
        .integer => |i| @floatFromInt(i),
        .float => |f| f,
        else => null,
    };
}

const Outcome = pi_ls.Outcome;
const Ran = struct { outcome: Outcome, cwd: []u8 };

/// Runs one recorded case; the case directory is the process working directory while it runs.
fn runCase(alloc: Allocator, arena: Allocator, tmp: std.Io.Dir, name: []const u8, setup: []const Value, args: Value) !Ran {
    const rel = try std.fs.path.join(arena, &.{ "c", name });
    try tmp.createDirPath(iog.get(), rel);
    var cases_dir = try tmp.openDir(iog.get(), "c", .{});
    defer cases_dir.close(iog.get());
    var case_dir = try tmp.openDir(iog.get(), rel, .{ .iterate = true });
    defer case_dir.close(iog.get());
    try applySetup(arena, cases_dir, case_dir, setup);
    const cwd = try iog.realpathAlloc(alloc, case_dir, ".");
    errdefer alloc.free(cwd);
    var guard = try path_guard.CwdGuard.enter(case_dir);
    defer guard.deinit();
    var path: ?[]const u8 = null;
    if (args.object.get("path")) |p| path = try replaceAll(arena, p.string, "$CWD", cwd);
    const outcome = try pi_ls.execute(alloc, cwd, null, .{ .path = path, .limit = limitOf(args) }, null);
    return .{ .outcome = outcome, .cwd = cwd };
}

test "CC1b ls replays every recorded Pi case" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const root = try std.json.parseFromSliceLeaky(Value, arena, reference, .{});
    try std.testing.expectEqualStrings(if (is_windows) "win32" else "posix", root.object.get("platform").?.string);
    try std.testing.expectEqualStrings("0.85.1", root.object.get("piPackage").?.string);
    const cases = root.object.get("cases").?.array.items;
    try std.testing.expectEqual(case_count, cases.len);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var exceptions_used: usize = 0;
    var errors_seen: usize = 0;
    var details_seen: usize = 0;
    for (cases) |case| {
        const name = case.object.get("name").?.string;
        const setup = case.object.get("setup").?.array.items;
        const ran = try runCase(std.testing.allocator, arena, tmp.dir, name, setup, case.object.get("args").?);
        defer std.testing.allocator.free(ran.cwd);
        defer ran.outcome.deinit(std.testing.allocator);
        const expect = case.object.get("result").?;
        const want_error = expect.object.get("isError").?.bool;
        const want_text = expect.object.get("content").?.array.items[0].object.get("text").?.string;
        const got_text = switch (ran.outcome) {
            .ok => |ok| ok.text,
            .failed => |f| f.text,
        };
        const normalized = try normalize(std.testing.allocator, got_text, ran.cwd);
        defer std.testing.allocator.free(normalized);
        const exception = exceptionFor(name);
        const expected_text = if (exception) |e| e.text else want_text;
        if (exception != null) exceptions_used += 1;
        if (!std.mem.eql(u8, expected_text, normalized) or want_error != (ran.outcome == .failed)) {
            std.debug.print("ls case {s}:\n--- expected (error={}) ---\n{s}\n--- got ---\n{s}\n", .{ name, want_error, expected_text, normalized });
            return error.TestExpectedEqual;
        }
        if (want_error) {
            errors_seen += 1;
            continue;
        }
        // details: Pi's `undefined` is recorded as null.
        const want_details = expect.object.get("details").?;
        if (want_details == .null) {
            try std.testing.expect(ran.outcome.ok.details_json == null);
        } else {
            details_seen += 1;
            const json = ran.outcome.ok.details_json orelse {
                std.debug.print("ls case {s}: Pi has details, pz has none\n", .{name});
                return error.TestExpectedEqual;
            };
            const got_details = try std.json.parseFromSliceLeaky(Value, arena, json, .{});
            if (!sameJson(want_details, got_details)) {
                std.debug.print("ls case {s}: details differ\nexpected {any}\ngot {s}\n", .{ name, want_details, json });
                return error.TestExpectedEqual;
            }
        }
    }
    // Not vacuous: the corpus has errors, details with both keys, and exactly the listed exceptions.
    try std.testing.expectEqual(exceptions.len, exceptions_used);
    try std.testing.expect(errors_seen >= 4);
    try std.testing.expect(details_seen >= 6);
}

test "CC1b ls: the exception is a real difference (a listed exception that starts to equal Pi must be removed)" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const root = try std.json.parseFromSliceLeaky(Value, arena_state.allocator(), reference, .{});
    for (root.object.get("cases").?.array.items) |case| {
        const name = case.object.get("name").?.string;
        const e = exceptionFor(name) orelse continue;
        const want = case.object.get("result").?.object.get("content").?.array.items[0].object.get("text").?.string;
        try std.testing.expect(!std.mem.eql(u8, want, e.text));
    }
}

fn okText(alloc: Allocator, tmp: std.Io.Dir, name: []const u8, ops: []const Value, args_json: []const u8) !Ran {
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const args = try std.json.parseFromSliceLeaky(Value, arena, args_json, .{});
    return runCase(alloc, arena, tmp, name, ops, args);
}

test "CC3c ls: absurd limits never trap and follow Pi's f64 comparison" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const setup = try std.json.parseFromSliceLeaky(Value, arena_state.allocator(),
        \\[{"op":"files","path":"","names":["a","b","c","d"]}]
    , .{});
    // 1e999 is Infinity in JavaScript: every entry is listed and no notice is raised.
    const ran = try okText(std.testing.allocator, tmp.dir, "inf", setup.array.items, "{\"limit\":1e999}");
    defer std.testing.allocator.free(ran.cwd);
    defer ran.outcome.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("a\nb\nc\nd", ran.outcome.ok.text);
    // -1e21 and 0: nothing listed.
    for ([_][]const u8{ "{\"limit\":-1e21}", "{\"limit\":0}", "{\"limit\":-0.5}" }, 0..) |json, i| {
        const name = try std.fmt.allocPrint(arena_state.allocator(), "none{d}", .{i});
        const r = try okText(std.testing.allocator, tmp.dir, name, setup.array.items, json);
        defer std.testing.allocator.free(r.cwd);
        defer r.outcome.deinit(std.testing.allocator);
        try std.testing.expectEqualStrings("(empty directory)", r.outcome.ok.text);
    }
    // 2.5: three entries, because the check runs at the top of an iteration (a fourth entry exists).
    const r = try okText(std.testing.allocator, tmp.dir, "frac", setup.array.items, "{\"limit\":2.5}");
    defer std.testing.allocator.free(r.cwd);
    defer r.outcome.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("a\nb\nc\n\n[2.5 entries limit reached. Use limit=5 for more]", r.outcome.ok.text);
}

fn runForSweep(alloc: Allocator) anyerror!void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var names: [8][]const u8 = undefined;
    inline for (&names, 0..) |*slot, i| slot.* = "entry" ++ [_]u8{'0' + i} ++ ".txt";
    try tmp.dir.createDirPath(iog.get(), "sub");
    for (names) |n| try tmp.dir.writeFile(iog.get(), .{ .sub_path = n, .data = "" });
    const cwd = try iog.realpathAlloc(std.testing.allocator, tmp.dir, ".");
    defer std.testing.allocator.free(cwd);
    var guard = try path_guard.CwdGuard.enter(tmp.dir);
    defer guard.deinit();
    const outcome = try pi_ls.execute(alloc, cwd, null, .{ .limit = 6 }, null);
    defer outcome.deinit(alloc);
    try std.testing.expect(outcome.ok.details_json != null);
}

fn sweep(comptime run: fn (Allocator) anyerror!void) !void {
    var index: usize = 0;
    while (true) : (index += 1) {
        var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = index, .resize_fail_index = 0 });
        if (run(failing.allocator())) |_| {
            if (!failing.has_induced_failure) return;
            return error.FailureSwallowed;
        } else |err| {
            if (err != error.OutOfMemory) return err;
        }
    }
}

test "CC2f ls: allocation-failure sweep over a resize-declining backing, then a plain run" {
    try sweep(runForSweep);
    try runForSweep(std.testing.allocator);
}

test "CC3a ls handler: result shape the loop consumes (text, details, failure kind)" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "one", .data = "" });
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "two", .data = "" });
    const cwd = try iog.realpathAlloc(std.testing.allocator, tmp.dir, ".");
    defer std.testing.allocator.free(cwd);
    var guard = try path_guard.CwdGuard.enter(tmp.dir);
    defer guard.deinit();
    const handler: pi_ls.Handler = .{ .alloc = std.testing.allocator, .now_ms = 7 };
    const call: tools.Call = .{ .id = "ls1", .kind = .ls, .args = .{ .ls = .{} }, .src = .model, .at_ms = 0, .context = .{ .cwd = cwd, .session_id = "s", .pi = .{} } };
    const res = try handler.run(call, .{ .limit = 1 });
    defer handler.deinitResult(res);
    try std.testing.expectEqual(@as(usize, 1), res.out.len);
    try std.testing.expectEqualStrings("one\n\n[1 entries limit reached. Use limit=2 for more]", res.out[0].chunk);
    try std.testing.expectEqualStrings("{\"entryLimitReached\":1}", res.details_json.?);
    try std.testing.expect(res.final == .ok);
    const bad = try handler.run(call, .{ .path = "nope" });
    defer handler.deinitResult(bad);
    try std.testing.expect(bad.final == .failed);
    try std.testing.expectEqual(tools.Result.ErrKind.not_found, bad.final.failed.kind);
    try std.testing.expect(std.mem.startsWith(u8, bad.out[0].chunk, "Path not found: "));
    try std.testing.expect(bad.details_json == null);
}

test "CC3a ls: native path_guard.openDir keeps the cwd wall, openDirMode without the wall lists outside (T3)" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var other = std.testing.tmpDir(.{});
    defer other.cleanup();
    try other.dir.writeFile(iog.get(), .{ .sub_path = "x", .data = "" });
    const outside = try iog.realpathAlloc(std.testing.allocator, other.dir, ".");
    defer std.testing.allocator.free(outside);
    var guard = try path_guard.CwdGuard.enter(tmp.dir);
    defer guard.deinit();
    try std.testing.expectError(error.AccessDenied, path_guard.openDir(std.testing.allocator, outside, .{ .iterate = true }));
    var dir = try path_guard.openDirMode(std.testing.allocator, outside, .{ .iterate = true }, false);
    defer dir.close(iog.get());
    var it = dir.iterate();
    const first = (try it.next(iog.get())).?;
    try std.testing.expectEqualStrings("x", first.name);
    // The wall flag true is the native behavior.
    try std.testing.expectError(error.AccessDenied, path_guard.openDirMode(std.testing.allocator, outside, .{ .iterate = true }, true));
}

test "CC3a ls: openDirMode with iterate lists a nested absolute directory (Linux O_PATH regression)" {
    // openPosixPath is Linux-only (path_guard returns UnsupportedPlatform elsewhere);
    // Windows uses its own openDirPath, which already honours `iterate`.
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(iog.get(), "sub/inner");
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "sub/inner/victim.txt", .data = "x" });
    const root = try iog.realpathAlloc(a, tmp.dir, ".");
    defer a.free(root);
    const sub = try std.fs.path.join(a, &.{ root, "sub" });
    defer a.free(sub);
    var dir = try path_guard.openDirMode(a, sub, .{ .iterate = true }, false);
    defer dir.close(iog.get());
    // The leaf used to be opened O_PATH, which no read or seek can use, so listing panicked.
    const flags: c_uint = @bitCast(std.c.fcntl(dir.handle, @intCast(std.posix.F.GETFL), @as(c_uint, 0)));
    try std.testing.expectEqual(@as(c_uint, 0), flags & 0o10000000);
    var it = dir.iterate();
    const first = (try it.next(iog.get())).?;
    try std.testing.expectEqualStrings("inner", first.name);
    try std.testing.expect((try it.next(iog.get())) == null);
}

test "CC3a ls: a cancelled call answers Pi's text and touches nothing" {
    const Src = struct {
        cancel_src: tools.CancelSrc = .{ .vt = &tools.CancelSrc.Bind(@This(), @This().isCanceled).vt },
        fn isCanceled(_: *@This()) bool {
            return true;
        }
    };
    var src: Src = .{};
    const outcome = try pi_ls.execute(std.testing.allocator, "/nonexistent-cwd", null, .{}, &src.cancel_src);
    defer outcome.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("Operation aborted", outcome.failed.text);
}
