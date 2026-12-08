const std = @import("std");
const lg = @import("laguna.zig");
const host = @import("../host.zig");
const errors = @import("../err.zig");
const value = @import("../value.zig");
const oh: @import("ohsnap") = .{};

test "EH16 Laguna temperature reads Number strings rather than always defaulting" {
    const a = std.testing.allocator;
    try std.testing.expectEqual(@as(f64, 0.7), try lg.temperature(a, null));
    try std.testing.expectEqual(@as(f64, 1), try lg.temperature(a, "0x1"));
    try std.testing.expectEqual(@as(f64, 0.5), try lg.temperature(a, " .5 "));
}

test "EH17 Laguna invalid temperature throws before committing a rewrite" {
    try std.testing.expectError(error.InvalidTemperature, lg.temperature(std.testing.allocator, "2.01"));
    try std.testing.expectError(error.InvalidTemperature, lg.temperature(std.testing.allocator, "true"));
}

const Mock = struct {
    temperature: ?[]const u8 = null,
    trace: []const u8 = "none",
    trace_line: []const u8 = "",
    trace_buf: [4096]u8 = undefined,
    trace_calls: usize = 0,
    failures: usize = 0,
    message: []const u8 = "",
    message_buf: [512]u8 = undefined,
    const path = "tools/ext_oracle/.sandbox/laguna-x0a/trace.jsonl";
    const failed_path = "tools/ext_oracle/.sandbox/laguna-x0a/missing-parent/trace.jsonl";
    const failed = "ENOENT: no such file or directory, open '" ++ failed_path ++ "'";
    fn get(raw: ?*anyopaque, alloc: std.mem.Allocator, key: []const u8) !?[]u8 {
        const self: *Mock = @ptrCast(@alignCast(raw.?));
        const keys = std.StaticStringMap(enum { temperature, trace }).initComptime(.{
            .{ "PI_LAGUNA_TEMPERATURE", .temperature }, .{ "PI_LAGUNA_TRACE_FILE", .trace },
        });
        const text: ?[]const u8 = switch (keys.get(key) orelse return error.UnexpectedEnvironmentKey) {
            .temperature => self.temperature,
            .trace => if (std.mem.eql(u8, self.trace, "none")) null else if (std.mem.eql(u8, self.trace, "fail")) failed_path else path,
        };
        return if (text) |owned| try alloc.dupe(u8, owned) else null;
    }
    fn append(raw: ?*anyopaque, alloc: std.mem.Allocator, _: []const u8, line: []const u8) !?[]u8 {
        const self: *Mock = @ptrCast(@alignCast(raw.?));
        self.trace_calls += 1;
        if (std.mem.eql(u8, self.trace, "fail")) return try alloc.dupe(u8, failed);
        // The append API borrows the line only for this call.
        if (line.len > self.trace_buf.len) return error.TestTraceTooLarge;
        @memcpy(self.trace_buf[0..line.len], line);
        self.trace_line = self.trace_buf[0..line.len];
        return null;
    }
    fn report(raw: ?*anyopaque, e: errors.ExtError) !void {
        const self: *Mock = @ptrCast(@alignCast(raw.?));
        self.failures += 1;
        if (e.message.len > self.message_buf.len) return error.TestDiagnosticTooLarge;
        @memcpy(self.message_buf[0..e.message.len], e.message);
        self.message = self.message_buf[0..e.message.len];
        try std.testing.expectEqualStrings("laguna-sampling.ts", e.path);
        try std.testing.expectEqualStrings("before_provider_request", e.event);
    }
    fn options(self: *Mock) host.Options {
        return .{
            .sink = .{ .ptr = self, .reportFn = report },
            .ports = .{ .env = .{ .context = self, .get_fn = get }, .trace = .{ .ptr = self, .appendFn = append } },
        };
    }
};

const reference = @embedFile("laguna_reference.json");
test "EH16 EH17 Laguna oracle replay pins 71 gate temperature merge cap and trace cases" {
    const a = std.testing.allocator;
    var hash: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(reference, &hash, .{});
    try std.testing.expectEqualStrings("d43f246727e6d348b446467211f5b05d312a5d3858a70eb927eb803ca677b361", &std.fmt.bytesToHex(hash, .lower));
    var fixture = std.heap.ArenaAllocator.init(a);
    defer fixture.deinit();
    const root = try value.parse(fixture.allocator(), reference);
    const cases = root.object.get("cases").?.array.items;
    try std.testing.expectEqual(@as(usize, 71), cases.len);
    for (cases) |case| {
        errdefer std.debug.print("Laguna oracle case: {s}\n", .{case.object.get("id").?.string});
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        const ca = arena.allocator();
        const input = case.object.get("input").?.object;
        const temp = input.get("temperature").?;
        var mock: Mock = .{ .temperature = if (temp == .null) null else temp.string, .trace = input.get("trace").?.string };
        var h = host.Host.init(a, mock.options());
        defer h.deinit();
        _ = try h.load(&.{.{ .ext = &lg.ext, .resource_path = "laguna-sampling.ts", .display_path = "laguna-sampling.ts" }});
        const original = input.get("payload").?;
        const before = try value.stringify(ca, original);
        var payload = try value.parse(ca, before);
        const model = input.get("model").?;
        try h.beforeRequest(ca, &payload, if (model == .null) null else .{ .provider = model.object.get("provider").?.string, .id = model.object.get("id").?.string });
        try oh.snap(@src(), try value.stringify(ca, case.object.get("output").?)).diff(try value.stringify(ca, payload), true);
        try oh.snap(@src(), before).diff(try value.stringify(ca, original), true);
        if (case.object.get("error")) |expected| {
            try std.testing.expectEqual(@as(usize, 1), mock.failures);
            try oh.snap(@src(), expected.string).diff(mock.message, true);
        } else try std.testing.expectEqual(@as(usize, 0), mock.failures);
        if (case.object.get("traceLine")) |expected| {
            try std.testing.expectEqual(@as(usize, 1), mock.trace_calls);
            try oh.snap(@src(), expected.string).diff(mock.trace_line, true);
        } else try std.testing.expectEqual(@as(usize, if (std.mem.eql(u8, case.object.get("id").?.string, "trace-failed")) 1 else 0), mock.trace_calls);
    }
}

fn generalTrace(a: std.mem.Allocator, payload: value.Value) !void {
    const line = try lg.traceLine(a, payload);
    defer a.free(line);
    try oh.snap(@src(), "{\"model\":\"laguna\",\"chat_template_kwargs\":{\"enable_thinking\":true},\"toolCount\":1}\n").diff(line, true);
}
test "EHIO R4 Laguna traceLine rejects non-object payloads before allocating" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const invalid = [_]value.Value{ .null, .{ .bool = true }, .{ .integer = 1 }, .{ .float = 1.5 }, .{ .number_string = "1e1000" }, .{ .string = "text" }, try value.parse(arena.allocator(), "[]") };
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    for (invalid) |payload| try std.testing.expectError(error.InvalidTracePayload, lg.traceLine(failing.allocator(), payload));
    try std.testing.expectEqual(@as(usize, 0), failing.alloc_index);
}

test "EHIO triage Laguna traceLine releases general allocator temporaries on success and OOM" {
    // Only the input is arena-backed. traceLine promises an ordinary owned
    // result and must release its temporary map with the supplied allocator.
    var input = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer input.deinit();
    const payload = try value.parse(input.allocator(), "{\"model\":\"laguna\",\"chat_template_kwargs\":{\"enable_thinking\":true},\"tools\":[{}]}");
    // Normal DebugAllocator behavior, including successful remaps, must release
    // every temporary and the returned line; no allocation-count assumption.
    var normal = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    try generalTrace(normal.allocator(), payload);
    try std.testing.expectEqual(normal.allocated_bytes, normal.freed_bytes);

    // checkAllAllocationFailures counts alloc, not resize/remap. echo's writer
    // can shrink in place or allocate/copy in toOwnedSlice; backend state may
    // change that choice between runs. Decline every optional resize/remap so
    // the sweep visits every fallback allocation index deterministically.
    var stable = std.testing.FailingAllocator.init(std.testing.allocator, .{ .resize_fail_index = 0 });
    try std.testing.checkAllAllocationFailures(stable.allocator(), generalTrace, .{payload});
    try std.testing.expectEqual(stable.allocated_bytes, stable.freed_bytes);
}

fn oomLaguna(a: std.mem.Allocator) !void {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var mock: Mock = .{ .temperature = "0x1", .trace = "ok" };
    var h = host.Host.init(a, mock.options());
    defer h.deinit();
    _ = try h.load(&.{.{ .ext = &lg.ext, .resource_path = "laguna-sampling.ts", .display_path = "laguna-sampling.ts" }});
    _ = try h.rewrite(arena.allocator(), "{\"model\":\"laguna-s-2.1-int4\",\"chat_template_kwargs\":[0,1],\"tools\":[{}]}", .{ .provider = lg.provider, .id = lg.model_id });
    try std.testing.expectEqual(@as(usize, 1), mock.trace_calls);
}

test "EH35 Laguna transform Number and trace allocation failures propagate without leaks" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, oomLaguna, .{});
}
