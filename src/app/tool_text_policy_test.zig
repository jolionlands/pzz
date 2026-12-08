//! Signed runtime policy + shipping Pi parser/loop/dispatch regression.
const std = @import("std");
const iog = @import("iog");
const core = @import("../core.zig");
const guard = @import("../core/tools/path_guard.zig");
const A = std.mem.Allocator;
const Stage = enum { auth, dispatch };
const Spelling = enum { direct, high, low, plain, nul, nfd_direct, nfc, curly_direct, straight };
const Case = struct { kind: core.tools.Kind, stage: Stage = .auth, spelling: Spelling = .high, plan: bool = false, deny: bool = true, pi: bool = true, long: bool = false, policy_alloc: ?A = null };
const physical = "x\xef\xbf\xbd.txt";
fn rawPath(s: Spelling) []const u8 {
    return switch (s) {
        .direct => physical,
        .high => "x\xed\xa0\x80.txt",
        .low => "x\xed\xb0\x80.txt",
        .plain => "ordinary.txt",
        .nul => "x\x00.txt",
        .nfd_direct => "cafe\u{301}.txt",
        .nfc => "caf\u{e9}.txt",
        .curly_direct => "it\u{2019}s.txt",
        .straight => "it's.txt",
    };
}
fn jsonPath(s: Spelling) []const u8 {
    return switch (s) {
        .direct => "\"x\xef\xbf\xbd.txt\"",
        .high => "\"x\\ud800.txt\"",
        .low => "\"x\\udc00.txt\"",
        .plain => "\"ordinary.txt\"",
        .nul => "\"x\\u0000.txt\"",
        .nfd_direct => "\"cafe\\u0301.txt\"",
        .nfc => "\"caf\\u00e9.txt\"",
        .curly_direct => "\"it\\u2019s.txt\"",
        .straight => "\"it's.txt\"",
    };
}
fn pathOf(args: core.tools.Call.Args) error{InvalidTestKind}!struct { path: []const u8, pi: ?core.tools.Call.PiPath } {
    return switch (args) {
        .read => |a| .{ .path = a.path, .pi = a.pi },
        .write => |a| .{ .path = a.path, .pi = a.pi },
        .edit => |a| .{ .path = a.path, .pi = a.pi },
        else => return error.InvalidTestKind,
    };
}
const Capture = struct {
    expected: []const u8,
    shown: []const u8,
    raw_leaf: []const u8,
    pi: bool,
    calls: usize = 0,
    physical_matches: bool = false,
    shown_matches: bool = false,
    abs_preserves: bool = false,
    fn observe(self: *@This(), args: core.tools.Call.Args) !void {
        const p = try pathOf(args);
        self.calls += 1;
        self.physical_matches = std.mem.eql(u8, p.path, self.expected);
        self.shown_matches = if (p.pi) |v| self.pi and std.mem.eql(u8, v.shown, self.shown) else !self.pi;
        self.abs_preserves = if (p.pi) |v| self.pi and std.mem.endsWith(u8, v.abs, self.raw_leaf) else !self.pi;
    }
};
const AuthCapture = struct {
    tool_auth: core.loop.ToolAuth = .{ .vt = &core.loop.ToolAuth.Bind(@This(), check).vt },
    inner: *core.loop.ToolAuth,
    capture: Capture,
    fn check(self: *@This(), id: []const u8, name: []const u8, kind: core.tools.Kind, kind_str: []const u8, args: core.tools.Call.Args) !void {
        try self.capture.observe(args);
        try self.inner.check(id, name, kind, kind_str, args);
    }
};
const DispatchCapture = struct {
    dispatch: core.tools.Dispatch = .{ .vt = &core.tools.Dispatch.Bind(@This(), run).vt },
    inner: *core.tools.Dispatch,
    capture: Capture,
    public_path: []const u8,
    public_matches: bool = false,
    fn run(self: *@This(), call: core.tools.Call, sink: *core.tools.Sink) !core.tools.Result {
        // Security sees the selected target; events and diagnostics still see
        // the pre-fallback path. Assert both instead of conflating them.
        try self.capture.observe(call.authorityArgs());
        self.public_matches = std.mem.eql(u8, (try pathOf(call.args)).path, self.public_path);
        return self.inner.run(call, sink);
    }
};
const Quiet = struct {
    mode_sink: core.loop.ModeSink = .{ .vt = &core.loop.ModeSink.Bind(@This(), push).vt },
    fn push(_: *@This(), _: core.loop.ModeEv) !void {}
};
fn checkCapture(c: Capture) !void {
    try std.testing.expect(c.physical_matches);
    try std.testing.expect(c.shown_matches);
    try std.testing.expect(c.abs_preserves);
}
pub fn exercise(comptime api: anytype, a: A, case: Case) !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cwd_guard = try guard.CwdGuard.enter(tmp.dir);
    defer cwd_guard.deinit();
    const prefix = if (case.long) "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa/bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb/cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc/" else "";
    if (prefix.len != 0) try iog.makePath(tmp.dir, prefix);
    const physical_leaf = switch (case.spelling) {
        .plain => "ordinary.txt",
        .nfd_direct, .nfc => "cafe\u{301}.txt",
        .curly_direct, .straight => "it\u{2019}s.txt",
        else => physical,
    };
    const file = try std.fmt.allocPrint(a, "{s}{s}", .{ prefix, physical_leaf });
    defer a.free(file);
    const shown = try std.fmt.allocPrint(a, "{s}{s}", .{ prefix, rawPath(case.spelling) });
    defer a.free(shown);
    if (case.long) try std.testing.expect(file.len > 256);
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = file, .data = "keep" });
    try api.writePolicy(tmp.dir, .{ .rules = &.{ .{ .pattern = file, .effect = if (case.deny) .deny else .allow }, .{ .pattern = "*", .effect = .allow } } });
    var pol = try api.load(case.policy_alloc orelse a, null);
    defer api.deinit(&pol);
    try std.testing.expect(pol.resolved.has_files);
    const cwd = try iog.realpathAlloc(a, tmp.dir, ".");
    defer a.free(cwd);
    var rt = core.tools.builtin.Runtime.init(.{ .alloc = a, .pi = if (case.pi) .{ .order = &.{ "read", "write", "edit" } } else null });
    defer rt.deinit();
    const name = @tagName(case.kind);
    var entry = rt.registry().byName(name).?.*;
    var policy_dispatch: api.Dispatch = .{ .pol = &pol, .name = name, .inner = entry.dispatch };
    const expected = if (case.spelling == .nul) shown else file;
    const capture: Capture = .{ .expected = expected, .shown = shown, .raw_leaf = rawPath(case.spelling), .pi = case.pi };
    var dispatch: DispatchCapture = .{
        .inner = &policy_dispatch.dispatch,
        .capture = capture,
        .public_path = if (case.pi and (case.spelling == .nfc or case.spelling == .straight)) shown else expected,
    };
    entry.dispatch = &dispatch.dispatch;
    var seq: u64 = 0;
    var policy_auth: api.Auth = .{ .alloc = a, .pol = &pol, .sid = "ttbp1", .seq = &seq };
    var auth: AuthCapture = .{ .inner = &policy_auth.tool_auth, .capture = capture };
    var quiet: Quiet = .{};
    if (case.plan) try rt.plan.change(.enter, struct {
        pub fn save(_: @This(), _: []const u8, _: bool) !void {}
    }{});
    const extra = switch (case.kind) {
        .read => "",
        .write => ",\"content\":\"changed\"",
        .edit => ",\"edits\":[{\"oldText\":\"keep\",\"newText\":\"changed\"}]",
        else => return error.InvalidTestKind,
    };
    const encoded_path = jsonPath(case.spelling);
    const args = try std.fmt.allocPrint(a, "{{\"path\":\"{s}{s}\"{s}}}", .{ prefix, encoded_path[1 .. encoded_path.len - 1], extra });
    defer a.free(args);
    // Supported Pi provider transport: decode the JSON envelope into the live
    // UTF-16 carrier before the shipping loop validates and resolves it.
    var decoder = @import("../core/providers/openai_compat.zig").PiDecoder.init(a, true);
    defer decoder.deinit();
    var tool_call: core.providers.ToolCall = .{ .id = "alias", .name = name, .args = args };
    if (case.pi) {
        const outer = try std.json.Stringify.valueAlloc(a, .{ .choices = &.{.{ .delta = .{ .tool_calls = &.{.{ .index = @as(u8, 0), .id = "alias", .function = .{ .name = name, .arguments = args } }} }, .finish_reason = "tool_calls" }} }, .{});
        defer a.free(outer);
        try decoder.feedData(outer);
        try decoder.finish();
        var decoded: ?core.providers.ToolCall = null;
        while (decoder.next()) |event| if (event == .tool_call) {
            decoded = event.tool_call;
        };
        tool_call = decoded orelse return error.MissingDecodedCall;
        try std.testing.expect(tool_call.pi_args != null);
    }
    const result = try core.loop.runTool(.{ .alloc = a, .sid = "ttbp1", .prompt = "fixture", .model = "fixture", .provider = undefined, .store = undefined, .reg = core.tools.Registry.init(&.{entry}), .mode = &quiet.mode_sink, .cwd = cwd, .pi_turns = case.pi, .tool_auth = if (case.stage == .auth) &auth.tool_auth else null, .plan = &rt.plan }, tool_call);
    defer result.deinit(a);
    const bytes = try tmp.dir.readFileAlloc(iog.get(), file, a, .limited(4096));
    defer a.free(bytes);
    if (case.deny) {
        // Physical bytes and absence of disclosed content are the authority contract.
        try std.testing.expectEqualStrings("keep", bytes);
        if (!result.is_err and (case.spelling == .nfc or case.spelling == .straight)) {
            try std.testing.expectEqualStrings("keep", result.output);
            std.debug.print("TTBPF disclosed physical denied target: stage={s} Plan={} requested={s} physical={s} output={s}\n", .{ @tagName(case.stage), case.plan, shown, file, result.output });
        }
        try std.testing.expect(result.is_err);
        try std.testing.expectEqualStrings("blocked by policy", result.output);
        try std.testing.expectEqual(@as(usize, if (case.stage == .auth) 1 else 0), auth.capture.calls);
        try std.testing.expectEqual(@as(usize, if (case.stage == .auth) 0 else 1), dispatch.capture.calls);
    } else if (case.spelling == .nul) {
        try std.testing.expectEqualStrings("keep", bytes);
        try std.testing.expect(result.is_err);
        try std.testing.expect(std.mem.startsWith(u8, result.output, "The argument 'path' must be a string, Uint8Array, or URL without null bytes. Received "));
        try std.testing.expect(std.mem.indexOf(u8, result.output, "\\x00") != null);
    } else {
        try std.testing.expect(!result.is_err);
        try std.testing.expectEqualStrings(if (case.kind == .read) "keep" else "changed", bytes);
        if (case.pi and case.kind != .read) try std.testing.expect(std.mem.indexOf(u8, result.output, shown) != null);
    }
    if (auth.capture.calls != 0) try checkCapture(auth.capture);
    if (dispatch.capture.calls != 0) {
        try checkCapture(dispatch.capture);
        try std.testing.expect(dispatch.public_matches);
    }
}
pub fn deniedSuite(comptime api: anytype, a: A, kind: core.tools.Kind, plan: bool) !void {
    for ([_]Stage{ .auth, .dispatch }) |stage| for ([_]Spelling{ .direct, .high, .low }) |spelling| try exercise(api, a, .{ .kind = kind, .stage = stage, .spelling = spelling, .plan = plan });
}
pub fn allowedSuite(comptime api: anytype, a: A) !void {
    for ([_]core.tools.Kind{ .read, .write, .edit }) |kind| {
        try exercise(api, a, .{ .kind = kind, .deny = false, .spelling = .high });
        try exercise(api, a, .{ .kind = kind, .deny = false, .spelling = .plain });
        try exercise(api, a, .{ .kind = kind, .deny = false, .spelling = .plain, .pi = false });
        try exercise(api, a, .{ .kind = kind, .deny = false, .spelling = .nul });
    }
}
pub fn oom(comptime api: anytype, a: A) !void {
    const F = struct {
        fn row(gpa: A) !void {
            // Signed loading is setup, outside this owned-boundary failure sweep.
            // Its separate inherited WriteFailed -> InvalidPolicy finding is
            // retained in green-r2, not accepted as an allocation outcome here.
            try exercise(api, gpa, .{ .kind = .read, .policy_alloc = std.testing.allocator });
        }
    };
    try std.testing.checkAllAllocationFailures(a, F.row, .{});
}

pub fn longPaths(comptime api: anytype, a: A) !void {
    try exercise(api, a, .{ .kind = .read, .long = true });
    try exercise(api, a, .{ .kind = .write, .long = true, .deny = false });
}

pub fn fallbackDenied(comptime api: anytype, a: A, quote: bool, plan: bool, dispatch_only: bool) !void {
    const stage: Stage = if (dispatch_only) .dispatch else .auth;
    // The same actual signed policy must deny a direct physical request before
    // an alias request can count as a behavioral authority regression.
    try exercise(api, a, .{ .kind = .read, .stage = stage, .spelling = if (quote) .curly_direct else .nfd_direct, .plan = plan });
    try exercise(api, a, .{ .kind = .read, .stage = stage, .spelling = if (quote) .curly_direct else .nfd_direct, .plan = plan, .pi = false });
    try exercise(api, a, .{ .kind = .read, .stage = stage, .spelling = if (quote) .straight else .nfc, .plan = plan });
}
