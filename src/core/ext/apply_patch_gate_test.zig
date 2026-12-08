//! P22 I9/I1: replay exact JSON bytes from the installed plugin, never a real profile.
const std = @import("std");
const gate = @import("apply_patch_gate.zig");
const def = @import("apply_patch_def.zig");
const OhSnap = @import("ohsnap");
const oh = OhSnap{};
const a = std.testing.allocator;
const Value = std.json.Value;
const Case = struct { name: []const u8, input: Value, expected: []const u8 };
const Reference = struct { group: []const u8, count: usize, cases: []const Case };
const Pin = struct { group: []const u8, bytes: []const u8, hash: []const u8, count: usize };
const pins = [_]Pin{
    .{ .group = "AP-cfg", .bytes = @embedFile("p22_reference/AP-cfg.json"), .hash = "39dd384cb3d552d3c413905cb5ab2a40401ae18205572a777667c19f919679c7", .count = 28 },
    .{ .group = "AP-pred", .bytes = @embedFile("p22_reference/AP-pred.json"), .hash = "d3e07fb64e0b3391935bc5bac76e5a5cf341828cade1d128c6875a6dd8f2256d", .count = 108 },
    .{ .group = "AP-gate", .bytes = @embedFile("p22_reference/AP-gate.json"), .hash = "521bdd521afd232a0fcdb10c4f83d520b00d49c376192f7a78bf16766045fd3a", .count = 288 },
    .{ .group = "AP-veto", .bytes = @embedFile("p22_reference/AP-veto.json"), .hash = "78dd7d8aefbd52b214439bb877435ffd8ee5b50b247ace45c06e90898fe76370", .count = 180 },
    .{ .group = "AP-def", .bytes = @embedFile("p22_reference/AP-def.json"), .hash = "05ccd9c54e323518740319414efd6b975521a879ac42c734a003e3df904a3b8d", .count = 1 },
    .{ .group = "AP-utf8", .bytes = @embedFile("p22_reference/AP-utf8.json"), .hash = "4cc122ddadcc76f551953de9fb653bf6d1a5f40b233ee1ac08cc99ca8b662683", .count = 6 },
};
fn hash(bytes: []const u8) [64]u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    return std.fmt.bytesToHex(digest, .lower);
}
fn reference(index: usize) !std.json.Parsed(Reference) {
    return std.json.parseFromSlice(Reference, a, pins[index].bytes, .{});
}
fn field(v: Value, key: []const u8) Value { return v.object.get(key).?; }
fn modelFrom(v: Value) ?gate.Model {
    if (v == .null) return null;
    return .{ .id = if (v.object.get("id")) |id| id.string else "", .api = if (v.object.get("api")) |api| api.string else "" };
}
fn modeFrom(v: Value) gate.Mode { return std.meta.stringToEnum(gate.Mode, field(v, "mode").string).?; }
fn namesFrom(alloc: std.mem.Allocator, v: Value) ![]const []const u8 {
    const out = try alloc.alloc([]const u8, v.array.items.len);
    for (v.array.items, out) |item, *name| name.* = item.string;
    return out;
}
fn expectJson(expected: []const u8, actual: []u8) !void {
    // An ohsnap serialized-payload snapshot, with the oracle bytes as the authoritative text.
    const text = try std.fmt.allocPrint(a, "[]u8\n  \"{s}\"", .{expected});
    defer a.free(text);
    try oh.snap(@src(), text).expectEqual(actual);
}
fn encode(alloc: std.mem.Allocator, value: anytype) ![]u8 {
    return std.json.Stringify.valueAlloc(alloc, value, .{ .emit_null_optional_fields = true });
}
fn configJson(alloc: std.mem.Allocator, cfg: gate.Config) ![]u8 {
    try gate.requireSupported(cfg);
    return encode(alloc, .{ .mode = @tagName(cfg.mode), .patterns = &gate.default_patterns, .usedDefaults = true });
}
fn configInput(alloc: std.mem.Allocator, input: Value) !gate.Config {
    const kind = std.StaticStringMap(enum { bytes, absent, directory, megabyte, hex }).initComptime(.{
        .{ "bytes", .bytes }, .{ "absent", .absent }, .{ "directory", .directory }, .{ "megabyte", .megabyte }, .{ "hex", .hex },
    }).get(field(input, "kind").string).?;
    return switch (kind) {
        .bytes => gate.loadDefault(alloc, .{ .bytes = field(input, "text").string }, .auto),
        .absent => gate.loadDefault(alloc, .missing, .auto),
        .directory => gate.loadDefault(alloc, .unreadable, .auto),
        .hex => blk: {
            const hex = field(input, "hex").string;
            const bytes = try alloc.alloc(u8, hex.len / 2);
            defer alloc.free(bytes);
            break :blk gate.loadDefault(alloc, .{ .bytes = try std.fmt.hexToBytes(bytes, hex) }, .auto);
        },
        .megabyte => blk: {
            const text = try alloc.alloc(u8, gate.max_config_bytes);
            defer alloc.free(text);
            @memset(text, ' ');
            const prefix = "{\"mode\":\"off\"}";
            @memcpy(text[0..prefix.len], prefix);
            break :blk gate.loadDefault(alloc, .{ .bytes = text }, .auto);
        },
    };
}

test "P22G pinned oracle bytes and counts" {
    var count: usize = 0;
    for (pins, 0..) |pin, index| {
        const digest = hash(pin.bytes);
        try std.testing.expectEqualStrings(pin.hash, &digest);
        const parsed = try reference(index);
        defer parsed.deinit();
        try std.testing.expectEqualStrings(pin.group, parsed.value.group);
        try std.testing.expectEqual(pin.count, parsed.value.count);
        try std.testing.expectEqual(pin.count, parsed.value.cases.len);
        count += pin.count;
    }
    try std.testing.expectEqual(@as(usize, 611), count);
    const digest = hash(def.description);
    try std.testing.expectEqualStrings(def.description_sha256, &digest);
}

test "P22G config file states AP-cfg" {
    const parsed = try reference(0);
    defer parsed.deinit();
    var exact: usize = 0;
    var refused: usize = 0;
    for (parsed.value.cases) |case| {
        const cfg = try configInput(a, case.input);
        // I1 deliberately refuses ALL supplied regex strings, even invalid-only arrays;
        // deciding ECMAScript validity would itself require the deferred I5 engine.
        const custom = std.StaticStringMap(void).initComptime(.{
            .{ "patterns-5", {} }, .{ "patterns-6", {} }, .{ "patterns-7", {} },
        }).has(case.name);
        if (custom) {
            try std.testing.expectError(error.UnsupportedApplyPatchPatterns, gate.requireSupported(cfg));
            refused += 1;
        } else {
            const out = try configJson(a, cfg);
            defer a.free(out);
            try expectJson(case.expected, out);
            exact += 1;
        }
    }
    try std.testing.expectEqual(@as(usize, 25), exact);
    try std.testing.expectEqual(@as(usize, 3), refused);
}

test "P22G predicate matrix AP-pred" {
    const parsed = try reference(1);
    defer parsed.deinit();
    var exact: usize = 0;
    var refused: usize = 0;
    for (parsed.value.cases) |case| {
        const input = case.input;
        const model = modelFrom(field(input, "model"));
        const cfg: gate.Config = .{ .mode = .auto, .patterns = if (field(input, "patterns") == .null) .defaults else .custom };
        const result = gate.isGpt(cfg, model) catch |err| switch (err) {
            error.UnsupportedApplyPatchPatterns => { refused += 1; continue; },
            else => return err,
        };
        const out = try encode(a, result);
        defer a.free(out);
        try expectJson(case.expected, out);
        exact += 1;
    }
    // No-model, Codex API, and empty-id paths return before consulting custom patterns.
    try std.testing.expectEqual(@as(usize, 50), exact);
    try std.testing.expectEqual(@as(usize, 58), refused);
}

const registry_full: []const []const u8 = &.{ "read", "bash", "edit", "write", "apply_patch", "todo_write", "todo_read", "web_fetch", "grep", "find", "ls" };
fn inRegistry(name: []const u8, registry: usize) bool {
    const managed = std.StaticStringMap(enum { edit, write, patch }).initComptime(.{
        .{ "edit", .edit }, .{ "write", .write }, .{ "apply_patch", .patch },
    }).get(name);
    if (managed) |m| {
        if (registry == 1 and (m == .edit or m == .write)) return false;
        if (registry == 2 and m == .patch) return false;
    }
    for (registry_full) |entry| if (std.mem.eql(u8, entry, name)) return true;
    return false;
}
fn gateJson(alloc: std.mem.Allocator, cfg: gate.Config, model: ?gate.Model, current: []const []const u8) ![]u8 {
    const next = try gate.desired(alloc, cfg, model, current);
    defer if (next) |names| alloc.free(names);
    var finals: [3]std.ArrayList([]const u8) = @splat(.empty);
    defer for (&finals) |*names| names.deinit(alloc);
    for (&finals, 0..) |*names, index| {
        for (next orelse current) |name| {
            // Pi doesn't call setActiveTools (or filter anything) when desired returns null.
            if (next == null or inRegistry(name, index)) try names.append(alloc, name);
        }
    }
    return encode(alloc, .{ .next = next, .final = [3][]const []const u8{ finals[0].items, finals[1].items, finals[2].items } });
}

test "P22G desiredActiveTools matrix AP-gate" {
    const parsed = try reference(2);
    defer parsed.deinit();
    for (parsed.value.cases) |case| {
        const current = try namesFrom(a, field(case.input, "current"));
        defer a.free(current);
        const out = try gateJson(a, .{ .mode = modeFrom(case.input) }, modelFrom(field(case.input, "model")), current);
        defer a.free(out);
        try expectJson(case.expected, out);
    }
}

test "P22G veto matrix AP-veto" {
    const parsed = try reference(3);
    defer parsed.deinit();
    for (parsed.value.cases) |case| {
        const out = try encode(a, try gate.veto(.{ .mode = modeFrom(case.input) }, modelFrom(field(case.input, "model")), field(case.input, "toolName").string));
        defer a.free(out);
        try expectJson(case.expected, out);
    }
}

test "P22G definition exact AP-def" {
    const parsed = try reference(4);
    defer parsed.deinit();
    const out = try def.json(a);
    defer a.free(out);
    try expectJson(parsed.value.cases[0].expected, out);
}

test "P22G config UTF8 replacement preserves explicit mode AP-utf8" {
    const parsed = try reference(5);
    defer parsed.deinit();
    for (parsed.value.cases) |case| {
        const out = try configJson(a, try configInput(a, case.input));
        defer a.free(out);
        try expectJson(case.expected, out);
    }
}

test "P22G T8 default on differs explicitly from installed auto" {
    const cfg = try gate.load(a, .missing);
    try std.testing.expectEqual(gate.Mode.on, cfg.mode);
    try std.testing.expect(try gate.blocks(cfg, null));
    const installed = try gate.loadDefault(a, .missing, .auto);
    try std.testing.expectEqual(gate.Mode.auto, installed.mode);
    try std.testing.expect(!try gate.blocks(installed, null));
}
