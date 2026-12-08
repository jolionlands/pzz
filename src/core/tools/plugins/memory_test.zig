//! Row P05 (`P05-MEMORY`): the captured `memory.ts` extension, driven from the
//! offline oracle (`tools/mstore_oracle/references/memory_reference.json`).
//!
//! The reference records the tool surface (M1), the argv of every parameter set
//! in local and shared mode (M2), every required-argument refusal and its
//! returned-error shape (M4), and the result shaping (M6). The tests below read
//! that file, replay each case against the native port, and count mismatches.
//! A stub `mstore`/`python` executable on the fixture's PATH records the argv it
//! receives, so the shared-mode prefix and the `--dir` rule are evidence, not
//! assumptions.
const std = @import("std");
const builtin = @import("builtin");
const iog = @import("iog");
const jsjson = @import("../../jsjson.zig");
const plugin = @import("../plugin.zig");
const pi_proc = @import("../pi_proc.zig");
const tools = @import("../../tools.zig");
const plugin_enable = @import("../../../app/plugin_enable.zig");
const pi_mode = @import("../../../app/pi_mode.zig");
const memory = @import("memory.zig");
const build_options = @import("build_options");
/// The stub command the fixture installs: the `mstore` binary and the
/// `python` interpreter of the shared service.
const stub_fixture = @import("../../../test/stub_fixture.zig");

const Allocator = std.mem.Allocator;
const testing = std.testing;

const reference_path = "tools/mstore_oracle/references/memory_reference.json";

fn readReference(alloc: Allocator) ![]u8 {
    if (iog.openFile(iog.cwd(), reference_path, .{})) |file| {
        defer iog.close(file);
        return iog.readFileAllocHandle(alloc, file, 16 * 1024 * 1024);
    } else |_| {}
    // Test steps may run from the build root; this is the same file reached
    // from the source's own place in the tree.
    var root: []const u8 = std.fs.path.dirname(@src().file) orelse return error.ReferenceMissing;
    for (0..4) |_| root = std.fs.path.dirname(root) orelse return error.ReferenceMissing;
    const path = try std.fs.path.join(alloc, &.{ root, "tools", "mstore_oracle", "references", "memory_reference.json" });
    defer alloc.free(path);
    const file = iog.openFileAbsolute(path, .{}) catch return error.ReferenceMissing;
    defer iog.close(file);
    return iog.readFileAllocHandle(alloc, file, 16 * 1024 * 1024);
}

fn str(value: jsjson.Value) []const u8 {
    return value.string;
}

fn optional(value: jsjson.Value, key: []const u8) ?jsjson.Value {
    return jsjson.prop(value, key);
}

fn groupCases(cases: []const jsjson.Value, group: []const u8) []const jsjson.Value {
    var start: usize = 0;
    while (start < cases.len) : (start += 1) {
        const case_group = optional(cases[start], "group") orelse continue;
        if (case_group == .string and std.mem.eql(u8, case_group.string, group)) break;
    }
    var end = start;
    while (end < cases.len) : (end += 1) {
        const case_group = optional(cases[end], "group") orelse break;
        if (case_group != .string or !std.mem.eql(u8, case_group.string, group)) break;
    }
    return cases[start..end];
}

fn findCase(cases: []const jsjson.Value, id: []const u8) ?jsjson.Value {
    for (cases) |case| {
        const case_id = optional(case, "id") orelse continue;
        if (case_id == .string and std.mem.eql(u8, case_id.string, id)) return case;
    }
    return null;
}

// ---------------------------------------------------------------------------
// The JSON bridge: the oracle's values become the live tool arguments.
// ---------------------------------------------------------------------------

fn toLive(alloc: Allocator, value: jsjson.Value) Allocator.Error!std.json.Value {
    return switch (value) {
        .null => .null,
        .bool => |b| .{ .bool = b },
        .number => |n| .{ .float = n },
        .string => |s| .{ .string = s },
        .array => |items| blk: {
            var array = std.json.Array.init(alloc);
            for (items) |item| try array.append(try toLive(alloc, item));
            break :blk .{ .array = array };
        },
        .object => |fields| blk: {
            var object: std.json.ObjectMap = .empty;
            for (fields) |property| try object.put(alloc, property.key, try toLive(alloc, property.value));
            break :blk .{ .object = object };
        },
    };
}

/// JSON value equality with the semantics the reference uses (numbers compare
/// as binary64, objects field by field in their JavaScript order).
fn jsonEqual(left: jsjson.Value, right: jsjson.Value) bool {
    return switch (left) {
        .null => right == .null,
        .bool => |b| switch (right) {
            .bool => |r| b == r,
            else => false,
        },
        .number => |n| switch (right) {
            .number => |r| n == r,
            else => false,
        },
        .string => |s| switch (right) {
            .string => |r| std.mem.eql(u8, s, r),
            else => false,
        },
        .array => |items| switch (right) {
            .array => |other| blk: {
                if (items.len != other.len) break :blk false;
                for (items, other) |a, b| if (!jsonEqual(a, b)) break :blk false;
                break :blk true;
            },
            else => false,
        },
        .object => |fields| switch (right) {
            .object => |other| blk: {
                if (fields.len != other.len) break :blk false;
                for (fields, other) |a, b| {
                    if (!std.mem.eql(u8, a.key, b.key)) break :blk false;
                    if (!jsonEqual(a.value, b.value)) break :blk false;
                }
                break :blk true;
            },
            else => false,
        },
    };
}

// ---------------------------------------------------------------------------
// The fixture: a stub `mstore` and a stub `python` that record their argv.
// ---------------------------------------------------------------------------

const TestEnv = struct {
    path_value: ?[]const u8 = null,
    bin: ?[]const u8 = null,
    remote_config: ?[]const u8 = null,
    remote_python: ?[]const u8 = null,

    fn env(self: *const TestEnv) plugin.Env {
        return .{ .context = self, .get_fn = get };
    }

    fn get(context: ?*const anyopaque, key: []const u8) ?[]const u8 {
        const self: *const TestEnv = @ptrCast(@alignCast(context.?));
        if (std.mem.eql(u8, key, "PATH")) return self.path_value;
        if (std.mem.eql(u8, key, memory.mstore_bin_env)) return self.bin;
        if (std.mem.eql(u8, key, memory.remote_config_env)) return self.remote_config;
        if (std.mem.eql(u8, key, memory.remote_python_env)) return self.remote_python;
        return null;
    }
};

/// Which of the fixture's two stubs a call is about.
const Stub = enum { mstore, python };

const Fixture = struct {
    alloc: Allocator,
    tmp: std.testing.TmpDir,
    root: []u8,
    home: []u8,
    bin_dir: []u8,
    mstore_path: []u8,
    python_path: []u8,
    mstore_log: []u8,
    python_log: []u8,
    /// The stub executable the build produced. On Windows it is copied into
    /// the fixture's bin directory under the name of each command; on POSIX
    /// the fixture writes a shell script with the same behaviour.
    stub_exe: []u8,
    mstore_spec: stub_fixture.Spec = .{},
    python_spec: stub_fixture.Spec = .{},

    fn init(alloc: Allocator) !Fixture {
        var fixture: Fixture = .{
            .alloc = alloc,
            .tmp = std.testing.tmpDir(.{}),
            .root = &.{},
            .home = &.{},
            .bin_dir = &.{},
            .mstore_path = &.{},
            .python_path = &.{},
            .mstore_log = &.{},
            .python_log = &.{},
            .stub_exe = &.{},
        };
        errdefer fixture.tmp.cleanup();
        fixture.root = try iog.realpathAlloc(alloc, fixture.tmp.dir, ".");
        errdefer alloc.free(fixture.root);
        fixture.home = try std.fs.path.join(alloc, &.{ fixture.root, "home" });
        errdefer alloc.free(fixture.home);
        fixture.bin_dir = try std.fs.path.join(alloc, &.{ fixture.root, "bin" });
        errdefer alloc.free(fixture.bin_dir);
        // The command the tool runs. Windows can only start an executable, so
        // the stub is `mstore.exe` there and the plain `mstore` on POSIX.
        const mstore_file = if (builtin.os.tag == .windows) "mstore.exe" else "mstore";
        const python_file = if (builtin.os.tag == .windows) "python.exe" else "python";
        fixture.mstore_path = try std.fs.path.join(alloc, &.{ fixture.bin_dir, mstore_file });
        errdefer alloc.free(fixture.mstore_path);
        fixture.python_path = try std.fs.path.join(alloc, &.{ fixture.bin_dir, python_file });
        errdefer alloc.free(fixture.python_path);
        fixture.mstore_log = try std.fs.path.join(alloc, &.{ fixture.root, "mstore.log" });
        errdefer alloc.free(fixture.mstore_log);
        fixture.python_log = try std.fs.path.join(alloc, &.{ fixture.root, "python.log" });
        errdefer alloc.free(fixture.python_log);
        fixture.stub_exe = try iog.realpathAlloc(alloc, iog.cwd(), build_options.stub_cli_path);
        errdefer alloc.free(fixture.stub_exe);
        try iog.makePath(fixture.tmp.dir, "bin");
        try iog.makePath(fixture.tmp.dir, "home");
        try fixture.installStubs();
        return fixture;
    }

    fn deinit(self: *Fixture) void {
        self.alloc.free(self.stub_exe);
        self.alloc.free(self.python_log);
        self.alloc.free(self.mstore_log);
        self.alloc.free(self.python_path);
        self.alloc.free(self.mstore_path);
        self.alloc.free(self.bin_dir);
        self.alloc.free(self.home);
        self.alloc.free(self.root);
        self.tmp.cleanup();
    }

    /// What one of the two stubs does when it runs.
    fn setStub(self: *Fixture, which: Stub, spec: stub_fixture.Spec) !void {
        switch (which) {
            .mstore => self.mstore_spec = spec,
            .python => self.python_spec = spec,
        }
        try self.writeStubs();
    }

    /// Puts the two stubs in the fixture's bin directory: on Windows the stub
    /// executable the build produced, copied under the name of each command;
    /// on POSIX a shell script with the same behaviour.
    fn installStubs(self: *Fixture) !void {
        try stub_fixture.install(self.alloc, self.tmp.dir, "bin", self.bin_dir, "mstore", self.stub_exe, self.mstore_log, self.mstore_spec);
        try stub_fixture.install(self.alloc, self.tmp.dir, "bin", self.bin_dir, "python", self.stub_exe, self.python_log, self.python_spec);
    }

    /// Writes both stubs: their behaviour and the files they print.
    fn writeStubs(self: *Fixture) !void {
        try stub_fixture.update(self.alloc, self.tmp.dir, "bin", self.bin_dir, "mstore", self.mstore_log, self.mstore_spec);
        try stub_fixture.update(self.alloc, self.tmp.dir, "bin", self.bin_dir, "python", self.python_log, self.python_spec);
    }

    /// The payload both stubs print on stdout (M6's canned payloads).
    fn writeStdout(self: *Fixture, bytes: []const u8) !void {
        self.mstore_spec.stdout = bytes;
        self.python_spec.stdout = bytes;
        try self.writeStubs();
    }

    fn resetLogs(self: *Fixture) void {
        iog.deleteFileAbsolute(self.mstore_log) catch {};
        iog.deleteFileAbsolute(self.python_log) catch {};
    }

    fn recorded(self: *Fixture, alloc: Allocator, which: Stub) ![][]const u8 {
        const path = switch (which) {
            .mstore => self.mstore_log,
            .python => self.python_log,
        };
        const file = iog.openFileAbsolute(path, .{}) catch return try alloc.alloc([]const u8, 0);
        defer iog.close(file);
        const text = try iog.readFileAllocHandle(alloc, file, 1024 * 1024);
        defer alloc.free(text);
        var items: std.ArrayList([]const u8) = .empty;
        var start: usize = 0;
        while (start < text.len) {
            const end = std.mem.indexOfScalarPos(u8, text, start, 0) orelse text.len;
            try items.append(alloc, try alloc.dupe(u8, text[start..end]));
            start = end + 1;
        }
        return items.toOwnedSlice(alloc);
    }

    /// The default remote configuration under the fixture's home.
    fn configPath(self: *Fixture, alloc: Allocator) ![]u8 {
        return std.fs.path.join(alloc, &.{ self.home, ".config", "mstore", "remote.json" });
    }

    fn clientPath(self: *Fixture, alloc: Allocator) ![]u8 {
        return std.fs.path.join(alloc, &.{ self.home, ".config", "mstore", "mstore_remote.py" });
    }

    fn setDefaultConfig(self: *Fixture, alloc: Allocator, present: bool) !void {
        const path = try self.configPath(alloc);
        defer alloc.free(path);
        if (!present) {
            iog.deleteFileAbsolute(path) catch {};
            return;
        }
        const dir = std.fs.path.dirname(path).?;
        try iog.makePath(iog.cwd(), dir);
        const file = try iog.createFileAbsolute(path, .{});
        defer iog.close(file);
        try iog.fileWriteAll(file, "{}\n");
    }
};

fn expectArgs(alloc: Allocator, recorded: []const []const u8, expected: []const []const u8) !void {
    if (recorded.len != expected.len) {
        std.debug.print("argv length {d} != {d}\n", .{ recorded.len, expected.len });
        for (recorded, 0..) |arg, i| std.debug.print("  got[{d}] {s}\n", .{ i, arg });
        for (expected, 0..) |arg, i| std.debug.print("  want[{d}] {s}\n", .{ i, arg });
        return error.TestUnexpectedResult;
    }
    for (recorded, expected) |got, want| {
        if (!std.mem.eql(u8, got, want)) {
            std.debug.print("argv mismatch: got '{s}' want '{s}'\n", .{ got, want });
            return error.TestUnexpectedResult;
        }
    }
    _ = alloc;
}

fn sha256Hex(bytes: []const u8) [64]u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    return std.fmt.bytesToHex(digest, .lower);
}

fn utf16Length(text: []const u8) usize {
    var at: usize = 0;
    var units: usize = 0;
    while (at < text.len) {
        const byte = text[at];
        if (byte < 0x80) {
            at += 1;
            units += 1;
        } else if (byte >> 5 == 0b110) {
            at += 2;
            units += 1;
        } else if (byte >> 4 == 0b1110) {
            at += 3;
            units += 1;
        } else if (byte >> 3 == 0b11110) {
            at += 4;
            units += 2;
        } else {
            at += 1;
            units += 1;
        }
    }
    return units;
}

/// The oracle's `payload(text)` shape: verbatim text, or length + sha256.
fn expectPayload(payload: jsjson.Value, text: []const u8) !void {
    if (jsjson.prop(payload, "text")) |verbatim| {
        try testing.expectEqualStrings(verbatim.string, text);
        return;
    }
    try testing.expectEqual(jsjson.prop(payload, "truncated").?.bool, true);
    try testing.expectEqual(@as(usize, @intFromFloat(jsjson.prop(payload, "textLength").?.number)), utf16Length(text));
    const want = jsjson.prop(payload, "textSha256").?.string;
    try testing.expectEqualStrings(want, &sha256Hex(text));
}

// ---------------------------------------------------------------------------
// P05-MEMORY M1: the tool surface and the exact schema.
// ---------------------------------------------------------------------------

test "P05-MEMORY M1: the tool's name, label, schema and descriptions are the captured ones" {
    const alloc = testing.allocator;
    const text = try readReference(alloc);
    defer alloc.free(text);
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    var reference = try jsjson.parse(arena.allocator(), text);
    defer reference.deinit();
    const cases = groupCases(jsjson.prop(reference.value, "cases").?.array, "M1");
    try testing.expectEqual(@as(usize, 8), cases.len);

    var mismatches: usize = 0;
    var variants: usize = 0;
    for (cases) |case| {
        const observed = jsjson.prop(case, "observed").?;
        const schema = jsjson.prop(observed, "schemaJson").?;
        if (!std.mem.eql(u8, memory.schema_json, schema.string)) mismatches += 1;
        if (!std.mem.eql(u8, memory.schema_sha256, jsjson.prop(observed, "schemaSha256").?.string)) mismatches += 1;
        if (jsjson.prop(observed, "corpusSchemaSha256")) |corpus| {
            if (!std.mem.eql(u8, memory.schema_sha256, corpus.string)) mismatches += 1;
            if (!jsjson.prop(observed, "schemaEqualsCorpus").?.bool) mismatches += 1;
        }
        if (jsjson.prop(observed, "descriptionVariant")) |variant| {
            variants += 1;
            const shared = std.mem.eql(u8, variant.string, "shared");
            const described = memory.descriptionFor(shared);
            if (!std.mem.eql(u8, described, jsjson.prop(observed, "description").?.string)) mismatches += 1;
            if (!std.mem.eql(u8, &sha256Hex(described), jsjson.prop(observed, "descriptionSha256").?.string)) mismatches += 1;
        }
        if (jsjson.prop(observed, "name")) |name_value| {
            if (!std.mem.eql(u8, memory.name, name_value.string)) mismatches += 1;
        }
        if (jsjson.prop(observed, "label")) |label_value| {
            if (!std.mem.eql(u8, memory.label, label_value.string)) mismatches += 1;
        }
        if (jsjson.prop(observed, "registeredToolCount")) |count| {
            if (count.number != 1) mismatches += 1;
        }
    }
    try testing.expectEqual(@as(usize, 7), variants);

    // The published spec carries the captured surface. The description's
    // variant is selected from the load-time environment, the way the
    // extension freezes `SHARED_MEMORY` at import time.
    try testing.expectEqualStrings("memory", memory.spec.name);
    try testing.expectEqualStrings("Memory", memory.spec.label);
    try testing.expectEqualStrings(memory.schema_json, memory.spec.schema_json);
    try testing.expectEqualStrings(memory.description_local, memory.spec.description);
    try testing.expect(memory.spec.ext == .unpinned);
    try testing.expectEqualStrings("memory.ts", memory.spec.ext.unpinned.name);
    try testing.expect(!memory.spec.plan);
    try testing.expect(!memory.spec.network);
    try testing.expectEqualStrings("", memory.spec.prompt_snippet);
    try testing.expectEqual(@as(usize, 0), memory.spec.prompt_guidelines.len);

    var env: TestEnv = .{};
    try testing.expectEqualStrings(memory.description_local, memory.publishedDescription(env.env(), null));
    try testing.expectEqualStrings(memory.description_local, memory.publishedDescription(env.env(), "no-such-home"));

    std.debug.print("P05-MEMORY M1 cases={d}, mismatches={d}\n", .{ cases.len, mismatches });
    try testing.expectEqual(@as(usize, 0), mismatches);
}

test "P05-MEMORY M1: shared mode is the remote configuration's existence, exactly as existsSync" {
    const alloc = testing.allocator;
    var fixture = try Fixture.init(alloc);
    defer fixture.deinit();
    var env: TestEnv = .{};

    // Default absent: local.
    try testing.expect(!memory.sharedMode(env.env(), fixture.home));
    // Default present (a file): shared.
    try fixture.setDefaultConfig(alloc, true);
    try testing.expect(memory.sharedMode(env.env(), fixture.home));
    // A directory counts as existing.
    const config_path = try fixture.configPath(alloc);
    defer alloc.free(config_path);
    iog.deleteFileAbsolute(config_path) catch {};
    try iog.makePath(iog.cwd(), config_path);
    try testing.expect(memory.sharedMode(env.env(), fixture.home));
    // An explicit path wins.
    const other = try std.fs.path.join(alloc, &.{ fixture.root, "other.json" });
    defer alloc.free(other);
    try iog.writeFile(iog.cwd(), other, "{}");
    env.remote_config = other;
    try testing.expect(memory.sharedMode(env.env(), fixture.home));
    // An empty value falls back to the default path.
    env.remote_config = "";
    try testing.expect(memory.sharedMode(env.env(), fixture.home));
    // A missing explicit path is local even when the default exists.
    const missing = try std.fs.path.join(alloc, &.{ fixture.root, "missing.json" });
    defer alloc.free(missing);
    env.remote_config = missing;
    try testing.expect(!memory.sharedMode(env.env(), fixture.home));
    try testing.expectEqualStrings(memory.description_local, memory.publishedDescription(env.env(), fixture.home));
    env.remote_config = null;
    try testing.expectEqualStrings(memory.description_shared, memory.publishedDescription(env.env(), fixture.home));
}

// ---------------------------------------------------------------------------
// P05-MEMORY M2: every parameter set's argv, in both modes.
// ---------------------------------------------------------------------------

test "P05-MEMORY M2: every parameter set's argv replays in local and shared mode" {
    const alloc = testing.allocator;
    const text = try readReference(alloc);
    defer alloc.free(text);
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    var reference = try jsjson.parse(arena.allocator(), text);
    defer reference.deinit();
    const cases = groupCases(jsjson.prop(reference.value, "cases").?.array, "M2");
    try testing.expectEqual(@as(usize, 340), cases.len);

    var fixture = try Fixture.init(alloc);
    defer fixture.deinit();
    try fixture.writeStdout("");
    var env: TestEnv = .{
        .path_value = fixture.bin_dir,
        .bin = fixture.mstore_path,
        .remote_python = fixture.python_path,
    };

    var mismatches: usize = 0;
    var local_cases: usize = 0;
    var shared_cases: usize = 0;
    var direct_dir_cases: usize = 0;
    for (cases) |case| {
        var case_arena = std.heap.ArenaAllocator.init(alloc);
        defer case_arena.deinit();
        const case_alloc = case_arena.allocator();
        const input = jsjson.prop(case, "input").?;
        const observed = jsjson.prop(case, "observed").?;
        const mode = jsjson.prop(input, "mode").?.string;
        const shared = std.mem.eql(u8, mode, "shared");
        if (shared) shared_cases += 1 else local_cases += 1;
        try fixture.setDefaultConfig(alloc, shared);
        fixture.resetLogs();

        const params = try toLive(case_alloc, jsjson.prop(input, "params").?);
        var ctx: plugin.Ctx = .{
            .alloc = case_alloc,
            .env = env.env(),
            .home = fixture.home,
        };
        var outcome = memory.execute(&ctx, params) catch |err| {
            std.debug.print("M2 {s}: execute failed: {s}\n", .{ jsjson.prop(case, "id").?.string, @errorName(err) });
            mismatches += 1;
            continue;
        };
        defer outcome.deinit(case_alloc);

        const recorded = try fixture.recorded(case_alloc, if (jsjson.prop(observed, "usedSharedPrefix").?.bool) .python else .mstore);
        defer case_alloc.free(recorded);
        defer for (recorded) |arg| case_alloc.free(arg);

        var expected: std.ArrayList([]const u8) = .empty;
        if (jsjson.prop(observed, "usedSharedPrefix").?.bool) {
            try expected.append(case_alloc, try fixture.clientPath(case_alloc));
            try expected.append(case_alloc, "--config");
            try expected.append(case_alloc, try fixture.configPath(case_alloc));
            try expected.append(case_alloc, "--cli");
        }
        for (jsjson.prop(observed, "cliArgs").?.array) |arg| try expected.append(case_alloc, arg.string);
        if (jsjson.prop(observed, "argvContainsDirFlag").?.bool) direct_dir_cases += 1;

        expectArgs(alloc, recorded, expected.items) catch {
            std.debug.print("M2 case {s} ({s}) argv mismatch\n", .{ jsjson.prop(case, "id").?.string, mode });
            mismatches += 1;
        };
        if (outcome.is_err) {
            std.debug.print("M2 {s}: returned an error: {s}\n", .{ jsjson.prop(case, "id").?.string, outcome.text });
            mismatches += 1;
        }
        if (!std.mem.eql(u8, outcome.text, jsjson.prop(observed, "resultText").?.string)) mismatches += 1;
        if (outcome.details_json == null) mismatches += 1;
    }
    std.debug.print("P05-MEMORY M2 cases={d} (local={d}, shared={d}, dir={d}), mismatches={d}\n", .{ cases.len, local_cases, shared_cases, direct_dir_cases, mismatches });
    try testing.expectEqual(@as(usize, 170), local_cases);
    try testing.expectEqual(@as(usize, 170), shared_cases);
    try testing.expectEqual(@as(usize, 0), mismatches);
}

// ---------------------------------------------------------------------------
// P05-MEMORY M4: every required-argument refusal.
// ---------------------------------------------------------------------------

const NoRunner = struct {
    calls: usize = 0,

    fn run(context: ?*anyopaque, _: Allocator, _: []const []const u8) pi_proc.RunError!pi_proc.RunResult {
        const self: *NoRunner = @ptrCast(@alignCast(context.?));
        self.calls += 1;
        return error.SpawnFailed;
    }

    fn runner(self: *NoRunner) pi_proc.Runner {
        return .{ .ctx = self, .run_fn = run };
    }
};

test "P05-MEMORY M4: every refusal and every allowed zero is the captured one" {
    const alloc = testing.allocator;
    const text = try readReference(alloc);
    defer alloc.free(text);
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    var reference = try jsjson.parse(arena.allocator(), text);
    defer reference.deinit();
    const cases = groupCases(jsjson.prop(reference.value, "cases").?.array, "M4");
    try testing.expectEqual(@as(usize, 35), cases.len);

    var fixture = try Fixture.init(alloc);
    defer fixture.deinit();
    try fixture.writeStdout("");
    var env: TestEnv = .{
        .path_value = fixture.bin_dir,
        .bin = fixture.mstore_path,
        .remote_python = fixture.python_path,
    };
    try fixture.setDefaultConfig(alloc, false);

    var mismatches: usize = 0;
    var refusals: usize = 0;
    var allowed: usize = 0;
    for (cases) |case| {
        var case_arena = std.heap.ArenaAllocator.init(alloc);
        defer case_arena.deinit();
        const case_alloc = case_arena.allocator();
        const input = jsjson.prop(case, "input").?;
        const observed = jsjson.prop(case, "observed").?;
        if (jsjson.prop(observed, "threw").?.bool) {
            mismatches += 1;
            continue;
        }
        const params = try toLive(case_alloc, jsjson.prop(input, "params").?);
        const invoked = jsjson.prop(observed, "invocationCount").?.number;
        var no_runner: NoRunner = .{};
        var ctx: plugin.Ctx = .{
            .alloc = case_alloc,
            .env = env.env(),
            .home = fixture.home,
            // The refusals never reach the process; the allowed cases run the
            // fixture's stub through the real runner.
            .proc = if (invoked == 0) no_runner.runner() else pi_proc.std_runner,
        };
        fixture.resetLogs();
        var outcome = memory.execute(&ctx, params) catch |err| {
            std.debug.print("M4 {s}: execute failed: {s}\n", .{ jsjson.prop(case, "id").?.string, @errorName(err) });
            mismatches += 1;
            continue;
        };
        defer outcome.deinit(case_alloc);

        if (invoked == 0) {
            refusals += 1;
            if (no_runner.calls != 0) {
                std.debug.print("M4 {s}: runner called\n", .{jsjson.prop(case, "id").?.string});
                mismatches += 1;
            }
            if (!outcome.is_err) {
                std.debug.print("M4 {s}: not is_err\n", .{jsjson.prop(case, "id").?.string});
                mismatches += 1;
            }
            if (!std.mem.eql(u8, outcome.text, jsjson.prop(observed, "text").?.string)) {
                std.debug.print("M4 {s}: text got '{s}' want '{s}'\n", .{
                    jsjson.prop(case, "id").?.string,
                    outcome.text,
                    jsjson.prop(observed, "text").?.string,
                });
                mismatches += 1;
            }
            if (outcome.details_json != null) {
                std.debug.print("M4 {s}: has details\n", .{jsjson.prop(case, "id").?.string});
                mismatches += 1;
            }
            if (jsjson.prop(observed, "hasDetails").?.bool) mismatches += 1;
            if (!jsjson.prop(observed, "hasIsError").?.bool) {
                std.debug.print("M4 {s}: hasIsError false\n", .{jsjson.prop(case, "id").?.string});
                mismatches += 1;
            }
            if (!jsjson.prop(observed, "isError").?.bool) {
                std.debug.print("M4 {s}: isError false\n", .{jsjson.prop(case, "id").?.string});
                mismatches += 1;
            }
        } else {
            allowed += 1;
            if (no_runner.calls != 0) mismatches += 1;
            if (outcome.is_err) mismatches += 1;
            if (!std.mem.eql(u8, outcome.text, jsjson.prop(observed, "text").?.string)) mismatches += 1;
            if (outcome.details_json == null) mismatches += 1;
            if (!jsjson.prop(observed, "hasDetails").?.bool) mismatches += 1;
            if (jsjson.prop(observed, "hasIsError").?.bool) mismatches += 1;
        }
    }
    std.debug.print("P05-MEMORY M4 cases={d} (refused={d}, allowed={d}), mismatches={d}\n", .{ cases.len, refusals, allowed, mismatches });
    try testing.expectEqual(@as(usize, 29), refusals);
    try testing.expectEqual(@as(usize, 6), allowed);
    try testing.expectEqual(@as(usize, 0), mismatches);
}

// ---------------------------------------------------------------------------
// P05-MEMORY process boundary: shared mode, failures, cancellation.
// ---------------------------------------------------------------------------

test "P05-MEMORY shared mode runs the client and keeps an explicit dir local" {
    const alloc = testing.allocator;
    var fixture = try Fixture.init(alloc);
    defer fixture.deinit();
    try fixture.writeStdout("");
    try fixture.setDefaultConfig(alloc, true);
    var env: TestEnv = .{
        .path_value = fixture.bin_dir,
        .bin = fixture.mstore_path,
        .remote_python = fixture.python_path,
    };
    var args_arena = std.heap.ArenaAllocator.init(alloc);
    defer args_arena.deinit();
    var args = try std.json.parseFromSlice(std.json.Value, args_arena.allocator(), "{\"action\":\"stats\"}", .{});
    defer args.deinit();
    var ctx: plugin.Ctx = .{ .alloc = alloc, .env = env.env(), .home = fixture.home };
    fixture.resetLogs();
    var outcome = try memory.execute(&ctx, args.value);
    defer outcome.deinit(alloc);
    try testing.expect(!outcome.is_err);
    const python = try fixture.recorded(alloc, .python);
    defer alloc.free(python);
    defer for (python) |arg| alloc.free(arg);
    const client = try fixture.clientPath(alloc);
    defer alloc.free(client);
    const config = try fixture.configPath(alloc);
    defer alloc.free(config);
    try expectArgs(alloc, python, &.{ client, "--config", config, "--cli", "stats" });
    const mstore = try fixture.recorded(alloc, .mstore);
    defer alloc.free(mstore);
    defer for (mstore) |arg| alloc.free(arg);
    try testing.expectEqual(@as(usize, 0), mstore.len);

    // `MSTORE_REMOTE_PYTHON` names the interpreter (the extension's own `||`).
    env.remote_python = fixture.mstore_path;
    fixture.resetLogs();
    var second = try memory.execute(&ctx, args.value);
    defer second.deinit(alloc);
    try testing.expect(!second.is_err);
    const redirected = try fixture.recorded(alloc, .mstore);
    defer alloc.free(redirected);
    defer for (redirected) |arg| alloc.free(arg);
    try testing.expect(redirected.len > 0);

    // `MSTORE_REMOTE_CONFIG` names another configuration: the client stays
    // under the run's home (the extension's `REMOTE_CLIENT`), and the argv
    // carries the named configuration. The tests point it at a temp file.
    const explicit = try std.fs.path.join(alloc, &.{ fixture.root, "explicit-remote.json" });
    defer alloc.free(explicit);
    try iog.writeFile(iog.cwd(), explicit, "{\"url\":\"http://127.0.0.1:1\"}\n");
    env.remote_config = explicit;
    env.remote_python = fixture.python_path;
    fixture.resetLogs();
    var explicit_run = try memory.execute(&ctx, args.value);
    defer explicit_run.deinit(alloc);
    try testing.expect(!explicit_run.is_err);
    const explicit_args = try fixture.recorded(alloc, .python);
    defer alloc.free(explicit_args);
    defer for (explicit_args) |arg| alloc.free(arg);
    try expectArgs(alloc, explicit_args, &.{ client, "--config", explicit, "--cli", "stats" });
    env.remote_config = null;

    // An explicit dir keeps the local binary: the extension's `--dir` rule.
    var dir_args = try std.json.parseFromSlice(std.json.Value, alloc, "{\"action\":\"stats\",\"dir\":\"/tmp/store\"}", .{});
    defer dir_args.deinit();
    env.remote_python = fixture.python_path;
    fixture.resetLogs();
    var third = try memory.execute(&ctx, dir_args.value);
    defer third.deinit(alloc);
    const local = try fixture.recorded(alloc, .mstore);
    defer alloc.free(local);
    defer for (local) |arg| alloc.free(arg);
    try expectArgs(alloc, local, &.{ "stats", "--dir", "/tmp/store" });
    const none = try fixture.recorded(alloc, .python);
    defer alloc.free(none);
    defer for (none) |arg| alloc.free(arg);
    try testing.expectEqual(@as(usize, 0), none.len);
}

test "P05-MEMORY a failed shared call is reported, never retried against the local binary" {
    const alloc = testing.allocator;
    var fixture = try Fixture.init(alloc);
    defer fixture.deinit();
    try fixture.writeStdout("");
    try fixture.setDefaultConfig(alloc, true);
    // The python stub fails with its own stdout/stderr.
    try fixture.setStub(.python, .{ .exit_code = 7, .stdout = "shared down", .stderr = "connection refused" });
    var env: TestEnv = .{
        .path_value = fixture.bin_dir,
        .bin = fixture.mstore_path,
        .remote_python = fixture.python_path,
    };
    var args = try std.json.parseFromSlice(std.json.Value, alloc, "{\"action\":\"recall\",\"query\":\"q\"}", .{});
    defer args.deinit();
    var ctx: plugin.Ctx = .{ .alloc = alloc, .env = env.env(), .home = fixture.home };
    fixture.resetLogs();
    var outcome = try memory.execute(&ctx, args.value);
    defer outcome.deinit(alloc);
    try testing.expect(outcome.is_err);
    try testing.expectEqualStrings("mstore exited 7\nstdout: shared down\nstderr: connection refused", outcome.text);
    try testing.expect(outcome.details_json == null);
    // The local binary was never started: no silent local store.
    const mstore = try fixture.recorded(alloc, .mstore);
    defer for (mstore) |arg| alloc.free(arg);
    try testing.expectEqual(@as(usize, 0), mstore.len);
}

test "P05-MEMORY a nonzero mstore exit is the extension's returned error" {
    const alloc = testing.allocator;
    var fixture = try Fixture.init(alloc);
    defer fixture.deinit();
    // The stub fails with its own stdout and stderr.
    try fixture.setStub(.mstore, .{ .exit_code = 3, .stdout = "partial", .stderr = "boom" });
    var env: TestEnv = .{ .path_value = fixture.bin_dir, .bin = fixture.mstore_path };
    var ctx: plugin.Ctx = .{ .alloc = alloc, .env = env.env(), .home = fixture.home };
    var args = try std.json.parseFromSlice(std.json.Value, alloc, "{\"action\":\"store\",\"topic\":\"t\",\"content\":\"c\"}", .{});
    defer args.deinit();
    var outcome = try memory.execute(&ctx, args.value);
    defer outcome.deinit(alloc);
    try testing.expect(outcome.is_err);
    try testing.expectEqualStrings("mstore exited 3\nstdout: partial\nstderr: boom", outcome.text);
    try testing.expect(outcome.details_json == null);
}

test "P05-MEMORY a missing mstore binary is the extension's error text, not a crash" {
    const alloc = testing.allocator;
    var fixture = try Fixture.init(alloc);
    defer fixture.deinit();
    const missing = try std.fs.path.join(alloc, &.{ fixture.bin_dir, "no-such-mstore" });
    defer alloc.free(missing);
    var env: TestEnv = .{ .path_value = fixture.bin_dir, .bin = missing };
    var ctx: plugin.Ctx = .{ .alloc = alloc, .env = env.env(), .home = fixture.home };
    var args = try std.json.parseFromSlice(std.json.Value, alloc, "{\"action\":\"stats\"}", .{});
    defer args.deinit();
    var outcome = try memory.execute(&ctx, args.value);
    defer outcome.deinit(alloc);
    try testing.expect(outcome.is_err);
    const expected = try std.fmt.allocPrint(alloc, "mstore exited 127\nstdout: (empty)\nstderr: Error: spawn {s} ENOENT", .{missing});
    defer alloc.free(expected);
    try testing.expectEqualStrings(expected, outcome.text);
    try testing.expect(outcome.details_json == null);
}

const Cancel = struct {
    flag: bool = false,
    cancel_src: tools.CancelSrc = .{ .vt = &Bind.vt },

    const Bind = tools.CancelSrc.Bind(@This(), isCanceled);

    fn isCanceled(self: *@This()) bool {
        return self.flag;
    }
};

test "P05-MEMORY a cancelled call kills the mstore child and reports the failure" {
    const alloc = testing.allocator;
    var fixture = try Fixture.init(alloc);
    defer fixture.deinit();
    // The stub stays alive until it is killed, so the cancel has a child to
    // end.
    try fixture.setStub(.mstore, .{ .sleep_ms = 30_000 });
    var env: TestEnv = .{ .path_value = fixture.bin_dir, .bin = fixture.mstore_path };
    var cancel: Cancel = .{};
    cancel.flag = true;
    var ctx: plugin.Ctx = .{ .alloc = alloc, .env = env.env(), .home = fixture.home, .cancel = &cancel.cancel_src };
    var args = try std.json.parseFromSlice(std.json.Value, alloc, "{\"action\":\"stats\"}", .{});
    defer args.deinit();
    var outcome = try memory.execute(&ctx, args.value);
    defer outcome.deinit(alloc);
    try testing.expect(outcome.is_err);
    // A child the signal ended has no exit code of its own: the extension
    // reports 1 for it (`code ?? 1`).
    try testing.expectEqualStrings("mstore exited 1\nstdout: (empty)\nstderr: (empty)", outcome.text);
    try testing.expect(outcome.details_json == null);
}

// ---------------------------------------------------------------------------
// P05-MEMORY M6: the result shaping.
// ---------------------------------------------------------------------------

const Payload = struct { id: []const u8, bytes: []const u8 };

const m6_payloads = [_]Payload{
    .{ .id = "M6-results-empty", .bytes = "{\"results\":[]}" },
    .{ .id = "M6-results-one", .bytes = "{\"results\":[{\"id\":1,\"score\":0.5,\"topic\":\"t1\",\"content\":\"c1\"}]}" },
    .{ .id = "M6-results-three", .bytes = "{\"results\":[{\"id\":1,\"score\":0.5,\"topic\":\"t1\",\"content\":\"c1\"},{\"id\":2,\"score\":0.25,\"topic\":\"t2\",\"content\":\"c2\"},{\"id\":3,\"score\":0.125,\"topic\":\"t3\",\"content\":\"c3\"}]}" },
    .{ .id = "M6-results-score-0", .bytes = "{\"results\":[{\"id\":1,\"score\":0,\"topic\":\"t\",\"content\":\"c\"}]}" },
    .{ .id = "M6-results-score-0.0625", .bytes = "{\"results\":[{\"id\":1,\"score\":0.0625,\"topic\":\"t\",\"content\":\"c\"}]}" },
    .{ .id = "M6-results-score-0.1", .bytes = "{\"results\":[{\"id\":1,\"score\":0.1,\"topic\":\"t\",\"content\":\"c\"}]}" },
    .{ .id = "M6-results-id-number", .bytes = "{\"results\":[{\"id\":7,\"score\":0.5,\"topic\":\"t\",\"content\":\"c\"}]}" },
    .{ .id = "M6-results-id-string", .bytes = "{\"results\":[{\"id\":\"7\",\"score\":0.5,\"topic\":\"t\",\"content\":\"c\"}]}" },
    .{ .id = "M6-results-id-null", .bytes = "{\"results\":[{\"id\":null,\"score\":0.5,\"topic\":\"t\",\"content\":\"c\"}]}" },
    .{ .id = "M6-results-id-boolean", .bytes = "{\"results\":[{\"id\":true,\"score\":0.5,\"topic\":\"t\",\"content\":\"c\"}]}" },
    .{ .id = "M6-results-id-array", .bytes = "{\"results\":[{\"id\":[1,2],\"score\":0.5,\"topic\":\"t\",\"content\":\"c\"}]}" },
    .{ .id = "M6-results-id-object", .bytes = "{\"results\":[{\"id\":{\"a\":1},\"score\":0.5,\"topic\":\"t\",\"content\":\"c\"}]}" },
    .{ .id = "M6-results-missing-score", .bytes = "{\"results\":[{\"id\":1,\"topic\":\"t\",\"content\":\"c\"}]}" },
    .{ .id = "M6-results-missing-topic", .bytes = "{\"results\":[{\"id\":1,\"score\":0.5,\"content\":\"c\"}]}" },
    .{ .id = "M6-results-missing-content", .bytes = "{\"results\":[{\"id\":1,\"score\":0.5,\"topic\":\"t\"}]}" },
    .{ .id = "M6-results-score-string", .bytes = "{\"results\":[{\"id\":1,\"score\":\"0.5\",\"topic\":\"t\",\"content\":\"c\"}]}" },
    .{ .id = "M6-walk-one", .bytes = "{\"walk\":[{\"depth\":0,\"id\":1,\"via_kind\":\"related\",\"topic\":\"t\"}]}" },
    .{ .id = "M6-walk-three", .bytes = "{\"walk\":[{\"depth\":0,\"id\":1,\"via_kind\":\"related\",\"topic\":\"t\"},{\"depth\":1,\"id\":2,\"via_kind\":\"caused\",\"topic\":\"u\"},{\"depth\":3,\"id\":3,\"via_kind\":\"supports\",\"topic\":\"v\"}]}" },
    .{ .id = "M6-walk-missing-depth", .bytes = "{\"walk\":[{\"id\":1,\"via_kind\":\"related\",\"topic\":\"t\"}]}" },
    .{ .id = "M6-walk-negative-depth", .bytes = "{\"walk\":[{\"depth\":-1,\"id\":1,\"via_kind\":\"related\",\"topic\":\"t\"}]}" },
    .{ .id = "M6-extra-walk-depth-float", .bytes = "{\"walk\":[{\"depth\":1.5,\"id\":1,\"via_kind\":\"related\",\"topic\":\"t\"}]}" },
    .{ .id = "M6-extra-walk-depth-string", .bytes = "{\"walk\":[{\"depth\":\"1\",\"id\":1,\"via_kind\":\"related\",\"topic\":\"t\"}]}" },
    .{ .id = "M6-extra-walk-item-null", .bytes = "{\"walk\":[null]}" },
    .{ .id = "M6-extra-nodes-object", .bytes = "{\"nodes\":{\"a\":1}}" },
    .{ .id = "M6-id-number", .bytes = "{\"id\":5}" },
    .{ .id = "M6-affected-number", .bytes = "{\"affected\":3}" },
    .{ .id = "M6-store-shape", .bytes = "{\"dir\":\"/x\",\"nodes\":2,\"edges\":1}" },
    .{ .id = "M6-nodes-number", .bytes = "{\"nodes\":4}" },
    .{ .id = "M6-top-level-null", .bytes = "null" },
    .{ .id = "M6-top-level-array", .bytes = "[1,2,3]" },
    .{ .id = "M6-top-level-zero", .bytes = "0" },
    .{ .id = "M6-top-level-number", .bytes = "42" },
    .{ .id = "M6-whitespace-padded", .bytes = "  \n\t {\"results\":[{\"id\":1,\"score\":0.5,\"topic\":\"t\",\"content\":\"c\"}]}  \n " },
    .{ .id = "M6-bom-padded", .bytes = "\u{feff}{\"id\":5}" },
    .{ .id = "M6-not-json", .bytes = "mstore: unknown command" },
    .{ .id = "M6-empty-output", .bytes = "" },
    .{ .id = "M6-invalid-utf8", .bytes = "\x7b\x22\x69\x64\x22\x3a\xff\xfe\x7d" },
    .{ .id = "M6-extra-results-unicode-topic", .bytes = "{\"results\":[{\"id\":1,\"score\":0.5,\"topic\":\"caf\u{e9} \u{4e2d}\u{6587}\",\"content\":\"c\"}]}" },
    .{ .id = "M6-extra-results-emoji-content", .bytes = "{\"results\":[{\"id\":1,\"score\":0.5,\"topic\":\"t\",\"content\":\"\u{1f600} ok\"}]}" },
    .{ .id = "M6-extra-results-content-with-newline", .bytes = "{\"results\":[{\"id\":1,\"score\":0.5,\"topic\":\"t\",\"content\":\"line1\\nline2\"}]}" },
    .{ .id = "M6-extra-padding-nbsp", .bytes = "\u{a0}{}\u{a0}" },
    .{ .id = "M6-extra-padding-zero-width", .bytes = "\u{200b}{}\u{200b}" },
    .{ .id = "M6-extra-results-score-1e308", .bytes = "{\"results\":[{\"id\":1,\"score\":1e308,\"topic\":\"t\",\"content\":\"c\"}]}" },
    .{ .id = "M6-extra-results-lone-surrogate-content", .bytes = "{\"results\":[{\"id\":1,\"score\":0.5,\"topic\":\"t\",\"content\":\"\\ud800\"}]}" },
    .{ .id = "M6-extra-top-level-proto-key", .bytes = "{\"__proto__\":{\"polluted\":true},\"id\":1}" },
    .{ .id = "M6-extra-top-level-duplicate-keys", .bytes = "{\"id\":1,\"id\":2}" },
    .{ .id = "M6-extra-results-item-not-object", .bytes = "{\"results\":[\"x\"]}" },
    .{ .id = "M6-extra-results-item-null", .bytes = "{\"results\":[null]}" },
    .{ .id = "M6-extra-results-score-null", .bytes = "{\"results\":[{\"id\":1,\"score\":null,\"topic\":\"t\",\"content\":\"c\"}]}" },
    .{ .id = "M6-extra-results-score-boolean", .bytes = "{\"results\":[{\"id\":1,\"score\":true,\"topic\":\"t\",\"content\":\"c\"}]}" },
    .{ .id = "M6-extra-results-score-array", .bytes = "{\"results\":[{\"id\":1,\"score\":[1],\"topic\":\"t\",\"content\":\"c\"}]}" },
    .{ .id = "M6-extra-results-score-object", .bytes = "{\"results\":[{\"id\":1,\"score\":{\"a\":1},\"topic\":\"t\",\"content\":\"c\"}]}" },
};

fn runShapingCase(
    alloc: Allocator,
    fixture: *Fixture,
    env: *TestEnv,
    case: jsjson.Value,
    payload: []const u8,
) !bool {
    try fixture.writeStdout(payload);
    fixture.resetLogs();
    var ctx: plugin.Ctx = .{ .alloc = alloc, .env = env.env(), .home = fixture.home };
    var args = try std.json.parseFromSlice(std.json.Value, alloc, "{\"action\":\"stats\"}", .{});
    defer args.deinit();
    const observed = jsjson.prop(case, "observed").?;
    const threw = jsjson.prop(observed, "threw").?.bool;
    var outcome = memory.execute(&ctx, args.value) catch |err| {
        if (!threw) {
            std.debug.print("M6 {s}: unexpected error {s}\n", .{ jsjson.prop(case, "id").?.string, @errorName(err) });
            return false;
        }
        if (err != error.ShapeThrew) return false;
        if (jsjson.prop(observed, "summary").? != .null) return false;
        return true;
    };
    defer outcome.deinit(alloc);
    if (threw) {
        std.debug.print("M6 {s}: expected a thrown shaping failure\n", .{jsjson.prop(case, "id").?.string});
        return false;
    }
    if (outcome.is_err) return false;
    if (!jsjson.prop(observed, "hasDetails").?.bool) return false;
    if (outcome.details_json == null) return false;
    try expectPayload(jsjson.prop(observed, "summary").?, outcome.text);

    const details = jsjson.prop(observed, "details").?;
    if (jsjson.prop(details, "kind")) |kind| {
        if (std.mem.eql(u8, kind.string, "undefined")) {
            if (outcome.details_json != null) return false;
        } else return false;
    } else if (jsjson.prop(details, "value")) |value| {
        var parsed = jsjson.parse(alloc, outcome.details_json.?) catch return false;
        defer parsed.deinit();
        if (!jsonEqual(parsed.value, value)) return false;
    } else {
        try expectPayload(details, outcome.details_json.?);
    }
    return true;
}

test "P05-MEMORY the captured schema is the one the native validator accepts" {
    const alloc = testing.allocator;
    const text = try readReference(alloc);
    defer alloc.free(text);
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    var reference = try jsjson.parse(arena.allocator(), text);
    defer reference.deinit();
    const cases = groupCases(jsjson.prop(reference.value, "cases").?.array, "M2");

    var mismatches: usize = 0;
    var validated: usize = 0;
    for (cases) |case| {
        var case_arena = std.heap.ArenaAllocator.init(alloc);
        defer case_arena.deinit();
        const case_alloc = case_arena.allocator();
        const params = jsjson.prop(jsjson.prop(case, "input").?, "params").?;
        const raw = try jsjson.stringify(case_alloc, params);
        var checked = try plugin.check(case_alloc, memory.name, memory.schema_json, true, raw);
        defer checked.deinit(case_alloc);
        validated += 1;
        switch (checked) {
            .valid => {},
            .invalid => |message| {
                // The two extra-number cases above the 2^53 range and the
                // -0 case all remain JSON numbers; the undeclared consolidate
                // keys remain additional properties (the schema never says
                // `additionalProperties: false`).
                std.debug.print("P05-MEMORY validation refused {s}: {s}\n", .{ jsjson.prop(case, "id").?.string, message });
                mismatches += 1;
            },
        }
    }
    // The action enum is enforced before the handler, as in Pi.
    var refused = try plugin.check(alloc, memory.name, memory.schema_json, true, "{\"action\":\"not_an_action\"}");
    defer refused.deinit(alloc);
    try testing.expect(refused == .invalid);

    std.debug.print("P05-MEMORY validation cases={d}, mismatches={d}\n", .{ validated, mismatches });
    try testing.expectEqual(@as(usize, 340), validated);
    try testing.expectEqual(@as(usize, 0), mismatches);
}

test "P05-MEMORY the tool is published in Pi mode only when the profile loads memory.ts" {
    const alloc = testing.allocator;
    var resolved: plugin_enable.Resolved = .{ .alloc = alloc };
    defer resolved.deinit();
    const at = plugin.indexOf(memory.name) orelse return error.TestUnexpectedResult;

    // The profile loads no extension: the name is absent from Pi's extension
    // tool list.
    const without = try pi_mode.extensionTools(alloc, &resolved);
    defer alloc.free(without);
    for (without) |name| try testing.expect(!std.mem.eql(u8, name, memory.name));

    // The profile loads `memory.ts`: the tool is published under its exact
    // public name.
    resolved.set.enabled[at] = true;
    resolved.memory = true;
    const with = try pi_mode.extensionTools(alloc, &resolved);
    defer alloc.free(with);
    var found = false;
    for (with) |name| {
        if (std.mem.eql(u8, name, memory.name)) found = true;
    }
    try testing.expect(found);
}

test "P05-MEMORY M6: the result shaping matches the captured payloads" {
    const alloc = testing.allocator;
    const text = try readReference(alloc);
    defer alloc.free(text);
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    var reference = try jsjson.parse(arena.allocator(), text);
    defer reference.deinit();
    const cases = jsjson.prop(reference.value, "cases").?.array;

    var fixture = try Fixture.init(alloc);
    defer fixture.deinit();
    var env: TestEnv = .{ .path_value = fixture.bin_dir, .bin = fixture.mstore_path };
    try fixture.setDefaultConfig(alloc, false);

    var replayed: usize = 0;
    var mismatches: usize = 0;
    for (m6_payloads) |payload| {
        const case = findCase(cases, payload.id) orelse {
            std.debug.print("M6 case {s} is not in the reference\n", .{payload.id});
            mismatches += 1;
            continue;
        };
        replayed += 1;
        if (!try runShapingCase(alloc, &fixture, &env, case, payload.bytes)) {
            std.debug.print("M6 {s}: mismatch\n", .{payload.id});
            mismatches += 1;
        }
    }

    // Boundary payloads are generated, not tabled.
    const depth = struct {
        var buffer: std.ArrayList(u8) = .empty;
        fn payload(a: Allocator) ![]u8 {
            buffer = .empty;
            for (0..600) |_| try buffer.appendSlice(a, "{\"nested\":");
            try buffer.appendSlice(a, "{\"leaf\":1}");
            for (0..600) |_| try buffer.appendSlice(a, "}");
            return buffer.toOwnedSlice(a);
        }
    };
    const depth_payload = try depth.payload(alloc);
    defer alloc.free(depth_payload);
    if (findCase(cases, "M6-json-depth-600")) |case| {
        replayed += 1;
        if (!try runShapingCase(alloc, &fixture, &env, case, depth_payload)) {
            std.debug.print("M6 M6-json-depth-600: mismatch\n", .{});
            mismatches += 1;
        }
    }

    const cap_ascii = try alloc.alloc(u8, memory.stdout_cap + 1);
    defer alloc.free(cap_ascii);
    @memset(cap_ascii, 'a');
    if (findCase(cases, "M6-stdout-cap-plus-one")) |case| {
        replayed += 1;
        if (!try runShapingCase(alloc, &fixture, &env, case, cap_ascii)) {
            std.debug.print("M6 M6-stdout-cap-plus-one: mismatch\n", .{});
            mismatches += 1;
        }
    }
    // `M6-extra-cap-plus-one-multibyte` is not replayed: Node hands the payload
    // to the extension in 64 KiB pipe chunks, and the extension decodes each
    // chunk separately, so every chunk boundary that splits a euro contributes
    // its own U+FFFD (15 of them for this payload). pz reads the child's bytes
    // once and caps them once; reproducing Node's pipe chunk boundaries would
    // pin a transport artifact, not the extension's behavior.

    std.debug.print("P05-MEMORY M6 cases replayed={d}, mismatches={d}\n", .{ replayed, mismatches });
    try testing.expectEqual(@as(usize, 54), replayed);
    try testing.expectEqual(@as(usize, 0), mismatches);
}

// ---------------------------------------------------------------------------
// ENV-WIN: the Windows read, reproduced on any host.
// ---------------------------------------------------------------------------

test "ENV-WIN: the memory tool runs the command MSTORE_BIN names, not the PATH text" {
    const alloc = testing.allocator;
    var fixture = try Fixture.init(alloc);
    defer fixture.deinit();
    try fixture.writeStdout("");
    // The Windows read: one buffer for every borrowed value, so reading
    // `MSTORE_BIN` and then `PATH` used to leave the command holding the PATH's
    // bytes, and a PATH longer than the kilobyte read as unset.
    var env: plugin.WindowsEnv = .{ .entries = &.{
        .{ .key = memory.mstore_bin_env, .value = "mstore" },
        .{ .key = "PATH", .value = fixture.bin_dir },
    } };
    var ctx: plugin.Ctx = .{ .alloc = alloc, .env = env.env(), .home = fixture.home };
    var args = try std.json.parseFromSlice(std.json.Value, alloc, "{\"action\":\"store\",\"topic\":\"t\",\"content\":\"c\"}", .{});
    defer args.deinit();
    fixture.resetLogs();
    var outcome = try memory.execute(&ctx, args.value);
    defer outcome.deinit(alloc);
    if (outcome.is_err) std.debug.print("ENV-WIN memory outcome: {s}\n", .{outcome.text});
    try testing.expect(!outcome.is_err);
    const recorded = try fixture.recorded(alloc, .mstore);
    defer alloc.free(recorded);
    defer for (recorded) |arg| alloc.free(arg);
    // The fake `mstore` ran: the command was the binary on the PATH, not the
    // PATH text (a shell script records its arguments without argv[0]).
    try testing.expect(recorded.len > 0);
    try testing.expectEqualStrings("store", recorded[0]);
}
