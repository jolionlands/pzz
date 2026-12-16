//! Session persistence regression tests.
const std = @import("std");
const writer = @import("writer.zig");
const reader = @import("reader.zig");
const compact = @import("compact.zig");
const retry_state = @import("retry_state.zig");

test "session persistence regression covers compacted replay and retry restore" {
    const OhSnap = @import("ohsnap");
    const oh = OhSnap{};
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var wr = try writer.Writer.init(std.testing.allocator, tmp.dir, .{
        .flush = .{
            .always = {},
        },
    });

    defer wr.deinit();

    try wr.append("sid-1", .{
        .at_ms = 1,
        .data = .{
            .prompt = .{ .text = "ship" },
        },
    });
    try wr.append("sid-1", .{
        .at_ms = 2,
        .data = .{
            .noop = {},
        },
    });
    try wr.append("sid-1", .{
        .at_ms = 3,
        .data = .{ .text = .{ .text = "ready" } },
    });
    try wr.append("sid-1", .{
        .at_ms = 4,
        .data = .{
            .tool_result = .{
                .id = "c1",
                .output = "ok",
                .is_err = false,
            },
        },
    });

    try retry_state.save(std.testing.allocator, tmp.dir, "sid-1", .{
        .tries_done = 2,
        .fail_count = 1,
        .next_wait_ms = 100,
        .last_err = .transient,
    });

    _ = try compact.run(std.testing.allocator, tmp.dir, "sid-1", 999);

    var rdr = try reader.ReplayReader.init(std.testing.allocator, tmp.dir, "sid-1", .{});
    defer rdr.deinit();

    const ev0 = (try rdr.next()) orelse return error.TestUnexpectedResult;
    switch (ev0.data) {
        .prompt => |prompt| try std.testing.expectEqualStrings("ship", prompt.text),
        else => return error.TestUnexpectedResult,
    }

    const noop = (try rdr.next()) orelse return error.TestUnexpectedResult;
    try std.testing.expect(noop.data == .noop);
    const answer = (try rdr.next()) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("ready", answer.data.text.text);
    const ev1 = (try rdr.next()) orelse return error.TestUnexpectedResult;
    try oh.snap(@src(),
        \\core.session.schema.Event
        \\  .version: u16 = 1
        \\  .at_ms: i64 = 4
        \\  .name: ?[]const u8
        \\    null
        \\  .parent: ?[]const u8
        \\    null
        \\  .state: ?core.session.schema.Event.State
        \\    null
        \\  .custom: ?[]const core.session.schema.Event.Custom
        \\    null
        \\  .data: core.session.schema.Event.Data
        \\    .tool_result: core.session.schema.Event.ToolResult
        \\      .id: []const u8
        \\        "c1"
        \\      .output: []const u8
        \\        "ok"
        \\      .is_err: bool = false
        \\      .images: ?[]const core.providers.api.ImagePart
        \\        null
        \\      .details_json: ?[]const u8
        \\        null
        \\      .bash: ?core.session.schema.Event.BashExecution
        \\        null
        \\  .pi_assistant: ?*const core.providers.api.PiAssistant
        \\    null
        \\  .pi_owner: ?*core.providers.api.OwnedPiAssistant
        \\    null
        \\  .pi_response_pending: bool = false
        \\  .pi_message_time: core.session.schema.Event.MessageTime
        \\    .native: void = void
        \\  .pi_entry_epoch: bool = false
        \\  .pi_assistant_end: bool = false
        \\  .steering_prompt: bool = false
        \\  .publish_existing: bool = false
    ).expectEqual(ev1);
    try std.testing.expect((try rdr.next()) == null);

    const rs = (try retry_state.load(std.testing.allocator, tmp.dir, "sid-1")) orelse {
        return error.TestUnexpectedResult;
    };
    try oh.snap(@src(),
        \\core.session.retry_state.State
        \\  .version: u16 = 1
        \\  .tries_done: u16 = 2
        \\  .fail_count: u16 = 1
        \\  .next_wait_ms: u64 = 100
        \\  .last_err: core.session.retry_state.ErrKind
        \\    .transient
    ).expectEqual(rs);
}

const depth_fixture = @import("depth_fixture.zig");
const pi = @import("pi_format.zig");
const document = @import("document.zig");
const interop = @import("pi_interop.zig");
const fork = @import("fork.zig");
const markdown = @import("export.zig");
const iog = @import("iog");

fn writeDeepCall(alloc: std.mem.Allocator, dir: std.Io.Dir, args: []const u8) !void {
    var wr = try writer.Writer.init(alloc, dir, .{});
    defer wr.deinit();
    try wr.appendBuffered("s", .{ .data = .{ .prompt = .{ .text = "inspect" } } });
    try wr.appendBuffered("s", .{ .data = .{ .tool_call = .{ .id = "tc", .name = "bash", .args = args } } });
    try wr.appendBuffered("s", .{ .data = .{ .stop = .{ .reason = .tool } } });
}

fn expectRawArguments(alloc: std.mem.Allocator, dir: std.Io.Dir, sid: []const u8, args: []const u8) !void {
    var doc = try document.load(alloc, dir, sid);
    defer doc.deinit();
    const events = try interop.importEvents(alloc, &doc);
    defer interop.freeEvents(alloc, events);
    for (events) |event| {
        if (event.data != .tool_call) continue;
        try std.testing.expect(std.mem.eql(u8, args, event.data.tool_call.args));
        return;
    }
    return error.TestUnexpectedResult;
}

test "session depth: writer reload compact fork export preserve deep argument text" {
    const alloc = std.testing.allocator;
    for (depth_fixture.levels) |levels| {
        const args = try depth_fixture.nested(alloc, levels);
        defer alloc.free(args);
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try writeDeepCall(alloc, tmp.dir, args);
        try expectRawArguments(alloc, tmp.dir, "s", args);
        _ = try compact.run(alloc, tmp.dir, "s", 1000);
        try expectRawArguments(alloc, tmp.dir, "s", args);
        try fork.copySession(alloc, tmp.dir, "s", tmp.dir, "clone");
        try expectRawArguments(alloc, tmp.dir, "clone", args);
        const output = try markdown.toMarkdown(alloc, tmp.dir, "s", null);
        defer alloc.free(output);
        const file = try iog.openFileAbsolute(output, .{});
        defer file.close(iog.get());
        const bytes = try iog.readFileAllocHandle(alloc, file, 4 * 1024 * 1024);
        defer alloc.free(bytes);
        try std.testing.expect(std.mem.indexOf(u8, bytes, args) != null);
    }
}

test "session depth: reload rejects deep disk values with source line" {
    const alloc = std.testing.allocator;
    for (depth_fixture.levels) |levels| {
        const args = try depth_fixture.nested(alloc, levels);
        defer alloc.free(args);
        const raw = try depth_fixture.disk(alloc, args);
        defer alloc.free(raw);
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try tmp.dir.writeFile(iog.get(), .{ .sub_path = "s.jsonl", .data = raw });
        try std.testing.expectError(error.SessionJsonDepthExceeded, document.load(alloc, tmp.dir, "s"));
        var diagnostic: reader.Diagnostic = .{};
        try std.testing.expectError(error.SessionJsonDepthExceeded, reader.ReplayReader.initDiagnostic(alloc, tmp.dir, "s", .{}, &diagnostic));
        try std.testing.expectEqual(@as(usize, 2), diagnostic.line);
    }
}

test "session depth: compact rejects deep disk values" {
    const alloc = std.testing.allocator;
    for (depth_fixture.levels) |levels| {
        const args = try depth_fixture.nested(alloc, levels);
        defer alloc.free(args);
        const raw = try depth_fixture.disk(alloc, args);
        defer alloc.free(raw);
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try tmp.dir.writeFile(iog.get(), .{ .sub_path = "s.jsonl", .data = raw });
        try std.testing.expectError(error.SessionJsonDepthExceeded, compact.run(alloc, tmp.dir, "s", 1000));
        try std.testing.expectError(error.SessionJsonDepthExceeded, compact.loadCheckpoint(alloc, tmp.dir, "s"));
        const after = try tmp.dir.readFileAlloc(iog.get(), "s.jsonl", alloc, .limited(1024 * 1024));
        defer alloc.free(after);
        try std.testing.expect(std.mem.eql(u8, raw, after));
    }
}

test "session depth: fork rejects deep disk values before destination creation" {
    const alloc = std.testing.allocator;
    for (depth_fixture.levels) |levels| {
        const args = try depth_fixture.nested(alloc, levels);
        defer alloc.free(args);
        const raw = try depth_fixture.disk(alloc, args);
        defer alloc.free(raw);
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try tmp.dir.writeFile(iog.get(), .{ .sub_path = "s.jsonl", .data = raw });
        try std.testing.expectError(error.SessionJsonDepthExceeded, fork.copySession(alloc, tmp.dir, "s", tmp.dir, "clone"));
        try std.testing.expectError(error.FileNotFound, tmp.dir.openFile(iog.get(), "clone.jsonl", .{}));
    }
}

test "session depth: markdown export rejects deep disk values without replacing output" {
    const alloc = std.testing.allocator;
    for (depth_fixture.levels) |levels| {
        const args = try depth_fixture.nested(alloc, levels);
        defer alloc.free(args);
        const raw = try depth_fixture.disk(alloc, args);
        defer alloc.free(raw);
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try tmp.dir.writeFile(iog.get(), .{ .sub_path = "s.jsonl", .data = raw });
        try tmp.dir.writeFile(iog.get(), .{ .sub_path = "s.md", .data = "sentinel" });
        try std.testing.expectError(error.SessionJsonDepthExceeded, markdown.toMarkdown(alloc, tmp.dir, "s", null));
        const after = try tmp.dir.readFileAlloc(iog.get(), "s.md", alloc, .limited(1024));
        defer alloc.free(after);
        try (@import("ohsnap"){}).snap(@src(),
            \\[]u8
            \\  "sentinel"
        ).expectEqual(after);
    }
}

test "session depth: projection and publication reject mutable opaque values" {
    const alloc = std.testing.allocator;
    for (depth_fixture.levels) |levels| {
        var doc = try document.init(alloc, "s");
        defer doc.deinit();
        try document.appendEvents(&doc, &.{.{ .data = .{ .text = .{ .text = "answer" } } }});
        const deep = try depth_fixture.value(doc.allocator(), levels);
        doc.entries.items[0].source_line = 7;
        try doc.entries.items[0].obj.put(doc.allocator(), "future", deep);
        // Even a field that projection ignores must not escape the shared rule.
        try std.testing.expectError(error.SessionJsonDepthExceeded, interop.importContext(alloc, doc.entries.items));
        var diagnostic: pi.Diagnostic = .{};
        try std.testing.expectError(error.SessionJsonDepthExceeded, interop.importEventsDiagnostic(alloc, &doc, &diagnostic));
        try std.testing.expectEqual(@as(usize, 7), diagnostic.line);
        try std.testing.expectError(error.SessionJsonDepthExceeded, document.appendEvents(&doc, &.{.{ .data = .{ .text = .{ .text = "later" } } }}));
        try std.testing.expectError(error.SessionJsonDepthExceeded, pi.writeSessionAlloc(alloc, &doc));
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try std.testing.expectError(error.SessionJsonDepthExceeded, document.save(alloc, tmp.dir, "s", &doc));
        try std.testing.expectError(error.FileNotFound, tmp.dir.openFile(iog.get(), "s.jsonl", .{}));
        _ = doc.entries.items[0].obj.orderedRemove("future");
        var header = try pi.newObjectMap(doc.allocator());
        try header.put(doc.allocator(), "future", deep);
        doc.header_obj = header;
        try std.testing.expectError(error.SessionJsonDepthExceeded, interop.importEventsDiagnostic(alloc, &doc, &diagnostic));
        try std.testing.expectEqual(@as(usize, 1), diagnostic.line);
        try std.testing.expectError(error.SessionJsonDepthExceeded, pi.writeSessionAlloc(alloc, &doc));
    }
}

test "session depth: opaque header and inactive entry fields are checked on disk" {
    const alloc = std.testing.allocator;
    for (depth_fixture.levels) |levels| {
        const deep = try depth_fixture.nested(alloc, levels);
        defer alloc.free(deep);
        const bad_header = try std.mem.concat(alloc, u8, &.{ depth_fixture.header[0 .. depth_fixture.header.len - 2], ",\"future\":", deep, "}\n" });
        defer alloc.free(bad_header);
        const bad_entry = try std.mem.concat(alloc, u8, &.{ depth_fixture.header, "{\"type\":\"future\",\"id\":\"a\",\"parentId\":null,\"future\":", deep, "}\n{\"type\":\"future\",\"id\":\"b\",\"parentId\":null}\n" });
        defer alloc.free(bad_entry);
        var diagnostic: pi.Diagnostic = .{};
        try std.testing.expectError(error.SessionJsonDepthExceeded, pi.parseSessionWithDiagnostic(alloc, bad_header, &diagnostic));
        try std.testing.expectEqual(@as(usize, 1), diagnostic.line);
        try std.testing.expectError(error.SessionJsonDepthExceeded, pi.parseSessionWithDiagnostic(alloc, bad_entry, &diagnostic));
        try std.testing.expectEqual(@as(usize, 2), diagnostic.line);
    }
}

test "session depth: arguments above the entry budget keep exact raw bytes" {
    const alloc = std.testing.allocator;
    const limit = @import("json_depth.zig").argument_depth;
    const nested = try depth_fixture.nested(alloc, limit + 1);
    defer alloc.free(nested);
    const args = try std.mem.concat(alloc, u8, &.{ " \n", nested, "\t " });
    defer alloc.free(args);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeDeepCall(alloc, tmp.dir, args);
    try expectRawArguments(alloc, tmp.dir, "s", args);
    var doc = try document.load(alloc, tmp.dir, "s");
    defer doc.deinit();
    for (doc.entries.items) |entry| {
        const blocks = entry.messageContent() orelse continue;
        for (blocks.items) |block| {
            const stored = block.object.get("arguments") orelse continue;
            try std.testing.expect(stored == .string);
            try std.testing.expect(std.mem.eql(u8, args, stored.string));
            return;
        }
    }
    return error.TestUnexpectedResult;
}

test "session depth: arguments exactly at the entry budget remain objects" {
    const alloc = std.testing.allocator;
    const limit = @import("json_depth.zig").argument_depth;
    const args = try depth_fixture.nested(alloc, limit);
    defer alloc.free(args);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeDeepCall(alloc, tmp.dir, args);
    var doc = try document.load(alloc, tmp.dir, "s");
    defer doc.deinit();
    for (doc.entries.items) |entry| {
        const blocks = entry.messageContent() orelse continue;
        for (blocks.items) |block| {
            var value = block.object.get("arguments") orelse continue;
            var count: usize = 0;
            while (value == .object) {
                count += 1;
                value = value.object.get("x") orelse return error.TestUnexpectedResult;
            }
            try std.testing.expectEqual(limit, count);
            return;
        }
    }
    return error.TestUnexpectedResult;
}

test "session depth: native records reject embedded custom and result JSON with source line" {
    const alloc = std.testing.allocator;
    for (depth_fixture.levels) |levels| {
        const deep = try depth_fixture.nested(alloc, levels);
        defer alloc.free(deep);
        const invalid = [_]@import("schema.zig").Event{
            .{ .custom = &.{.{ .custom_type = "plugin", .data_json = deep }} },
            .{ .data = .{ .tool_result = .{ .id = "tc", .output = "done", .details_json = deep } } },
        };
        for (invalid) |event| {
            const encoded = try @import("schema.zig").encodeAlloc(alloc, event);
            defer alloc.free(encoded);
            const raw = try std.mem.concat(alloc, u8, &.{
                depth_fixture.header,
                "{\"type\":\"custom\",\"id\":\"native\",\"parentId\":null,\"customType\":\"pz.events\",\"data\":{\"version\":1,\"entryIds\":[],\"events\":[",
                encoded,
                "]}}\n{\"type\":\"session_info\",\"id\":\"later\",\"parentId\":\"native\",\"name\":\"ok\"}\n" ++
                    "{\"type\":\"session_info\",\"id\":\"last\",\"parentId\":\"later\",\"name\":\"last\"}\n",
            });
            defer alloc.free(raw);
            var doc = try pi.parseSession(alloc, raw);
            defer doc.deinit();
            var diagnostic: pi.Diagnostic = .{};
            if (interop.importEventsDiagnostic(alloc, &doc, &diagnostic)) |events| {
                interop.freeEvents(alloc, events);
                return error.TestExpectedError;
            } else |err| try std.testing.expectEqual(error.SessionJsonDepthExceeded, err);
            try std.testing.expectEqual(@as(usize, 2), diagnostic.line);
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            try tmp.dir.writeFile(iog.get(), .{ .sub_path = "s.jsonl", .data = raw });
            try std.testing.expectError(error.SessionJsonDepthExceeded, reader.ReplayReader.initDiagnostic(alloc, tmp.dir, "s", .{}, &diagnostic));
            try std.testing.expectEqual(@as(usize, 2), diagnostic.line);
        }
    }
}

test "session depth: replay keeps projection errors on their original physical line" {
    const alloc = std.testing.allocator;
    const raw = depth_fixture.header ++
        "{\"type\":\"custom\",\"id\":\"native\",\"parentId\":null,\"customType\":\"pz.events\",\"data\":{\"version\":1,\"entryIds\":[],\"events\":null}}\n" ++
        "{\"type\":\"session_info\",\"id\":\"later\",\"parentId\":\"native\",\"name\":\"ok\"}\n" ++
        // Leave graph validation on a different line than the projection failure.
        "{\"type\":\"session_info\",\"id\":\"last\",\"parentId\":\"later\",\"name\":\"last\"}\n";
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "s.jsonl", .data = raw });
    var diagnostic: pi.Diagnostic = .{};
    try std.testing.expectError(error.MalformedSessionMetadata, reader.ReplayReader.initDiagnostic(alloc, tmp.dir, "s", .{}, &diagnostic));
    try std.testing.expectEqual(@as(usize, 2), diagnostic.line);
}

test "session depth: custom data and tool result details reject deep embedded JSON" {
    const alloc = std.testing.allocator;
    for (depth_fixture.levels) |levels| {
        const args = try depth_fixture.nested(alloc, levels);
        defer alloc.free(args);
        var doc = try document.init(alloc, "s");
        defer doc.deinit();
        try std.testing.expectError(error.SessionJsonDepthExceeded, document.appendEvents(&doc, &.{.{
            .custom = &.{.{ .custom_type = "plugin", .data_json = args }},
        }}));
        try std.testing.expectError(error.SessionJsonDepthExceeded, document.appendEvents(&doc, &.{.{
            .data = .{ .tool_result = .{ .id = "tc", .output = "done", .details_json = args } },
        }}));
    }
}
