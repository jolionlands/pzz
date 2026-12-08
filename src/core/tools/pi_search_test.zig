//! Slice C increments 3 and 4: what the model receives from `find` and `grep` in a Pi-profile run,
//! replayed from the installed Pi 0.85.1 tools run against the pinned fd 10.4.2 and ripgrep 15.2.0.
//!
//! `pi_search_reference_win32.json` is the output of `tools/slice_c_oracle/search_oracle.mjs` (Windows 11
//! arm64, Node 25.9.0, the pinned x86_64 binaries): per case the arguments, the fixture, Pi's result, and a
//! tee of every `spawn` (argv, exit status, the raw stdout and stderr bytes). Two replays:
//!   * canned (CC2c): pz's argv must equal the recorded argv, and pz's post-processing of the RECORDED raw
//!     output must equal Pi's result byte for byte, whatever the binary version;
//!   * e2e (CC1c/d): the pinned binaries run for real; unordered cases are compared after sorting, and the
//!     cases whose surviving results depend on fd's parallel walk compare the count and the notice.
//! The fixture must not sit below a `.git` or `.jj` entry: repository detection would change ignore
//! behavior. Each replay uses an external scratch directory and FAILS if an ancestor has either marker.
const std = @import("std");
const builtin = @import("builtin");
const iog = @import("iog");
const tools = @import("../tools.zig");
const path_guard = @import("path_guard.zig");
const pi_exec = @import("pi_exec.zig");
const pi_proc = @import("pi_proc.zig");
const pi_find = @import("pi_find.zig");
const pi_grep = @import("pi_grep.zig");
const pinned_tools = @import("../testutil/pinned.zig");

const Allocator = std.mem.Allocator;
const Value = std.json.Value;

const reference = @embedFile("pi_search_reference_win32.json");
const case_count: usize = 95;

/// Cases whose surviving results depend on fd's parallel walk (`--max-results`): e2e compares count and notice.
const selection_cases = [_][]const u8{ "find-limit-1", "find-limit-3-of-many", "find-limit-negative", "find-limit-fraction", "find-limit-0" };

fn isSelection(name: []const u8) bool {
    for (selection_cases) |n| if (std.mem.eql(u8, n, name)) return true;
    return false;
}

fn requireWindows() !void {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
}

fn decodeBase64(alloc: Allocator, text: []const u8) ![]u8 {
    const decoder = std.base64.standard.Decoder;
    const out = try alloc.alloc(u8, try decoder.calcSizeForSlice(text));
    errdefer alloc.free(out);
    try decoder.decode(out, text);
    return out;
}

fn replaceAll(alloc: Allocator, text: []const u8, needle: []const u8, with: []const u8) ![]u8 {
    if (needle.len == 0) return alloc.dupe(u8, text);
    return std.mem.replaceOwned(u8, alloc, text, needle, with);
}

/// Pi's `norm`: the case directory becomes `$CWD` in both separator spellings, the tools `$RG` and `$FD`.
fn normalize(alloc: Allocator, text: []const u8, cwd: []const u8, rg: []const u8, fd: []const u8) ![]u8 {
    var cur = try replaceAll(alloc, text, rg, "$RG");
    var next = try replaceAll(alloc, cur, fd, "$FD");
    alloc.free(cur);
    cur = next;
    next = try replaceAll(alloc, cur, cwd, "$CWD");
    alloc.free(cur);
    cur = next;
    const forward = try alloc.dupe(u8, cwd);
    defer alloc.free(forward);
    std.mem.replaceScalar(u8, forward, '\\', '/');
    next = try replaceAll(alloc, cur, forward, "$CWD");
    alloc.free(cur);
    return next;
}

fn ensureParent(dir: std.Io.Dir, rel: []const u8) !void {
    if (std.fs.path.dirname(rel)) |parent| try dir.createDirPath(iog.get(), parent);
}

fn applySetup(arena: Allocator, case_dir: std.Io.Dir, ops: []const Value) !void {
    for (ops) |op| {
        const kind = op.object.get("op").?.string;
        const rel = op.object.get("path").?.string;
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
        } else return error.UnknownSetupOp;
    }
}

/// Reject ambient repository markers, while allowing markers deliberately set up inside a case.
fn requireNoVcsAncestor(alloc: Allocator, path: []const u8) !void {
    var current: []const u8 = path;
    while (true) {
        inline for (.{ ".git", ".jj" }) |marker| {
            const probe = try std.fmt.allocPrint(alloc, "{s}{c}" ++ marker, .{ std.mem.trimEnd(u8, current, "/\\"), std.fs.path.sep });
            defer alloc.free(probe);
            if (iog.cwd().statFile(iog.get(), probe, .{ .follow_symlinks = false })) |_| {
                std.debug.print("fixture {s} has a repository marker at {s}: use a VCS-clean PZ_PI_TOOLS_SCRATCH\n", .{ path, probe });
                return error.FixtureInsideVcsRepository;
            } else |err| switch (err) {
                error.FileNotFound => {},
                else => return err,
            }
        }
        const parent = std.fs.path.dirname(current) orelse return;
        if (parent.len == current.len) return;
        current = parent;
    }
}

fn scratchRoot(arena: Allocator) ![]const u8 {
    var env = try iog.environMap(arena);
    defer env.deinit();
    if (env.get("PZ_PI_TOOLS_SCRATCH")) |path| return try arena.dupe(u8, path);
    if (builtin.os.tag == .windows) return try arena.dupe(u8, "C:/tmp/pzwf/pi-search-test");
    return try std.fs.path.join(arena, &.{ env.get("TMPDIR") orelse "/tmp", "pz-pi-search-test" });
}

/// Strings belong to the caller's arena. Only this exclusively created run directory is removed.
const Scratch = struct {
    parent: std.Io.Dir,
    dir: std.Io.Dir,
    name: []const u8,
    path: []const u8,
    dir_open: bool = true,
    cleaned: bool = false,

    fn init(arena: Allocator, root: []const u8) !Scratch {
        const absolute = if (builtin.os.tag == .windows)
            (root.len >= 3 and std.ascii.isAlphabetic(root[0]) and root[1] == ':' and (root[2] == '/' or root[2] == '\\')) or
                (root.len >= 2 and (root[0] == '/' or root[0] == '\\') and (root[1] == '/' or root[1] == '\\'))
        else
            std.fs.path.isAbsolute(root);
        if (!absolute) {
            std.debug.print("PZ_PI_TOOLS_SCRATCH must be absolute, got: {s}\n", .{root});
            return error.FixtureScratchNotAbsolute;
        }
        try requireNoVcsAncestor(arena, root);
        try iog.cwd().createDirPath(iog.get(), root);
        var parent = try std.Io.Dir.openDirAbsolute(iog.get(), root, .{ .iterate = true });
        errdefer parent.close(iog.get());
        const canonical = try iog.realpathAlloc(arena, parent, ".");
        try requireNoVcsAncestor(arena, canonical);
        var random: [16]u8 = undefined;
        iog.randomBytes(&random);
        const hex = std.fmt.bytesToHex(random, .lower);
        const name = try std.fmt.allocPrint(arena, "run-{s}", .{&hex});
        const path = try std.fs.path.join(arena, &.{ canonical, name });
        // A collision fails instead of opening or later deleting somebody else's fixture.
        try parent.createDir(iog.get(), name, .default_dir);
        errdefer std.debug.print("search fixture retained at {s}\n", .{path});
        const dir = try parent.openDir(iog.get(), name, .{ .iterate = true });
        return .{ .parent = parent, .dir = dir, .name = name, .path = path };
    }

    fn cleanup(self: *Scratch) !void {
        self.dir.close(iog.get());
        self.dir_open = false;
        try self.parent.deleteTree(iog.get(), self.name);
        self.cleaned = true;
    }

    fn deinit(self: *Scratch) void {
        if (self.dir_open) self.dir.close(iog.get());
        self.parent.close(iog.get());
        if (!self.cleaned) std.debug.print("search fixture retained at {s}\n", .{self.path});
    }
};

const Pinned = struct { dir: []u8, rg: []u8, fd: []u8 };

/// The pinned pair, verified against the reference's sha256. A host without it
/// skips (one line, see `testutil/pinned.zig`); a pair whose bytes differ from
/// the pin is a failure.
fn pinnedTools(arena: Allocator, root: Value) !Pinned {
    const dir = try pinned_tools.dir(arena);
    const pins = root.object.get("pins").?;
    var out: Pinned = .{ .dir = dir, .rg = undefined, .fd = undefined };
    inline for (.{ "rg", "fd" }) |name| {
        const file_path = try pinned_tools.require(arena, dir, name);
        const file = iog.cwd().openFile(iog.get(), file_path, .{}) catch |err| {
            std.debug.print("pinned {s} at {s}: {s}\n", .{ name, file_path, @errorName(err) });
            return err;
        };
        defer file.close(iog.get());
        const raw = try iog.readFileAllocHandle(arena, file, 64 * 1024 * 1024);
        var hash: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(raw, &hash, .{});
        const hex = std.fmt.bytesToHex(hash, .lower);
        const want = pins.object.get(name).?.object.get("sha256").?.string;
        if (!std.mem.eql(u8, &hex, want)) {
            std.debug.print("pinned {s} at {s} has sha256 {s}, the reference wants {s}\n", .{ name, file_path, &hex, want });
            return error.PinnedToolDiffers;
        }
        @field(out, name) = file_path;
    }
    return out;
}

/// Canned child: returns the recorded output and checks the argv it is given against the recording.
const Canned = struct {
    alloc: Allocator,
    spawns: []const Value,
    cwd: []const u8,
    rg: []const u8,
    fd: []const u8,
    calls: usize = 0,
    argv_ok: bool = true,
    argv_report: ?[]u8 = null,

    fn run(ctx: ?*anyopaque, alloc: Allocator, argv: []const []const u8) pi_proc.RunError!pi_proc.RunResult {
        const self: *Canned = @ptrCast(@alignCast(ctx.?));
        defer self.calls += 1;
        if (self.calls >= self.spawns.len) {
            self.argv_ok = false;
            return error.SpawnFailed;
        }
        const rec = self.spawns[self.calls];
        // argv[0] is the pinned executable; the rest must equal Pi's argv with $CWD, $RG, $FD substituted.
        const want = rec.object.get("args").?.array.items;
        if (want.len != argv.len - 1) self.argv_ok = false;
        for (argv[1..], 0..) |arg, i| {
            const shown = normalize(self.alloc, arg, self.cwd, self.rg, self.fd) catch return error.OutOfMemory;
            defer self.alloc.free(shown);
            if (i >= want.len or !std.mem.eql(u8, shown, want[i].string)) {
                self.argv_ok = false;
                if (self.argv_report == null) self.argv_report = std.fmt.allocPrint(self.alloc, "argv[{d}] pz={s} pi={s}", .{ i + 1, shown, if (i < want.len) want[i].string else "(none)" }) catch null;
            }
        }
        const stdout = self.rawOutput(alloc, rec.object.get("stdoutBase64").?.string) catch return error.OutOfMemory;
        errdefer alloc.free(stdout);
        const stderr = self.rawOutput(alloc, rec.object.get("stderrBase64").?.string) catch return error.OutOfMemory;
        errdefer alloc.free(stderr);
        const code: ?i32 = switch (rec.object.get("exit").?) {
            .integer => |n| @intCast(n),
            else => null,
        };
        return .{ .stdout = stdout, .stderr = stderr, .code = code };
    }

    /// The recorded bytes with `$CWDESC` (JSON-escaped) and `$CWD` replaced by this fixture's directory.
    fn rawOutput(self: *Canned, alloc: Allocator, b64: []const u8) ![]u8 {
        const raw = try decodeBase64(alloc, b64);
        defer alloc.free(raw);
        const escaped = try replaceAll(alloc, self.cwd, "\\", "\\\\");
        defer alloc.free(escaped);
        const forward = try alloc.dupe(u8, self.cwd);
        defer alloc.free(forward);
        std.mem.replaceScalar(u8, forward, '\\', '/');
        const first = try replaceAll(alloc, raw, "$CWDESC", escaped);
        defer alloc.free(first);
        const second = try replaceAll(alloc, first, "$CWDFWD", forward);
        defer alloc.free(second);
        return replaceAll(alloc, second, "$CWD", self.cwd);
    }

    fn runner(self: *Canned) pi_proc.Runner {
        return .{ .ctx = self, .run_fn = run };
    }
};

const Mode = enum { canned, e2e };

const Ran = struct { outcome: pi_find.Outcome, cwd: []u8, canned_ok: bool = true, canned_report: ?[]u8 = null };

fn runCase(alloc: Allocator, arena: Allocator, mode: Mode, tmp: std.Io.Dir, pinned: Pinned, case: Value) !Ran {
    const name = case.object.get("name").?.string;
    const rel = try std.fs.path.join(arena, &.{ "c", name });
    try tmp.createDirPath(iog.get(), rel);
    var case_dir = try tmp.openDir(iog.get(), rel, .{ .iterate = true });
    defer case_dir.close(iog.get());
    try applySetup(arena, case_dir, case.object.get("setup").?.array.items);
    const cwd = try iog.realpathAlloc(alloc, case_dir, ".");
    errdefer alloc.free(cwd);
    // The case directory may hold its own `.git` marker; its ancestors must not.
    try requireNoVcsAncestor(arena, std.fs.path.dirname(cwd) orelse cwd);
    var guard = try path_guard.CwdGuard.enter(case_dir);
    defer guard.deinit();

    var canned: Canned = .{ .alloc = alloc, .spawns = case.object.get("spawns").?.array.items, .cwd = cwd, .rg = pinned.rg, .fd = pinned.fd };
    defer if (canned.argv_report) |r| alloc.free(r);
    // pi_proc resolves `<bin_dir>/<tool>.exe`; the pinned dir plays the profile bin dir.
    const deps: pi_find.Deps = .{ .runner = if (mode == .canned) canned.runner() else pi_proc.std_runner, .bin_dir = pinned.dir, .path_env = null };
    const args = case.object.get("args").?;
    const tool = case.object.get("tool").?.string;
    var parsed = args;
    // `$CWD` in an argument is the case directory.
    var obj: std.json.ObjectMap = .empty;
    var it = args.object.iterator();
    while (it.next()) |entry| {
        const v = entry.value_ptr.*;
        try obj.put(arena, entry.key_ptr.*, if (v == .string) Value{ .string = try replaceAll(arena, v.string, "$CWD", cwd) } else v);
    }
    parsed = .{ .object = obj };
    const outcome = if (std.mem.eql(u8, tool, "find"))
        try pi_find.execute(alloc, cwd, null, try pi_find.argsFromValue(parsed), deps, null)
    else
        try pi_grep.execute(alloc, cwd, null, try pi_grep.argsFromValue(parsed), deps, null);
    errdefer outcome.deinit(alloc);
    var ran: Ran = .{ .outcome = outcome, .cwd = cwd };
    if (mode == .canned) {
        // Every recorded spawn that really ran must have been asked for, with Pi's argv.
        var expected: usize = 0;
        for (canned.spawns) |s| {
            if (s.object.get("exit").? == .integer or s.object.get("killedByPi").?.bool) expected += 1;
        }
        ran.canned_ok = canned.argv_ok and canned.calls == expected;
        if (!ran.canned_ok) ran.canned_report = try std.fmt.allocPrint(alloc, "calls={d} expected={d} {s}", .{ canned.calls, expected, canned.argv_report orelse "" });
    }
    return ran;
}

fn textOf(outcome: pi_find.Outcome) []const u8 {
    return switch (outcome) {
        .ok => |ok| ok.text,
        .failed => |f| f.text,
    };
}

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

fn lessLine(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.order(u8, a, b) == .lt;
}

/// The body lines (before a `\n\n[` notice block) sorted, and the notice block.
fn sortedForm(alloc: Allocator, text: []const u8) ![]u8 {
    const cut = std.mem.indexOf(u8, text, "\n\n[") orelse text.len;
    var lines: std.ArrayList([]const u8) = .empty;
    defer lines.deinit(alloc);
    var it = std.mem.splitScalar(u8, text[0..cut], '\n');
    while (it.next()) |l| try lines.append(alloc, l);
    std.mem.sort([]const u8, lines.items, {}, lessLine);
    return std.mem.join(alloc, "\n", &.{ try std.mem.join(alloc, "\n", lines.items), text[cut..] });
}

fn replay(mode: Mode, tool_filter: []const u8) !void {
    try requireWindows();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const root = try std.json.parseFromSliceLeaky(Value, arena, reference, .{});
    try std.testing.expectEqualStrings("0.85.1", root.object.get("piPackage").?.string);
    const cases = root.object.get("cases").?.array.items;
    try std.testing.expectEqual(case_count, cases.len);
    const pinned = try pinnedTools(arena, root);
    var tmp = try Scratch.init(arena, try scratchRoot(arena));
    defer tmp.deinit();
    var compared: usize = 0;
    var errors_seen: usize = 0;
    var details_seen: usize = 0;
    var failures: usize = 0;
    for (cases) |case| {
        if (!std.mem.eql(u8, case.object.get("tool").?.string, tool_filter)) continue;
        const name = case.object.get("name").?.string;
        const ran = try runCase(std.testing.allocator, arena, mode, tmp.dir, pinned, case);
        defer std.testing.allocator.free(ran.cwd);
        defer ran.outcome.deinit(std.testing.allocator);
        defer if (ran.canned_report) |r| std.testing.allocator.free(r);
        const expect = case.object.get("result").?;
        const want_error = expect.object.get("isError").?.bool;
        const want_text = expect.object.get("content").?.array.items[0].object.get("text").?.string;
        const got = try normalize(std.testing.allocator, textOf(ran.outcome), ran.cwd, pinned.rg, pinned.fd);
        defer std.testing.allocator.free(got);
        var ok = want_error == (ran.outcome == .failed);
        if (mode == .canned) {
            if (!ran.canned_ok) {
                std.debug.print("{s}: argv/spawn mismatch: {s}\n", .{ name, ran.canned_report orelse "" });
                ok = false;
            }
            ok = ok and std.mem.eql(u8, want_text, got);
        } else if (isSelection(name)) {
            const a = want_text[std.mem.indexOf(u8, want_text, "\n\n[") orelse want_text.len ..];
            const b = got[std.mem.indexOf(u8, got, "\n\n[") orelse got.len ..];
            ok = ok and std.mem.eql(u8, a, b) and std.mem.count(u8, want_text, "\n") == std.mem.count(u8, got, "\n");
        } else if (case.object.get("unordered").?.bool) {
            const a = try sortedForm(arena, want_text);
            const b = try sortedForm(arena, got);
            ok = ok and std.mem.eql(u8, a, b);
        } else {
            ok = ok and std.mem.eql(u8, want_text, got);
        }
        if (!ok) {
            failures += 1;
            std.debug.print("{s} case {s} (error={}):\n--- Pi ---\n{s}\n--- pz ---\n{s}\n", .{ @tagName(mode), name, want_error, want_text, got });
            continue;
        }
        compared += 1;
        if (want_error) {
            errors_seen += 1;
            continue;
        }
        const want_details = expect.object.get("details").?;
        if (want_details == .null) {
            if (ran.outcome.ok.details_json != null) {
                failures += 1;
                std.debug.print("case {s}: pz has details, Pi has none: {s}\n", .{ name, ran.outcome.ok.details_json.? });
            }
        } else {
            details_seen += 1;
            const json = ran.outcome.ok.details_json orelse {
                failures += 1;
                std.debug.print("case {s}: Pi has details, pz has none\n", .{name});
                continue;
            };
            const mine = try std.json.parseFromSliceLeaky(Value, arena, json, .{});
            // Selection and unordered cases: the truncation content depends on which results survived.
            const exact = mode == .canned or !(isSelection(name) or case.object.get("unordered").?.bool);
            if (exact and !sameJson(want_details, mine)) {
                failures += 1;
                std.debug.print("case {s}: details differ\nPi {any}\npz {s}\n", .{ name, want_details, json });
            }
        }
    }
    try std.testing.expectEqual(@as(usize, 0), failures);
    try std.testing.expect(compared >= 40);
    try std.testing.expect(errors_seen >= 5);
    try std.testing.expect(details_seen >= 5);
    try tmp.cleanup();
}

test "CC fixture: repository markers fail loudly without rejecting clean siblings" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var scratch = try Scratch.init(arena, try scratchRoot(arena));
    defer scratch.deinit();
    try requireNoVcsAncestor(arena, scratch.path);
    // A .git file is a worktree marker too. Both kinds of entry must be rejected for both names.
    const cases = [_]struct { name: []const u8, marker: []const u8, directory: bool }{
        .{ .name = "git-file", .marker = ".git", .directory = false },
        .{ .name = "git-dir", .marker = ".git", .directory = true },
        .{ .name = "jj-file", .marker = ".jj", .directory = false },
        .{ .name = "jj-dir", .marker = ".jj", .directory = true },
    };
    for (cases) |case| {
        try scratch.dir.createDirPath(iog.get(), case.name);
        var repo = try scratch.dir.openDir(iog.get(), case.name, .{});
        defer repo.close(iog.get());
        if (case.directory) {
            try repo.createDirPath(iog.get(), case.marker);
        } else {
            try repo.writeFile(iog.get(), .{ .sub_path = case.marker, .data = "marker\n" });
        }
        try repo.createDirPath(iog.get(), "child/deep");
        const root = try iog.realpathAlloc(arena, repo, ".");
        const deep = try std.fs.path.join(arena, &.{ root, "child", "deep" });
        try std.testing.expectError(error.FixtureInsideVcsRepository, requireNoVcsAncestor(arena, root));
        try std.testing.expectError(error.FixtureInsideVcsRepository, requireNoVcsAncestor(arena, deep));
        // A poisoned override fails before making a run directory.
        try std.testing.expectError(error.FixtureInsideVcsRepository, Scratch.init(arena, deep));
    }
    try scratch.dir.createDirPath(iog.get(), "clean-sibling");
    const clean = try std.fs.path.join(arena, &.{ scratch.path, "clean-sibling" });
    try requireNoVcsAncestor(arena, clean);
    try scratch.cleanup();
}

test "CC fixture: scratch rejects empty and relative overrides" {
    for ([_][]const u8{ "", ".", "relative-scratch" }) |root| {
        try std.testing.expectError(error.FixtureScratchNotAbsolute, Scratch.init(std.testing.allocator, root));
    }
    if (builtin.os.tag == .windows) {
        for ([_][]const u8{ "C:drive-relative", "/root-relative", "\\root-relative" }) |root| {
            try std.testing.expectError(error.FixtureScratchNotAbsolute, Scratch.init(std.testing.allocator, root));
        }
    }
}

test "CC2c find: Pi's argv and result from the recorded fd output" {
    try replay(.canned, "find");
}

test "CC2c grep: Pi's argv and result from the recorded rg output" {
    try replay(.canned, "grep");
}

test "CC1d find: the pinned fd, run for real, gives Pi's result" {
    try replay(.e2e, "find");
}

test "CC1c grep: the pinned rg, run for real, gives Pi's result" {
    try replay(.e2e, "grep");
}

test "pinned tools: a missing binary skips and names the path, a present one is handed back" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const empty = try iog.realpathAlloc(a, tmp.dir, ".");
    // A host without the pinned binary cannot run these tests: `require` prints
    // one line naming the path it looked for and skips, instead of failing the
    // suite for an environment gap.
    try std.testing.expectError(error.SkipZigTest, pinned_tools.require(a, empty, "rg"));
    // A binary that is there is handed back as `<dir>/<name>.exe`, which is what
    // the e2e tests spawn (`bin_dir`).
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "rg.exe", .data = "not really rg" });
    const got = try pinned_tools.require(a, empty, "rg");
    try std.testing.expectEqualStrings(try pinned_tools.path(a, empty, "rg"), got);
    // A directory that happens to carry the binary's name is not the binary.
    try tmp.dir.createDirPath(iog.get(), "fd.exe");
    try std.testing.expectError(error.SkipZigTest, pinned_tools.require(a, empty, "fd"));
    // The directory is the caller's `PZ_PI_TOOLS_PINNED` or the pinned default,
    // never a production lookup.
    try std.testing.expect((try pinned_tools.dir(a)).len > 0);
}
