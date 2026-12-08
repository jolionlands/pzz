//! Read fallback is selected before authority and never again in the handler.
const std = @import("std");
const iog = @import("iog");
const oh = @import("ohsnap"){};
const tools = @import("tools.zig");
const loop = @import("loop.zig");
const guard = @import("tools/path_guard.zig");
const A = std.mem.Allocator;

const Fixture = struct {
    tool_auth: loop.ToolAuth = .{ .vt = &loop.ToolAuth.Bind(@This(), check).vt },
    dispatch: tools.Dispatch = .{ .vt = &tools.Dispatch.Bind(@This(), run).vt },
    mode_sink: loop.ModeSink = .{ .vt = &loop.ModeSink.Bind(@This(), push).vt },
    alloc: A,
    shown: []const u8,
    physical: []const u8,
    late: ?[]const u8 = null,
    remove_physical: bool = false,
    pi: bool = true,
    auth_physical: bool = false,
    dispatch_physical: bool = false,
    diagnostic_spelling: bool = false,

    fn check(self: *@This(), _: []const u8, _: []const u8, _: tools.Kind, _: []const u8, args: tools.Call.Args) !void {
        self.auth_physical = std.mem.eql(u8, args.read.path, self.physical);
        if (self.remove_physical) try iog.cwd().deleteFile(iog.get(), self.physical);
        if (self.late) |path| try iog.cwd().writeFile(iog.get(), .{ .sub_path = path, .data = "late" });
    }
    fn run(self: *@This(), call: tools.Call, sink: *tools.Sink) !tools.Result {
        self.dispatch_physical = if (call.read_target) |target|
            std.mem.endsWith(u8, target.abs, self.physical) and std.mem.eql(u8, call.args.read.path, self.shown)
        else
            !self.pi and std.mem.eql(u8, call.args.read.path, self.physical);
        self.diagnostic_spelling = if (call.args.read.pi) |p|
            self.pi and std.mem.eql(u8, p.shown, self.shown) and std.mem.endsWith(u8, p.abs, self.shown)
        else
            !self.pi;
        return tools.read.Handler.init(.{ .alloc = self.alloc, .max_bytes = 4096 }).run(call, sink);
    }
    fn push(_: *@This(), _: loop.ModeEv) !void {}

    fn execute(self: *@This(), cwd: []const u8) !@import("providers/api.zig").ToolResult {
        const entry: tools.Entry = .{
            .name = "read",
            .kind = .read,
            .spec = .{ .kind = .read, .desc = "read", .params = &.{}, .pi_args = self.pi, .out = .{ .max_bytes = 4096, .stream = false }, .timeout_ms = 2000, .destructive = false },
            .dispatch = &self.dispatch,
        };
        const args = try std.json.Stringify.valueAlloc(self.alloc, .{ .path = self.shown }, .{});
        defer self.alloc.free(args);
        return loop.runTool(.{ .alloc = self.alloc, .sid = "ttbrf", .prompt = "read", .model = "fixture", .provider = undefined, .store = undefined, .reg = tools.Registry.init(&.{entry}), .mode = &self.mode_sink, .cwd = cwd, .pi_turns = self.pi, .tool_auth = &self.tool_auth }, .{ .id = "r", .name = "read", .args = args });
    }
};

fn selectedRead(alloc: A, shown: []const u8, physical: []const u8, late: ?[]const u8, pi: bool) !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cwd_guard = try guard.CwdGuard.enter(tmp.dir);
    defer cwd_guard.deinit();
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = physical, .data = "keep" });
    const cwd = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(cwd);
    var fixture: Fixture = .{ .alloc = alloc, .shown = shown, .physical = physical, .late = late, .pi = pi };
    const result = try fixture.execute(cwd);
    defer result.deinit(alloc);
    try std.testing.expect(!result.is_err);
    try std.testing.expectEqualStrings("keep", result.output);
    try std.testing.expect(fixture.auth_physical);
    try std.testing.expect(fixture.dispatch_physical);
    try std.testing.expect(fixture.diagnostic_spelling);
}

test "ttbrf handler cannot reselect a new original after authorization" {
    if (@import("builtin").os.tag != .windows) return error.SkipZigTest;
    // Original existence still wins, even when an alias appears later.
    try selectedRead(std.testing.allocator, "it's.txt", "it's.txt", "it\u{2019}s.txt", true);
    try selectedRead(std.testing.allocator, "it's.txt", "it\u{2019}s.txt", "it's.txt", true);
}

test "ttbrf missing authorized path cannot acquire a fallback after authorization" {
    if (@import("builtin").os.tag != .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cwd_guard = try guard.CwdGuard.enter(tmp.dir);
    defer cwd_guard.deinit();
    const cwd = try iog.realpathAlloc(a, tmp.dir, ".");
    defer a.free(cwd);
    var fixture: Fixture = .{ .alloc = a, .shown = "it's.txt", .physical = "it's.txt", .late = "it\u{2019}s.txt" };
    const result = try fixture.execute(cwd);
    defer result.deinit(a);
    try std.testing.expect(result.is_err);
    try std.testing.expect(std.mem.startsWith(u8, result.output, "ENOENT: no such file or directory, access '"));
    try std.testing.expect(std.mem.endsWith(u8, result.output, "it's.txt'"));
    try std.testing.expect(fixture.auth_physical and fixture.dispatch_physical and fixture.diagnostic_spelling);
}

test "ttbrf vanished selected fallback retains original diagnostic spelling" {
    if (@import("builtin").os.tag != .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cwd_guard = try guard.CwdGuard.enter(tmp.dir);
    defer cwd_guard.deinit();
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "it\u{2019}s.txt", .data = "keep" });
    const cwd = try iog.realpathAlloc(a, tmp.dir, ".");
    defer a.free(cwd);
    var fixture: Fixture = .{ .alloc = a, .shown = "it's.txt", .physical = "it\u{2019}s.txt", .late = "it's.txt", .remove_physical = true };
    const result = try fixture.execute(cwd);
    defer result.deinit(a);
    try std.testing.expect(result.is_err);
    try std.testing.expect(std.mem.startsWith(u8, result.output, "ENOENT: no such file or directory, access '"));
    try std.testing.expect(std.mem.endsWith(u8, result.output, "it's.txt'"));
    try std.testing.expect(fixture.auth_physical and fixture.dispatch_physical and fixture.diagnostic_spelling);
}

test "ttbrf screenshot U202F is retained through authority and opening" {
    if (@import("builtin").os.tag != .windows) return error.SkipZigTest;
    try selectedRead(std.testing.allocator, "shot 9 PM.png", "shot 9 PM.png", "shot 9\u{202f}PM.png", true);
    try selectedRead(std.testing.allocator, "shot 9 PM.png", "shot 9\u{202f}PM.png", null, true);
}

test "ttbrf native read neither selects nor reselects Pi aliases" {
    if (@import("builtin").os.tag != .windows) return error.SkipZigTest;
    try selectedRead(std.testing.allocator, "it's.txt", "it's.txt", "it\u{2019}s.txt", false);
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cwd_guard = try guard.CwdGuard.enter(tmp.dir);
    defer cwd_guard.deinit();
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "it\u{2019}s.txt", .data = "secret" });
    const cwd = try iog.realpathAlloc(a, tmp.dir, ".");
    defer a.free(cwd);
    var fixture: Fixture = .{ .alloc = a, .shown = "it's.txt", .physical = "it's.txt", .pi = false };
    const result = try fixture.execute(cwd);
    defer result.deinit(a);
    try std.testing.expect(result.is_err);
    try std.testing.expectEqualStrings("tool-failed:NotFound", result.output);
    try std.testing.expect(fixture.auth_physical and fixture.dispatch_physical and fixture.diagnostic_spelling);
}

fn allocationCase(alloc: A) !void {
    // Combined candidate exercises every selection stage. Apostrophes, unlike
    // NFC/NFD alone, stay distinct on macOS's normalization-insensitive volume.
    try selectedRead(alloc, "d'\u{e9}cran AM.txt", "d\u{2019}e\u{301}cran AM.txt", null, true);
}

test "ttbrf preauthority selection allocation failures propagate without leaks" {
    if (@import("builtin").os.tag != .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    try allocationCase(a);
    var baseline = std.testing.FailingAllocator.init(a, .{ .resize_fail_index = 0 });
    try allocationCase(baseline.allocator());
    try std.testing.expect(baseline.alloc_index < 512);
    for (0..baseline.alloc_index) |index| {
        var failing = std.testing.FailingAllocator.init(a, .{ .fail_index = index, .resize_fail_index = 0 });
        try std.testing.expectError(error.OutOfMemory, allocationCase(failing.allocator()));
        try std.testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
    }
}

test "ttbrf PiPath serialized bytes retain only diagnostic strings" {
    const a = std.testing.allocator;
    const path: tools.Call.PiPath = .{ .shown = "shot PM.png", .abs = "C:/work/shot PM.png" };
    const args = [_]tools.Call.Args{
        .{ .read = .{ .path = "alias", .pi = path } },
        .{ .write = .{ .path = "alias", .content = "text", .pi = path } },
        .{ .edit = .{ .path = "alias", .edits = &.{}, .pi = path } },
    };
    const args_json = try std.json.Stringify.valueAlloc(a, args, .{ .emit_null_optional_fields = false });
    defer a.free(args_json);
    try oh.snap(@src(),
        \\[]u8
        \\  "[{"read":{"path":"alias","pi":{"shown":"shot PM.png","abs":"C:/work/shot PM.png"}}},{"write":{"path":"alias","content":"text","pi":{"shown":"shot PM.png","abs":"C:/work/shot PM.png"}}},{"edit":{"path":"alias","edits":[],"pi":{"shown":"shot PM.png","abs":"C:/work/shot PM.png"}}}]"
    ).expectEqual(args_json);
    const default_json = try std.json.Stringify.valueAlloc(a, tools.Call.PiPath{ .shown = path.shown, .abs = path.abs }, .{});
    defer a.free(default_json);
    const json = try std.json.Stringify.valueAlloc(a, path, .{});
    defer a.free(json);
    try std.testing.expectEqualStrings(default_json, json);
    try oh.snap(@src(),
        \\[]u8
        \\  "{"shown":"shot PM.png","abs":"C:/work/shot PM.png"}"
    ).expectEqual(json);
    for ([_]bool{ false, true }) |projected| {
        const call: tools.Call = .{ .id = "r", .kind = .read, .args = .{ .read = .{ .path = "shot PM.png", .pi = path } }, .read_target = .{ .abs = "C:/work/shot\u{202f}PM.png", .authority = "shot\u{202f}PM.png" }, .src = .model, .at_ms = 0, .pi_args = if (projected) .null else null };
        const call_json = try std.json.Stringify.valueAlloc(a, call, .{});
        defer a.free(call_json);
        try oh.snap(@src(),
            \\[]u8
            \\  "{"id":"r","kind":"read","args":{"read":{"path":"shot PM.png","offset":null,"limit":null,"pi":{"shown":"shot PM.png","abs":"C:/work/shot PM.png"}}},"src":"model","at_ms":0,"cancel":null,"context":null}"
        ).expectEqual(call_json);
        const event: tools.Event = .{ .start = .{ .call = call, .at_ms = 0 } };
        const event_json = try std.json.Stringify.valueAlloc(a, event, .{});
        defer a.free(event_json);
        try oh.snap(@src(),
            \\[]u8
            \\  "{"start":{"call":{"id":"r","kind":"read","args":{"read":{"path":"shot PM.png","offset":null,"limit":null,"pi":{"shown":"shot PM.png","abs":"C:/work/shot PM.png"}}},"src":"model","at_ms":0,"cancel":null,"context":null},"at_ms":0}}"
        ).expectEqual(event_json);
        const mode_json = try std.json.Stringify.valueAlloc(a, @as(loop.ModeEv, .{ .tool = event }), .{});
        defer a.free(mode_json);
        try oh.snap(@src(),
            \\[]u8
            \\  "{"tool":{"start":{"call":{"id":"r","kind":"read","args":{"read":{"path":"shot PM.png","offset":null,"limit":null,"pi":{"shown":"shot PM.png","abs":"C:/work/shot PM.png"}}},"src":"model","at_ms":0,"cancel":null,"context":null},"at_ms":0}}}"
        ).expectEqual(mode_json);
    }
}
