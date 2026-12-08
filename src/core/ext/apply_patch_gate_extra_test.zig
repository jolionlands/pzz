//! Pure-gate boundaries, ownership, cache, and non-oracle safety receipts.
const std = @import("std");
const gate = @import("apply_patch_gate.zig");
const def = @import("apply_patch_def.zig");
const pbt = @import("../prop_test.zig");
const OhSnap = @import("ohsnap");
const oh = OhSnap{};
const a = std.testing.allocator;

fn summary(cfg: gate.Config) ![]u8 {
    return std.fmt.allocPrint(a, "{s}/{s}/{s}", .{ @tagName(cfg.mode), @tagName(cfg.patterns), @tagName(cfg.diagnostic) });
}

test "P22G config diagnostics byte and depth bounds" {
    const inputs = [_]gate.Source{
        .missing, .unreadable,
        .{ .bytes = "\xEF\xBB\xBF{\"mode\":\"off\"}" },
        .{ .bytes = "{" }, .{ .bytes = "null" },
        .{ .bytes = "{\"mode\":\"ON\"}" },
        .{ .bytes = "{\"gptIdPatterns\":null}" },
        .{ .bytes = "{\"gptIdPatterns\":[]}" },
        .{ .bytes = "{\"gptIdPatterns\":[1,null]}" },
        .{ .bytes = "{\"gptIdPatterns\":[\"(\"]}" },
        .{ .bytes = "{\"mode\":\"off\",\"x\":\"[[[\\\"}]]]\"}" },
        .{ .bytes = "{\"x\":\"\xFF\",\"mode\":\"off\"}" },
    };
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    for (inputs) |input| {
        const text = try summary(try gate.load(a, input));
        defer a.free(text);
        try out.writer.print("{s}\n", .{text});
    }
    const large = try a.alloc(u8, gate.max_config_bytes + 1);
    defer a.free(large);
    @memset(large, ' ');
    const capped = try summary(try gate.parse(a, large));
    defer a.free(capped);
    try out.writer.print("{s}\n", .{capped});
    var deep: [gate.max_depth * 2 + 2]u8 = undefined;
    @memset(deep[0 .. gate.max_depth + 1], '[');
    @memset(deep[gate.max_depth + 1 ..], ']');
    const depth = try summary(try gate.parse(a, &deep));
    defer a.free(depth);
    try out.writer.print("{s}", .{depth});
    const text = try out.toOwnedSlice();
    defer a.free(text);
    try oh.snap(@src(),
        \\[]u8
        \\  "on/defaults/missing
        \\on/defaults/unreadable
        \\on/defaults/invalid_json
        \\on/defaults/invalid_json
        \\on/defaults/invalid_type
        \\on/defaults/invalid_mode
        \\on/defaults/invalid_patterns
        \\on/defaults/empty_patterns
        \\on/defaults/empty_patterns
        \\on/custom/custom_patterns
        \\off/defaults/none
        \\off/defaults/invalid_utf8
        \\on/defaults/byte_limit
        \\on/defaults/depth_limit"
    ).expectEqual(text);
}

test "P22G config cache changes only on explicit reset" {
    var cache: gate.Cache = .{};
    const first = try cache.load(a, .{ .bytes = "{\"mode\":\"off\"}" });
    const retained = try cache.load(a, .{ .bytes = "{\"mode\":\"on\"}" });
    cache.reset();
    const reset = try cache.load(a, .{ .bytes = "{\"mode\":\"auto\"}" });
    const text = try std.fmt.allocPrint(a, "{s}/{s}/{s}", .{ @tagName(first.mode), @tagName(retained.mode), @tagName(reset.mode) });
    defer a.free(text);
    try oh.snap(@src(),
        \\[]u8
        \\  "off/off/auto"
    ).expectEqual(text);
}

test "P22G patterns are not consulted in on or off" {
    const model: gate.Model = .{ .id = "claude" };
    try std.testing.expect(try gate.blocks(.{ .mode = .on, .patterns = .custom }, model));
    try std.testing.expect(!try gate.blocks(.{ .mode = .off, .patterns = .custom }, model));
    try std.testing.expectError(error.UnsupportedApplyPatchPatterns, gate.blocks(.{ .mode = .auto, .patterns = .custom }, model));
    try std.testing.expect(!try gate.isGpt(.{ .patterns = .custom }, null));
    try std.testing.expect(try gate.isGpt(.{ .patterns = .custom }, .{ .api = "openai-codex-responses" }));
    const names = try gate.desired(a, .{ .mode = .on, .patterns = .custom }, model, &.{"read"});
    defer if (names) |items| a.free(items);
    const text = try std.json.Stringify.valueAlloc(a, names, .{});
    defer a.free(text);
    try oh.snap(@src(),
        \\[]u8
        \\  "["read","apply_patch","edit","write"]"
    ).expectEqual(text);
}

test "P22G input limits reject before allocation or matching" {
    const name = try a.alloc(u8, gate.max_name_bytes + 1);
    defer a.free(name);
    @memset(name, 'x');
    try std.testing.expectError(error.InputLimit, gate.isGpt(.{}, .{ .id = name }));
    try std.testing.expectError(error.InputLimit, gate.desired(a, .{}, null, &.{name}));
    const many = try a.alloc([]const u8, gate.max_tools + 1);
    defer a.free(many);
    @memset(many, "read");
    try std.testing.expectError(error.InputLimit, gate.desired(a, .{}, null, many));
    try std.testing.expectError(error.InvalidUtf8, gate.desired(a, .{}, null, &.{"\xFF"}));
    try std.testing.expectError(error.InvalidUtf8, gate.isGpt(.{}, .{ .id = "gpt\xFF" }));
}

fn ownedCase(alloc: std.mem.Allocator) !void {
    var cache: gate.Cache = .{};
    const cfg = cache.load(alloc, .{ .bytes = "{\"mode\":\"auto\",\"gptIdPatterns\":[],\"ignored\":{\"nested\":[1,2,3]}}" }) catch |err| {
        try std.testing.expect(cache.config == null);
        return err;
    };
    cache.reset();
    const replaced = cache.load(alloc, .{ .bytes = "{\"mode\":\"off\",\"ignored\":\"\xFF\"}" }) catch |err| {
        try std.testing.expect(cache.config == null);
        return err;
    };
    try std.testing.expectEqual(gate.Mode.off, replaced.mode);
    const next = try gate.desired(alloc, cfg, .{ .id = "GPT-5" }, &.{ "read", "read", "edit", "write", "apply_patch", "apply_patch", "alien" });
    defer if (next) |items| alloc.free(items);
    const noop = try gate.desired(alloc, cfg, .{ .id = "GPT-5" }, next orelse return error.TestUnexpectedResult);
    defer if (noop) |items| alloc.free(items);
    try std.testing.expect(noop == null);
    const empty = try gate.desired(alloc, .{ .mode = .off }, null, &.{});
    defer if (empty) |items| alloc.free(items);
    const json = try def.json(alloc);
    defer alloc.free(json);
    try std.testing.expect(json.len > 3000);
}

test "P22G owned paths survive every allocation failure" {
    try std.testing.checkAllAllocationFailures(a, ownedCase, .{});
}

const PropertyArgs = struct { seed: u64 };
fn configProperty(args: PropertyArgs) bool {
    configPropertyCheck(args) catch return false; // A property failure, never a product fallback.
    return true;
}
fn configPropertyCheck(args: PropertyArgs) !void {
    const input = try pbt.Mut.crapOrMutateAlloc(a, "{\"mode\":\"auto\",\"gptIdPatterns\":[]}", args.seed, 256);
    defer a.free(input);
    const cfg = try gate.parse(a, input);
    if (cfg.patterns == .custom) {
        try std.testing.expectError(error.UnsupportedApplyPatchPatterns, gate.requireSupported(cfg));
        return;
    }
    const current: []const []const u8 = &.{ "alien", "read", "read", "write", "write", "apply_patch" };
    const result = try gate.desired(a, cfg, .{ .id = "gpt-5" }, current);
    defer if (result) |items| a.free(items);
    const stable = try gate.desired(a, cfg, .{ .id = "gpt-5" }, result orelse current);
    defer if (stable) |items| a.free(items);
    try std.testing.expect(stable == null);
    if (result) |items| {
        try std.testing.expect(items.len >= 3);
        try std.testing.expectEqualStrings("alien", items[0]);
        try std.testing.expectEqualStrings("read", items[1]);
        try std.testing.expectEqualStrings("read", items[2]);
    }
}

test "P22G crap and mutate config plus desired idempotence" {
    try pbt.run(configProperty, .{ .seed = 0x5022, .iterations = 64 });
}
