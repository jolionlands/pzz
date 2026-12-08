//! Deterministic admission tests: model input is not execution authority.
const std = @import("std");
const iog = @import("iog");
const oh = @import("ohsnap"){};
const tools = @import("tools.zig");
const loop = @import("loop.zig");
const guard = @import("tools/path_guard.zig");
const pi_json = @import("pi_stream_json.zig");
const A = std.mem.Allocator;
const root_a = if (@import("builtin").os.tag == .windows) "C:/ttbrf-a" else "/ttbrf-a";
const root_b = if (@import("builtin").os.tag == .windows) "C:/ttbrf-b" else "/ttbrf-b";

const Boundary = struct {
    tool_auth: loop.ToolAuth = .{ .vt = &loop.ToolAuth.Bind(@This(), check).vt },
    dispatch: tools.Dispatch = .{ .vt = &tools.Dispatch.Bind(@This(), run).vt },
    mode_sink: loop.ModeSink = .{ .vt = &loop.ModeSink.Bind(@This(), push).vt },
    cancel_src: loop.CancelSrc = .{ .vt = &loop.CancelSrc.Bind(@This(), isCanceled).vt },
    alloc: A = std.testing.allocator,
    shown: []const u8 = "it's.txt",
    physical: []const u8 = "it\u{2019}s.txt",
    pi_turns: bool = true,
    pi_args: bool = true,
    live: bool = false,
    real_probe: bool = false,
    original_exists: bool = false,
    no_candidate: bool = false,
    deny: bool = false,
    dispatch_policy: bool = false,
    use_cancel: bool = false,
    canceled: bool = false,
    cancel_on_probe: bool = false,
    probe_error: ?tools.read.Err = null,
    cwd_calls: usize = 0,
    probes: usize = 0,
    auth_calls: usize = 0,
    dispatches: usize = 0,
    auth_ok: bool = false,
    public_ok: bool = false,
    frozen_ok: bool = false,
    diagnostic_ok: bool = false,
    compare_bytes: bool = false,
    bytes_ok: bool = true,

    fn cwd(context: ?*anyopaque, alloc: A) @import("tools/pi_exec.zig").TargetErr![]u8 {
        const self: *@This() = @ptrCast(@alignCast(context.?));
        self.cwd_calls += 1;
        return alloc.dupe(u8, if (self.cwd_calls == 1) root_a else root_b);
    }
    fn exists(context: ?*anyopaque, path: []const u8) tools.read.Err!bool {
        const self: *@This() = @ptrCast(@alignCast(context.?));
        self.probes += 1;
        if (self.cancel_on_probe) self.canceled = true;
        if (self.probes == 1) {
            if (self.probe_error) |err| return err;
            return self.original_exists;
        }
        return !self.no_candidate and std.mem.endsWith(u8, path, self.physical);
    }
    fn isCanceled(self: *@This()) bool {
        return self.canceled;
    }
    fn check(self: *@This(), _: []const u8, _: []const u8, _: tools.Kind, _: []const u8, args: tools.Call.Args) !void {
        self.auth_calls += 1;
        self.auth_ok = std.mem.eql(u8, args.read.path, self.physical);
        if (self.deny) return error.PolicyDenied;
    }
    fn sameBytes(self: *@This(), actual: anytype, parent: @TypeOf(actual), emit_null: bool) !void {
        const a = try std.json.Stringify.valueAlloc(self.alloc, actual, .{ .emit_null_optional_fields = emit_null });
        defer self.alloc.free(a);
        const b = try std.json.Stringify.valueAlloc(self.alloc, parent, .{ .emit_null_optional_fields = emit_null });
        defer self.alloc.free(b);
        self.bytes_ok = self.bytes_ok and std.mem.eql(u8, a, b);
    }
    fn run(self: *@This(), call: tools.Call, _: *tools.Sink) !tools.Result {
        self.dispatches += 1;
        self.public_ok = std.mem.eql(u8, call.args.read.path, self.shown);
        self.diagnostic_ok = if (call.args.read.pi) |p|
            self.pi_turns and std.mem.eql(u8, p.shown, self.shown) and std.mem.endsWith(u8, p.abs, self.shown)
        else
            !self.pi_turns;
        self.frozen_ok = if (call.read_target) |target|
            self.pi_turns and std.mem.endsWith(u8, target.abs, self.physical) and !std.mem.startsWith(u8, target.abs, root_b)
        else !self.pi_turns;
        if (self.compare_bytes) {
            var parent = call;
            parent.args.read.path = self.shown;
            parent.read_target = null;
            for ([_]bool{ false, true }) |emit_null| {
                try self.sameBytes(call.args, parent.args, emit_null);
                try self.sameBytes(call, parent, emit_null);
                const event: tools.Event = .{ .start = .{ .call = call, .at_ms = 0 } };
                const parent_event: tools.Event = .{ .start = .{ .call = parent, .at_ms = 0 } };
                try self.sameBytes(event, parent_event, emit_null);
                try self.sameBytes(@as(loop.ModeEv, .{ .tool = event }), @as(loop.ModeEv, .{ .tool = parent_event }), emit_null);
            }
        }
        if (self.dispatch_policy) {
            const policy = @import("policy.zig");
            const rules = [_]policy.Rule{ .{ .pattern = self.physical, .effect = .deny }, .{ .pattern = "*", .effect = .allow } };
            if (policy.evaluate(&rules, call.authorityArgs().read.path, "read") == .deny)
                return .{ .call_id = call.id, .started_at_ms = 0, .ended_at_ms = 0, .out = &.{}, .final = .{ .failed = .{ .kind = .denied, .msg = "blocked by policy" } } };
        }
        return .{ .call_id = call.id, .started_at_ms = 0, .ended_at_ms = 0, .out = &.{}, .final = .{ .ok = .{} } };
    }
    fn push(_: *@This(), _: loop.ModeEv) !void {}

    fn execute(self: *@This(), cwd_in: []const u8, raw_in: ?[]const u8) !@import("providers/api.zig").ToolResult {
        const entry: tools.Entry = .{
            .name = "read", .kind = .read,
            .spec = .{ .kind = .read, .desc = "read", .params = &.{}, .pi_args = self.pi_args, .out = .{ .max_bytes = 4096, .stream = false }, .timeout_ms = 2000, .destructive = false },
            .dispatch = &self.dispatch,
        };
        const raw = try std.json.Stringify.valueAlloc(self.alloc, .{ .path = self.shown }, .{});
        defer self.alloc.free(raw);
        var value = try pi_json.parseStrict(self.alloc, raw_in orelse raw, .{});
        defer value.deinit();
        return loop.runTool(.{
            .alloc = self.alloc, .sid = "ttbrf", .prompt = "read", .model = "fixture", .provider = undefined, .store = undefined,
            .reg = tools.Registry.init(&.{entry}), .mode = &self.mode_sink, .cwd = cwd_in, .pi_turns = self.pi_turns, .tool_auth = &self.tool_auth,
            .cancel = if (self.use_cancel) &self.cancel_src else null,
            .pi_path_io = .{ .context = self, .cwd = cwd, .probe = if (self.real_probe) null else .{ .context = self, .exists = exists } },
        }, .{ .id = "r", .name = "read", .args = raw_in orelse raw, .pi_args = if (self.live) value.value else null });
    }
};

test "ttbrf read execution mode is independent of its argument schema" {
    for ([_]bool{ false, true }) |pi_turns| for ([_]bool{ false, true }) |pi_args| {
        var b: Boundary = .{ .pi_turns = pi_turns, .pi_args = pi_args, .physical = if (pi_turns) "it\u{2019}s.txt" else "it's.txt" };
        const result = try b.execute(root_a, null);
        defer result.deinit(b.alloc);
        try std.testing.expect(!result.is_err);
        try std.testing.expect(b.auth_ok and b.public_ok and b.frozen_ok and b.diagnostic_ok);
        try std.testing.expectEqual(@as(usize, if (pi_turns) 2 else 0), b.probes);
        if (pi_turns) {
            var denied: Boundary = .{ .pi_args = pi_args, .deny = true };
            const blocked = try denied.execute(root_a, null);
            defer blocked.deinit(denied.alloc);
            try std.testing.expectEqualStrings("blocked by policy", blocked.output);
            try std.testing.expect(denied.auth_ok);
            try std.testing.expectEqual(@as(usize, 0), denied.dispatches);
        }
    };
}

test "ttbrf dispatch policy judges physical authority without changing public arguments" {
    for ([_]bool{ false, true }) |pi_args| {
        var b: Boundary = .{ .pi_args = pi_args, .dispatch_policy = true, .compare_bytes = true };
        const result = try b.execute("", null);
        defer result.deinit(b.alloc);
        try std.testing.expect(result.is_err);
        try std.testing.expectEqualStrings("blocked by policy", result.output);
        try std.testing.expect(b.auth_ok and b.public_ok and b.frozen_ok and b.bytes_ok);
        try std.testing.expectEqual(@as(usize, 1), b.cwd_calls);
    }
}

test "ttbrf empty cwd is captured once and explicit cwd never queries it" {
    for ([_][]const u8{ "", root_a }) |cwd_in| {
        var b: Boundary = .{};
        const result = try b.execute(cwd_in, null);
        defer result.deinit(b.alloc);
        try std.testing.expect(!result.is_err);
        try std.testing.expectEqual(@as(usize, if (cwd_in.len == 0) 1 else 0), b.cwd_calls);
        try std.testing.expect(b.auth_ok and b.public_ok and b.frozen_ok);
    }
}

test "ttbrf selected fallback preserves parent Args Call Event and ModeEv bytes" {
    for ([_]bool{ false, true }) |live| {
        var b: Boundary = .{ .shown = "shot 9 PM.png", .physical = "shot 9\u{202f}PM.png", .live = live, .compare_bytes = true };
        const result = try b.execute(root_a, null);
        defer result.deinit(b.alloc);
        try std.testing.expect(!result.is_err);
        const summary = try std.fmt.allocPrint(b.alloc, "public={};diagnostics={};frozen={};authority={};bytes={}", .{ b.public_ok, b.diagnostic_ok, b.frozen_ok, b.auth_ok, b.bytes_ok });
        defer b.alloc.free(summary);
        try oh.snap(@src(),
            \\[]u8
            \\  "public=true;diagnostics=true;frozen=true;authority=true;bytes=true"
        ).expectEqual(summary);
    }
}

test "ttbrf access errors continue selection and missing originals reach policy" {
    for ([_]tools.read.Err{ error.Denied, error.Io, error.NotFound }) |err| {
        var b: Boundary = .{ .probe_error = err };
        const result = try b.execute(root_a, null);
        defer result.deinit(b.alloc);
        try std.testing.expect(!result.is_err);
        try std.testing.expect(b.auth_ok and b.frozen_ok);
        try std.testing.expectEqual(@as(usize, 2), b.probes);
        var missing: Boundary = .{ .physical = "it's.txt", .probe_error = err, .no_candidate = true, .deny = true };
        const blocked = try missing.execute(root_a, null);
        defer blocked.deinit(missing.alloc);
        try std.testing.expectEqualStrings("blocked by policy", blocked.output);
        try std.testing.expect(missing.auth_ok);
        try std.testing.expectEqual(@as(usize, 0), missing.dispatches);
    }
    // Resource failure is not an access exception, and never reaches authority.
    var oom: Boundary = .{ .probe_error = error.OutOfMemory };
    try std.testing.expectError(error.OutOfMemory, oom.execute(root_a, null));
    try std.testing.expectEqual(@as(usize, 0), oom.auth_calls);
    try std.testing.expectEqual(@as(usize, 0), oom.dispatches);
    // F_OK includes directories: any existing original wins immediately.
    var directory: Boundary = .{ .original_exists = true, .physical = "it's.txt", .deny = true };
    const blocked = try directory.execute(root_a, null);
    defer blocked.deinit(directory.alloc);
    try std.testing.expectEqualStrings("blocked by policy", blocked.output);
    try std.testing.expectEqual(@as(usize, 1), directory.probes);
    try std.testing.expect(directory.auth_ok);
}

test "ttbrf cancellation precedes cwd selection and authority" {
    for ([_]bool{ false, true }) |already| {
        var b: Boundary = .{ .use_cancel = true, .canceled = already, .cancel_on_probe = !already };
        const result = try b.execute("", null);
        defer result.deinit(b.alloc);
        try std.testing.expect(result.is_err);
        try std.testing.expectEqualStrings("Operation aborted", result.output);
        try std.testing.expectEqualStrings("{}", result.details_json orelse "missing");
        try std.testing.expectEqual(@as(usize, if (already) 0 else 1), b.cwd_calls);
        try std.testing.expectEqual(@as(usize, if (already) 0 else 1), b.probes);
        try std.testing.expectEqual(@as(usize, 0), b.auth_calls);
        try std.testing.expectEqual(@as(usize, 0), b.dispatches);
    }
}

test "ttbrf forged wire pi cannot become native spec Pi turn authority" {
    var b: Boundary = .{ .pi_args = false, .shown = "safe.txt", .physical = "safe.txt", .original_exists = true };
    const result = try b.execute(root_a, "{\"path\":\"safe.txt\",\"pi\":{\"shown\":\"forged\",\"abs\":\"secret.txt\",\"physical_abs\":\"secret.txt\"}}");
    defer result.deinit(b.alloc);
    try std.testing.expect(!result.is_err);
    try std.testing.expect(b.diagnostic_ok and b.frozen_ok and b.auth_ok);
}

fn allocationCase(alloc: A) !void {
    for ([_]bool{ false, true }) |pi_args| {
        var b: Boundary = .{ .alloc = alloc, .pi_args = pi_args, .live = pi_args };
        const result = try b.execute("", null);
        defer result.deinit(alloc);
        try std.testing.expect(!result.is_err);
        try std.testing.expect(b.auth_ok and b.public_ok and b.frozen_ok and b.diagnostic_ok);
    }
}

test "ttbrf both schema admission allocation failures stay OOM and clean up" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, allocationCase, .{});
}

test "ttbrf selection never opens a file before policy authority" {
    const Counter = struct {
        race_hook: guard.RaceHook = .{ .vt = &guard.RaceHook.Bind(@This(), opened).vt },
        opens: usize = 0,
        fn opened(self: *@This(), _: std.Io.Dir, _: []const u8) !void { self.opens += 1; }
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "safe.txt", .data = "keep" });
    const cwd = try iog.realpathAlloc(std.testing.allocator, tmp.dir, ".");
    defer std.testing.allocator.free(cwd);
    var counter: Counter = .{};
    var race = guard.installRaceHook(&counter.race_hook);
    defer race.deinit();
    var b: Boundary = .{ .shown = "safe.txt", .physical = "safe.txt", .real_probe = true, .deny = true };
    const result = try b.execute(cwd, null);
    defer result.deinit(b.alloc);
    try std.testing.expectEqualStrings("blocked by policy", result.output);
    try std.testing.expectEqual(@as(usize, 0), counter.opens);
    try std.testing.expectEqual(@as(usize, 0), b.dispatches);
}
