//! Public-API regressions for export ownership, lossless values and context budgets.
const std = @import("std");
const pi = @import("pi_format.zig");
const interop = @import("pi_interop.zig");
const schema = @import("schema.zig");
const api = @import("../providers/api.zig");
const depth = @import("json_depth.zig");
const oh = @import("ohsnap"){};
const a = std.testing.allocator;
const options: interop.ExportOptions = .{ .session_id = "s", .cwd = "synthetic", .timestamp = "2026-10-26T00:00:00.000Z", .api = "api", .provider = "provider", .model = "model" };

fn exportLifetime(alloc: std.mem.Allocator) !void {
    // Free the source arena, but keep its backing bytes allocated so poison is
    // deterministic, not a use-after-free in the regression itself.
    var backing: [65536]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&backing);
    var source = std.heap.ArenaAllocator.init(fixed.allocator());
    var alive = true;
    defer if (alive) source.deinit();
    const ar = source.allocator();
    var deep: [2 * (depth.argument_depth + 1)]u8 = undefined;
    @memset(deep[0 .. depth.argument_depth + 1], '[');
    @memset(deep[depth.argument_depth + 1 ..], ']');
    const input = [_]schema.Event{
        .{ .name = "name" },
        .{ .data = .{ .prompt = .{ .text = "question", .images = &.{.{ .mime_type = "image/png", .data = "AAAA" }} } } },
        .{ .data = .{ .text = .{ .text = "answer" } } },
        .{ .data = .{ .thinking = .{ .text = "thought" } } },
        .{ .data = .{ .tool_call = .{ .id = "valid", .name = "read", .args = "{\"value\":\"argument\"}" } } },
        .{ .data = .{ .tool_call = .{ .id = "deep", .name = "read", .args = &deep } } },
        .{ .data = .{ .tool_call = .{ .id = "call", .name = "read", .args = "{invalid}" } } },
        .{ .data = .{ .tool_result = .{ .id = "call", .output = "result", .images = &.{.{ .mime_type = "image/png", .data = "BBBB" }}, .details_json = "{\"detail\":\"value\"}" } } },
        .{ .data = .{ .err = .{ .text = "failure" } } },
        .{ .custom = &.{.{ .custom_type = "plugin", .data_json = "{\"data\":\"value\"}" }} },
    };
    const events = try ar.alloc(schema.Event, input.len);
    for (input, events) |event, *dst| dst.* = try event.dupe(ar);
    var opts = options;
    opts.session_id = try ar.dupe(u8, options.session_id);
    opts.cwd = try ar.dupe(u8, options.cwd);
    opts.timestamp = try ar.dupe(u8, options.timestamp);
    opts.api = try ar.dupe(u8, options.api);
    opts.provider = try ar.dupe(u8, options.provider);
    opts.model = try ar.dupe(u8, options.model);
    opts.parent_session = try ar.dupe(u8, "parent.jsonl");
    var doc = try interop.exportSession(alloc, events, opts);
    defer doc.deinit();
    const before = try pi.writeSessionAlloc(alloc, &doc);
    defer alloc.free(before);
    interop.freeEvents(ar, events);
    source.deinit();
    alive = false;
    @memset(&backing, '!');
    const after = try pi.writeSessionAlloc(alloc, &doc);
    defer alloc.free(after);
    // Differential lifetime control: every exported field, not just text.
    try std.testing.expectEqualStrings(before, after);
    var loaded = try pi.parseSession(alloc, after);
    defer loaded.deinit();
    try oh.snap(@src(),
        \\[]const u8
        \\  "provider"
    ).expectEqual(loaded.entries.items[2].messageObject().?.get("provider").?.string);
}

/// Allocation-failure sweeps run over a resize-declining backing: whether an
/// in-place resize/remap succeeds depends on heap layout (notably on Windows),
/// which made std's checker nondeterministic. A plain leak-checked success run
/// keeps the in-place resize path exercised too.
fn sweepDeclining(comptime scenario: anytype) !void {
    var backing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .resize_fail_index = 0 });
    try std.testing.checkAllAllocationFailures(backing.allocator(), scenario, .{});
    try scenario(std.testing.allocator);
}

test "B1 public export owns event and option slices after source teardown" {
    try exportLifetime(a);
}

test "B1 public export ownership rolls back every failed allocation" {
    try sweepDeclining(exportLifetime);
}

test "B3 public argument export import preserves valid lone UTF16 JSON values" {
    const args = "\"\\ud800\"";
    const events = [_]schema.Event{.{ .data = .{ .tool_call = .{ .id = "c", .name = "read", .args = args } } }};
    var doc = try interop.exportSession(a, &events, options);
    defer doc.deinit();
    const block = doc.entries.items[0].messageObject().?.get("content").?.array.items[0].object;
    try std.testing.expectEqualStrings("\xed\xa0\x80", block.get("arguments").?.string);
    try std.testing.expect(!block.contains("pz.rawArguments"));
    const replay = try interop.importEventsOpts(a, &doc, .{ .pi_carriers = true });
    defer interop.freeEvents(a, replay);
    try std.testing.expectEqualStrings(args, replay[0].data.tool_call.args);
}

const lossless = "{\"high\":\"\\ud800\",\"low\":\"\\udfff\",\"n\":1e-300,\"big\":123456789012345678901234567890}";
// Re-export of the rich assistant carrier is the existing deliberate JS
// JSON.stringify boundary. Raw document/custom/details lexemes stay lossless;
// a live binary64 tool argument has this intentional numeric projection.
const live_projection = "{\"high\":\"\\ud800\",\"low\":\"\\udfff\",\"n\":1e-300,\"big\":1.2345678901234568e+29}";
const raw = "{\"type\":\"session\",\"version\":3,\"id\":\"s\",\"timestamp\":\"\",\"cwd\":\"synthetic\"}\n" ++
    "{\"type\":\"custom\",\"id\":\"a\",\"parentId\":null,\"customType\":\"plugin\",\"data\":" ++ lossless ++ "}\n" ++
    "{\"type\":\"custom_message\",\"id\":\"b\",\"parentId\":\"a\",\"customType\":\"pi-plan-complete\",\"content\":" ++ lossless ++ ",\"display\":false}\n" ++
    "{\"type\":\"message\",\"id\":\"c\",\"parentId\":\"b\",\"message\":{\"role\":\"assistant\",\"content\":[{\"type\":\"toolCall\",\"id\":\"call\",\"name\":\"read\",\"arguments\":" ++ lossless ++ "}]}}\n" ++
    "{\"type\":\"message\",\"id\":\"d\",\"parentId\":\"c\",\"message\":{\"role\":\"toolResult\",\"toolCallId\":\"call\",\"content\":[],\"details\":" ++ lossless ++ "}}\n";

fn losslessRoundtrip(alloc: std.mem.Allocator) !void {
    var doc = try pi.parseSession(alloc, raw);
    defer doc.deinit();
    const replay = try interop.importEventsOpts(alloc, &doc, .{ .pi_carriers = true });
    defer interop.freeEvents(alloc, replay);
    var fields: usize = 0;
    for (replay) |event| {
        for (event.custom orelse &.{}) |custom| {
            try std.testing.expectEqualStrings(lossless, custom.data_json);
            fields += 1;
        }
        switch (event.data) {
            .tool_call => |call| {
                try std.testing.expectEqualStrings(lossless, call.args);
                fields += 1;
            },
            .tool_result => |result| {
                try std.testing.expectEqualStrings(lossless, result.details_json.?);
                fields += 1;
            },
            else => {},
        }
    }
    try std.testing.expectEqual(@as(usize, 4), fields);
    var exported = try interop.exportSession(alloc, replay, options);
    defer exported.deinit();
    const saved = try pi.writeSessionAlloc(alloc, &exported);
    defer alloc.free(saved);
    var loaded = try pi.parseSession(alloc, saved);
    defer loaded.deinit();
    const again = try interop.importEventsOpts(alloc, &loaded, .{ .pi_carriers = true });
    defer interop.freeEvents(alloc, again);
    var checked: usize = 0;
    for (again) |event| {
        for (event.custom orelse &.{}) |custom| {
            try std.testing.expectEqualStrings(lossless, custom.data_json);
            checked += 1;
        }
        switch (event.data) {
            .tool_call => |call| {
                try std.testing.expectEqualStrings(live_projection, call.args);
                checked += 1;
            },
            .tool_result => |result| {
                try std.testing.expectEqualStrings(lossless, result.details_json.?);
                checked += 1;
            },
            else => {},
        }
    }
    try std.testing.expectEqual(fields, checked);
}

test "B3 public ordinary custom arguments and details roundtrip losslessly" {
    try losslessRoundtrip(a);
}

test "B3 public lossless import export rolls back every failed allocation" {
    try sweepDeclining(losslessRoundtrip);
}

test "H0c interop public selected context shares one preflight budget" {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const ar = arena.allocator();
    // 1 MiB actual scalar, four shared references: ~24 MiB escaped per entry.
    // Eleven references exceed 256 MiB with only 1 MiB of backing text. No
    // oversized output is allocated; validation must refuse before projection.
    const text = try ar.alloc(u8, 1024 * 1024);
    @memset(text, 0);
    var children: std.json.Array = .init(ar);
    for (0..4) |_| try children.append(.{ .string = text });
    var object = try pi.newObjectMap(ar);
    try object.put(ar, "type", .{ .string = "opaque" });
    try object.put(ar, "payload", .{ .array = children });
    _ = try depth.valueSize(.{ .object = object }, 0, depth.max_bytes); // each entry alone is valid
    var entries: [11]pi.Entry = undefined;
    for (&entries) |*entry| entry.* = .{ .kind = .unknown, .obj = object };
    var failing = std.testing.FailingAllocator.init(a, .{ .fail_index = 0 });
    try std.testing.expectError(error.SessionTooLarge, interop.importContextOpts(failing.allocator(), &entries, .{ .pi_carriers = true }));
    try std.testing.expect(!failing.has_induced_failure);
}

fn numberDocument(alloc: std.mem.Allocator, message: []const u8) !pi.Session {
    const bytes = try std.fmt.allocPrint(alloc,
        "{{\"type\":\"session\",\"version\":3,\"id\":\"n\",\"timestamp\":\"\",\"cwd\":\"synthetic\"}}\n" ++
            "{{\"type\":\"message\",\"id\":\"a\",\"parentId\":null,\"message\":{s}}}\n",
        .{message},
    );
    defer alloc.free(bytes);
    return pi.parseSession(alloc, bytes);
}

// Copied from actual Pi convertToLlm output in the committed
// tools/thinking_history_oracle/interop-numbers-reference.json (17 bash rows).
test "typed Pi numbers bash exits follow installed Pi numeric zero comparison" {
    const Case = struct { lexeme: ?[]const u8, failed: bool };
    const cases = [_]Case{
        .{ .lexeme = "0", .failed = false },
        .{ .lexeme = "-0", .failed = false },
        .{ .lexeme = "0.0", .failed = false },
        .{ .lexeme = "-0.0", .failed = false },
        .{ .lexeme = "0e0", .failed = false },
        .{ .lexeme = "1", .failed = true },
        .{ .lexeme = "1.0", .failed = true },
        .{ .lexeme = "1e0", .failed = true },
        .{ .lexeme = "1.2e1", .failed = true },
        .{ .lexeme = "1.5", .failed = true },
        .{ .lexeme = "1e300", .failed = true },
        .{ .lexeme = "-1e300", .failed = true },
        .{ .lexeme = "1e309", .failed = true },
        .{ .lexeme = "5e-324", .failed = true },
        .{ .lexeme = "1e-9999", .failed = false },
        .{ .lexeme = "null", .failed = false },
        .{ .lexeme = null, .failed = false },
    };
    for (cases) |case| {
        const suffix = if (case.lexeme) |lexeme| try std.fmt.allocPrint(a, ",\"exitCode\":{s}", .{lexeme}) else try a.dupe(u8, "");
        defer a.free(suffix);
        const message = try std.fmt.allocPrint(a, "{{\"role\":\"bashExecution\",\"command\":\"synthetic\",\"output\":\"fixture\"{s}}}", .{suffix});
        defer a.free(message);
        var doc = try numberDocument(a, message);
        defer doc.deinit();
        const before = try pi.writeSessionAlloc(a, &doc);
        defer a.free(before);
        const replay = try interop.importEventsOpts(a, &doc, .{ .pi_carriers = true });
        defer interop.freeEvents(a, replay);
        try std.testing.expectEqual(@as(usize, 1), replay.len);
        try std.testing.expect(replay[0].data == .tool_result);
        try std.testing.expectEqual(case.failed, replay[0].data.tool_result.is_err);
        const after = try pi.writeSessionAlloc(a, &doc);
        defer a.free(after);
        try std.testing.expectEqualStrings(before, after);
    }
}

const typed_usage_message = "{\"role\":\"assistant\",\"content\":[{\"type\":\"text\",\"text\":\"answer\"}],\"stopReason\":\"stop\",\"usage\":{\"input\":12.0,\"output\":1.2e1,\"totalTokens\":1.7e1,\"cacheRead\":2e0,\"cacheWrite\":3.0}}";

fn typedUsage(alloc: std.mem.Allocator, doc: *const pi.Session) !void {
    const replay = try interop.importEventsOpts(alloc, doc, .{ .pi_carriers = true });
    defer interop.freeEvents(alloc, replay);
    try std.testing.expectEqual(@as(usize, 3), replay.len);
    try std.testing.expect(replay[1].data == .usage);
    const usage = replay[1].data.usage;
    const carrier = replay[2].pi_assistant orelse return error.TestUnexpectedResult;
    const rich_usage = carrier.usage orelse return error.TestUnexpectedResult;
    var buffer: [128]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    try writer.print("event:{d}/{d}/{d}/{d}/{d}; carrier:{d}/{d}/{d}/{d}/{d}", .{
        usage.in_tok, usage.out_tok, usage.tot_tok, usage.cache_read, usage.cache_write,
        rich_usage.in_tok, rich_usage.out_tok, rich_usage.tot_tok, rich_usage.cache_read, rich_usage.cache_write,
    });
    const summary: []const u8 = writer.buffered();
    try oh.snap(@src(),
        \\[]const u8
        \\  "event:12/12/17/2/3; carrier:12/12/17/2/3"
    ).expectEqual(summary);
    const retained = doc.entries.items[0].messageObject().?.get("usage").?.object;
    try std.testing.expectEqualStrings("12.0", retained.get("input").?.number_string);
    try std.testing.expectEqualStrings("1.2e1", retained.get("output").?.number_string);
}

test "typed Pi numbers integral decimal and exponent usage survives replay and carrier" {
    var doc = try numberDocument(a, typed_usage_message);
    defer doc.deinit();
    try typedUsage(a, &doc);
}

test "typed Pi numbers usage replay rolls back every allocation failure" {
    var doc = try numberDocument(a, typed_usage_message);
    defer doc.deinit();
    // Arena growth can resize in place depending on heap addresses. As in
    // c06_typed_consumer_test, refuse resize/remap for a deterministic exhaustive
    // allocation sweep; the ordinary-allocator test above covers normal growth.
    var baseline = std.testing.FailingAllocator.init(a, .{ .resize_fail_index = 0 });
    try typedUsage(baseline.allocator(), &doc);
    for (0..baseline.alloc_index) |index| {
        var failing = std.testing.FailingAllocator.init(a, .{ .fail_index = index, .resize_fail_index = 0 });
        try std.testing.expectError(error.OutOfMemory, typedUsage(failing.allocator(), &doc));
        try std.testing.expect(failing.has_induced_failure);
        try std.testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
    }
}

fn expectInvalidUsage(doc: *const pi.Session) !void {
    if (interop.importEventsOpts(a, doc, .{ .pi_carriers = true })) |events| {
        interop.freeEvents(a, events);
        return error.ExpectedInvalidUsage;
    } else |err| try std.testing.expectEqual(error.InvalidUsage, err);
}

test "typed Pi numbers unrepresentable usage is refused instead of zeroed" {
    // Pi retains these binary64 values. u64 carriers cannot: refuse explicitly,
    // without mutating the raw document, rather than inventing zero/truncation.
    for ([_][]const u8{ "input", "output", "totalTokens", "cacheRead", "cacheWrite" }) |field| {
        for ([_][]const u8{ "1.5", "1e300", "-1", "1e309", "18446744073709551615" }) |lexeme| {
            const message = try std.fmt.allocPrint(a, "{{\"role\":\"assistant\",\"content\":[],\"usage\":{{\"{s}\":{s}}}}}", .{ field, lexeme });
            defer a.free(message);
            var doc = try numberDocument(a, message);
            defer doc.deinit();
            const before = try pi.writeSessionAlloc(a, &doc);
            defer a.free(before);
            try expectInvalidUsage(&doc);
            const after = try pi.writeSessionAlloc(a, &doc);
            defer a.free(after);
            try std.testing.expectEqualStrings(before, after);
        }
    }
}

test "typed Pi numbers programmatic float usage and exit reads never truncate or trap" {
    // The fractional case fails RED before the old float-to-int trap is reached.
    for ([_]f64{ 1.5, 1e300, -1e300, 0x1p64, std.math.inf(f64), std.math.nan(f64) }) |number| {
        var doc = try numberDocument(a, "{\"role\":\"assistant\",\"content\":[],\"usage\":{\"input\":0}}");
        defer doc.deinit();
        const usage = doc.entries.items[0].messageObject().?.get("usage").?.object;
        usage.getPtr("input").?.* = .{ .float = number };
        try expectInvalidUsage(&doc);
    }
    for ([_]f64{ 1.0, 1.5, 1e300, -1e300, -0.0, 0.0 }) |number| {
        var doc = try numberDocument(a, "{\"role\":\"bashExecution\",\"output\":\"fixture\",\"exitCode\":0}");
        defer doc.deinit();
        const message = doc.entries.items[0].messageObject().?;
        message.getPtr("exitCode").?.* = .{ .float = number };
        const replay = try interop.importContextOpts(a, doc.entries.items, .{ .pi_carriers = true });
        defer interop.freeEvents(a, replay);
        try std.testing.expectEqual(@as(usize, 1), replay.len);
        try std.testing.expect(replay[0].data == .tool_result);
        try std.testing.expectEqual(number != 0, replay[0].data.tool_result.is_err);
    }
}

test "typed Pi numbers constructed integer usage agrees with saved binary64" {
    var buffer: [512]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    for ([_]i64{ 9007199254740993, std.math.maxInt(i64) }) |integer| {
        var doc = try numberDocument(a, "{\"role\":\"assistant\",\"content\":[],\"usage\":{\"input\":0}}");
        defer doc.deinit();
        const raw_usage = doc.entries.items[0].messageObject().?.get("usage").?.object;
        raw_usage.getPtr("input").?.* = .{ .integer = integer };
        const replay = try interop.importEventsOpts(a, &doc, .{ .pi_carriers = true });
        defer interop.freeEvents(a, replay);
        try std.testing.expect(replay[0].data == .usage);
        const carrier = replay[0].pi_assistant orelse return error.TestUnexpectedResult;
        const usage = carrier.usage orelse return error.TestUnexpectedResult;
        const bytes = try pi.writeSessionAlloc(a, &doc);
        defer a.free(bytes);
        var saved = try pi.parseSession(a, bytes);
        defer saved.deinit();
        const again = try interop.importEventsOpts(a, &saved, .{ .pi_carriers = true });
        defer interop.freeEvents(a, again);
        try std.testing.expect(again[0].data == .usage);
        const saved_carrier = again[0].pi_assistant orelse return error.TestUnexpectedResult;
        const saved_usage = saved_carrier.usage orelse return error.TestUnexpectedResult;
        try writer.print("{d}: direct={d}/{d}; saved={d}/{d}; retained={d}; ", .{
            integer, replay[0].data.usage.in_tok, usage.in_tok,
            again[0].data.usage.in_tok, saved_usage.in_tok, raw_usage.get("input").?.integer,
        });
    }
    const summary: []const u8 = writer.buffered();
    try oh.snap(@src(),
        \\[]const u8
        \\  "9007199254740993: direct=9007199254740992/9007199254740992; saved=9007199254740992/9007199254740992; retained=9007199254740993; 9223372036854775807: direct=9223372036854775808/9223372036854775808; saved=9223372036854775808/9223372036854775808; retained=9223372036854775807; "
    ).expectEqual(summary);
}

test "typed Pi numbers unsigned usage bounds replay and export without signed cast" {
    // Actual Node values, including the largest binary64 integer below 2^64.
    const Case = struct { lexeme: []const u8, count: u64 };
    for ([_]Case{
        .{ .lexeme = "9223372036854775807", .count = 9223372036854775808 },
        .{ .lexeme = "18446744073709549568", .count = 18446744073709549568 },
        .{ .lexeme = "-0", .count = 0 },
    }) |case| {
        const message = try std.fmt.allocPrint(a, "{{\"role\":\"assistant\",\"content\":[],\"usage\":{{\"input\":{s}}}}}", .{case.lexeme});
        defer a.free(message);
        var doc = try numberDocument(a, message);
        defer doc.deinit();
        const replay = try interop.importEventsOpts(a, &doc, .{ .pi_carriers = true });
        defer interop.freeEvents(a, replay);
        try std.testing.expect(replay[0].data == .usage);
        try std.testing.expectEqual(case.count, replay[0].data.usage.in_tok);
        const carrier = replay[0].pi_assistant orelse return error.TestUnexpectedResult;
        const usage = carrier.usage orelse return error.TestUnexpectedResult;
        try std.testing.expectEqual(case.count, usage.in_tok);
        // A plain event exercises export's integer construction, independently
        // from the rich carrier's intentional binary64 stringify projection.
        var exported = try interop.exportSession(a, &.{.{ .data = .{ .usage = replay[0].data.usage } }}, options);
        defer exported.deinit();
        const again = try interop.importEventsOpts(a, &exported, .{ .pi_carriers = true });
        defer interop.freeEvents(a, again);
        try std.testing.expect(again[0].data == .usage);
        try std.testing.expectEqual(case.count, again[0].data.usage.in_tok);
    }
}

fn bundleBCheckExportedCounter(alloc: std.mem.Allocator, doc: *const pi.Session, comptime field: []const u8, count: u64) !void {
    const replay = interop.importEventsOpts(alloc, doc, .{ .pi_carriers = true }) catch |err| switch (err) {
        error.InvalidUsage => return error.ExportAcceptedUnreadableUsage,
        else => return err,
    };
    defer interop.freeEvents(alloc, replay);
    var found_usage = false;
    var found_carrier = false;
    for (replay) |event| {
        if (event.data == .usage) {
            found_usage = true;
            if (@field(event.data.usage, field) != count) return error.ExportRoundedUsageCounter;
        }
        if (event.pi_assistant) |assistant| {
            found_carrier = true;
            const usage = assistant.usage orelse return error.ExportLostUsageCarrier;
            if (@field(usage, field) != count) return error.ExportRoundedUsageCounter;
        }
    }
    if (!found_usage or !found_carrier) return error.ExportLostUsageCarrier;
}

fn bundleBExportCounter(alloc: std.mem.Allocator, comptime field: []const u8, carried: bool, count: u64) !void {
    var plain: schema.Event.Usage = .{};
    @field(plain, field) = count;
    var rich: api.Usage = .{};
    @field(rich, field) = count;
    const assistant: api.PiAssistant = .{ .api = "api", .provider = "provider", .model = "model",
        .content = &.{.{ .text = "answer" }}, .stop_reason = .done, .usage = rich };
    const source: schema.Event = if (carried)
        .{ .data = .{ .noop = {} }, .pi_assistant = &assistant }
    else
        .{ .data = .{ .usage = plain } };
    // u64max rounds to 2^64 at Pi's JSON.parse boundary (actual stdout:
    // bundle-b-numbers-reference.json, u64max). Either refuse *here* or make
    // both direct and saved replay total; accepting an unreadable export fails.
    var exported = interop.exportSession(alloc, &.{source}, options) catch |err| {
        if (count == std.math.maxInt(u64) and err == error.InvalidUsage) return;
        return err;
    };
    defer exported.deinit();
    try bundleBCheckExportedCounter(alloc, &exported, field, count);
    const bytes = try pi.writeSessionAlloc(alloc, &exported);
    defer alloc.free(bytes);
    var reloaded = try pi.parseSession(alloc, bytes);
    defer reloaded.deinit();
    try bundleBCheckExportedCounter(alloc, &reloaded, field, count);
}

test "Bundle B3 plain event u64max export refuses or remains replayable in every usage counter" {
    inline for (.{ "in_tok", "out_tok", "tot_tok", "cache_read", "cache_write" }) |field| {
        // The adjacent representable binary64 value is an acceptance control.
        try bundleBExportCounter(a, field, false, 18446744073709549568);
        try bundleBExportCounter(a, field, false, std.math.maxInt(u64));
    }
}

test "Bundle B3 rich carrier u64max export refuses or remains replayable in every usage counter" {
    inline for (.{ "in_tok", "out_tok", "tot_tok", "cache_read", "cache_write" }) |field| {
        try bundleBExportCounter(a, field, true, 18446744073709549568);
        try bundleBExportCounter(a, field, true, std.math.maxInt(u64));
    }
}

fn bundleBNullReplay(alloc: std.mem.Allocator, doc: *const pi.Session, selected: bool, stop: api.StopReason, empty: bool) !void {
    // Pi retains usage:null and all assistant metadata and its estimator
    // succeeds, so replay must succeed too: no InvalidUsage escape hatch.
    const replay = if (selected) try interop.importContextOpts(alloc, doc.entries.items, .{ .pi_carriers = true }) else try interop.importEventsOpts(alloc, doc, .{ .pi_carriers = true });
    defer interop.freeEvents(alloc, replay);
    var carrier: ?*const api.PiAssistant = null;
    var stops: usize = 0;
    var usage_events: usize = 0;
    var text_events: usize = 0;
    var thinking_events: usize = 0;
    var call_events: usize = 0;
    for (replay) |event| {
        if (event.pi_assistant) |snapshot| {
            if (carrier != null) return error.NullUsageDuplicatedCarrier;
            carrier = snapshot;
        }
        switch (event.data) {
            .stop => |s| {
                stops += 1;
                try std.testing.expectEqual(@intFromEnum(stop), @intFromEnum(s.reason));
            },
            .usage => usage_events += 1,
            .text => text_events += 1,
            .thinking => thinking_events += 1,
            .tool_call => call_events += 1,
            else => {},
        }
    }
    if (carrier == null or stops != 1) return error.NullUsageReturnedPartialReplay;
    const snapshot = carrier.?;
    if (snapshot.stop_reason == null or snapshot.error_message == null) return error.NullUsageReturnedPartialReplay;
    try std.testing.expectEqual(stop, snapshot.stop_reason.?);
    try std.testing.expectEqualStrings("retained diagnostic", snapshot.error_message.?);
    try std.testing.expect(snapshot.usage == null);
    try std.testing.expectEqual(@as(usize, 0), usage_events);
    try std.testing.expectEqual(@as(usize, if (empty) 0 else 1), text_events);
    try std.testing.expectEqual(@as(usize, if (empty) 0 else 1), thinking_events);
    try std.testing.expectEqual(@as(usize, if (empty) 0 else 1), call_events);
    try std.testing.expectEqual(@as(usize, if (empty) 0 else 3), snapshot.content.len);
    if (!empty) {
        try std.testing.expectEqualStrings("answer", snapshot.content[0].text);
        try std.testing.expectEqualStrings("thought", snapshot.content[1].thinking.text);
        try std.testing.expectEqualStrings("reasoning", snapshot.content[1].thinking.signature.?);
        try std.testing.expectEqualStrings("{\"path\":\"safe\"}", snapshot.content[2].tool_call.call.args);
    }
}

test "Bundle B5 usage null never silently returns partial completed failed or aborted replay" {
    // Observed installed Pi context, convertToLlm and wire results are recorded
    // in bundle-b-numbers-reference.json, nullUsage (all four stop reasons).
    const Case = struct { name: []const u8, stop: api.StopReason };
    for ([_]Case{
        .{ .name = "stop", .stop = .done }, .{ .name = "length", .stop = .max_out },
        .{ .name = "error", .stop = .err }, .{ .name = "aborted", .stop = .canceled },
    }) |case| {
        for ([_]bool{ false, true }) |empty| {
            const content = if (empty) "[]" else
                "[{\"type\":\"text\",\"text\":\"answer\"},{\"type\":\"thinking\",\"thinking\":\"thought\",\"thinkingSignature\":\"reasoning\"},{\"type\":\"toolCall\",\"id\":\"c\",\"name\":\"read\",\"arguments\":{\"path\":\"safe\"}}]";
            const message = try std.fmt.allocPrint(a,
                "{{\"role\":\"assistant\",\"api\":\"openai-completions\",\"provider\":\"fixture\",\"model\":\"fixture\",\"content\":{s},\"usage\":null,\"stopReason\":\"{s}\",\"errorMessage\":\"retained diagnostic\"}}",
                .{ content, case.name });
            defer a.free(message);
            var doc = try numberDocument(a, message);
            defer doc.deinit();
            const before = try pi.writeSessionAlloc(a, &doc);
            defer a.free(before);
            try bundleBNullReplay(a, &doc, false, case.stop, empty);
            try bundleBNullReplay(a, &doc, true, case.stop, empty);
            const after = try pi.writeSessionAlloc(a, &doc);
            defer a.free(after);
            try std.testing.expectEqualStrings(before, after);
        }
    }
}

// Native replay must stay byte-for-byte the pre-carrier projection: no private
// carrier, no synthetic noop, lenient usage. Carriers are a Pi-profile feature.
const native_doc =
    "{\"type\":\"session\",\"version\":3,\"id\":\"s\",\"timestamp\":\"\",\"cwd\":\"synthetic\"}\n" ++
    "{\"type\":\"message\",\"id\":\"u\",\"parentId\":null,\"message\":{\"role\":\"user\",\"content\":\"hi\"}}\n" ++
    "{\"type\":\"message\",\"id\":\"t\",\"parentId\":\"u\",\"message\":{\"role\":\"assistant\",\"api\":\"openai-completions\",\"provider\":\"p\",\"model\":\"m\",\"content\":[{\"type\":\"thinking\",\"thinking\":\"only thought\",\"thinkingSignature\":\"sig\"}]}}\n" ++
    "{\"type\":\"message\",\"id\":\"e\",\"parentId\":\"t\",\"message\":{\"role\":\"assistant\",\"api\":\"openai-completions\",\"provider\":\"p\",\"model\":\"m\",\"content\":[]}}\n" ++
    "{\"type\":\"message\",\"id\":\"x\",\"parentId\":\"e\",\"message\":{\"role\":\"assistant\",\"api\":\"openai-completions\",\"provider\":\"p\",\"model\":\"m\",\"content\":[{\"type\":\"text\",\"text\":\"answer\"}],\"usage\":{\"input\":-1,\"output\":3},\"stopReason\":\"stop\"}}\n";

fn eventSequence(alloc: std.mem.Allocator, events: []const schema.Event) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    for (events) |event| {
        try out.writer.print("{s}{s}", .{ @tagName(event.data), if (event.pi_assistant != null) "*" else "" });
        if (event.data == .usage) try out.writer.print("({d}/{d})", .{ event.data.usage.in_tok, event.data.usage.out_tok });
        try out.writer.writeByte(';');
    }
    return out.toOwnedSlice();
}

test "pi_interop native import keeps the pre-carrier event sequence and accepts lenient usage" {
    var doc = try pi.parseSession(a, native_doc);
    defer doc.deinit();
    const events = try interop.importEvents(a, &doc);
    defer interop.freeEvents(a, events);
    const seq = try eventSequence(a, events);
    defer a.free(seq);
    try (oh).snap(@src(),
        \\[]u8
        \\  "prompt;thinking;text;usage(0/3);stop;"
    ).expectEqual(seq);
    for (events) |event| {
        try std.testing.expect(event.pi_assistant == null);
        try std.testing.expect(event.pi_owner == null);
    }
}

test "pi_interop Pi-profile import attaches carriers and strict usage still applies" {
    var doc = try pi.parseSession(a, native_doc);
    defer doc.deinit();
    // The same session is rejected by strict Pi usage parsing, never by native.
    try std.testing.expectError(error.InvalidUsage, interop.importEventsOpts(a, &doc, .{ .pi_carriers = true }));
    var ok = try pi.parseSession(a, native_doc[0 .. std.mem.lastIndexOf(u8, native_doc[0 .. native_doc.len - 1], "\n").? + 1]);
    defer ok.deinit();
    const events = try interop.importEventsOpts(a, &ok, .{ .pi_carriers = true });
    defer interop.freeEvents(a, events);
    const seq = try eventSequence(a, events);
    defer a.free(seq);
    try (oh).snap(@src(),
        \\[]u8
        \\  "prompt;thinking*;noop*;"
    ).expectEqual(seq);
}
