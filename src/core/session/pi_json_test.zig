//! Behavioral session tests intentionally use the preceding public APIs.
const std = @import("std");
const pi = @import("pi_format.zig");
const depth = @import("json_depth.zig");
const a = std.testing.allocator;

comptime {
    _ = @import("pi_json_diag.zig");
}

// A stream of very small deltas costs considerably more to decode than the
// equivalent single message. Keep the fixture outside the measured allocator.
fn streamHistory() ![]u8 {
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    const w = &out.writer;
    try w.writeAll("{\"type\":\"session\",\"id\":\"s\",\"version\":3}\r\n" ++
        "{\"type\":\"message\",\"id\":\"u\",\"parentId\":null,\"message\":{\"role\":\"user\",\"content\":\"old\"}}\n");
    for (0..120) |batch| {
        try w.writeAll("{\"type\":\"custom\",\"customType\":\"pz.events\",\"data\":{\"version\":1,\"entryIds\":[],\"events\":[");
        for (0..128) |n| {
            if (n != 0) try w.writeByte(',');
            try w.writeAll("{\"version\":1,\"at_ms\":7,\"data\":{\"thinking\":{\"text\":\"fragment\"}}}");
        }
        try w.print("],\"openAssistantId\":null}},\"id\":\"b{d}\",\"parentId\":", .{batch});
        if (batch == 0) try w.writeAll("\"u\"") else try w.print("\"b{d}\"", .{batch - 1});
        try w.writeAll("}\n");
    }
    try w.writeAll("{\"type\":\"compaction\",\"id\":\"c\",\"parentId\":\"b119\",\"summary\":\"summary\"}\n" ++
        "{\"type\":\"message\",\"id\":\"tail\",\"parentId\":\"c\",\"message\":{\"role\":\"user\",\"content\":\"recent\"}}\r\n \t\n");
    return out.toOwnedSlice();
}

test "RAM-28 replay keeps compacted batches out of the decoded graph" {
    const interop = @import("pi_interop.zig");
    const raw = try streamHistory();
    defer a.free(raw);
    const mem = try a.alloc(u8, 2 * raw.len);
    defer a.free(mem);
    var fixed = std.heap.FixedBufferAllocator.init(mem);
    var diag: pi.Diagnostic = .{};
    var doc = try pi.parseReplay(fixed.allocator(), raw, &diag);
    defer doc.deinit();
    try std.testing.expectEqual(@as(usize, 123), doc.entries.items.len);
    const events = try interop.importEvents(a, &doc);
    defer interop.freeEvents(a, events);
    try std.testing.expectEqual(@as(usize, 2), events.len);
    try std.testing.expectEqualStrings("recent", events[1].data.prompt.text);
    try std.testing.expectError(error.ReadOnlySession, pi.writeSessionAlloc(a, &doc));
}

test "RAM-28 selected batches own their events and obey escaped keys and duplicate fields across chunks" {
    const io = @import("iog").get();
    const reader = @import("reader.zig");
    const interop = @import("pi_interop.zig");
    const pad = try a.alloc(u8, 70 * 1024);
    defer a.free(pad);
    @memset(pad, 'z');
    const prefix =
        \\{"type":"session","version":3,"id":"s"}
        \\{"type":"message","id":"a","parentId":null,"message":{"role":"assistant","content":"ordinary"}}
        \\{"type":"custom","id":"b","parentId":"a","customType":"pz.\u0065vents","data":{"version":1,"entryIds":["a"],"events":[false],"ev\u0065nts":[{"version":1,"at_ms":3,"data":{"thinking":{"text":"ignored","text":"
    ;
    const suffix =
        \\"}}},{"version":1,"at_ms":4,"data":{"text":{"text":"[\"tail\"]"}}}]}}
    ;
    const raw = try std.mem.concat(a, u8, &.{ prefix, pad, suffix, "\r\n\t\n" });
    defer a.free(raw);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "s.jsonl", .data = raw });
    var diag: pi.Diagnostic = .{};
    var replay = try pi.parseReplay(a, raw, &diag);
    defer replay.deinit();
    try std.testing.expect(replay.entries.items[1].packed_events != null);
    @memset(raw, '?');
    const owned = try interop.importEvents(a, &replay);
    defer interop.freeEvents(a, owned);
    var selected = try reader.ReplayReader.initForStore(a, a, tmp.dir, "s", .{});
    defer selected.deinit();
    try std.testing.expectEqual(@as(usize, 4), selected.line_no);
    for ([_][]const @import("schema.zig").Event{ owned, selected.events }) |events| {
        try std.testing.expectEqual(@as(usize, 2), events.len);
        try std.testing.expectEqualStrings(pad, events[0].data.thinking.text);
        try std.testing.expectEqualStrings("[\"tail\"]", events[1].data.text.text);
        try std.testing.expectEqual(@as(i64, 4), events[1].at_ms);
    }
    try std.testing.expectError(error.ReplayLineTooLong, reader.ReplayReader.initDiagnostic(a, tmp.dir, "s", .{ .max_line_bytes = 65536 }, &diag));
    try std.testing.expectEqual(@as(usize, 3), diag.line);
}

test "RAM-28 file and display replays own the complete Pi carrier of a packed batch" {
    const doc = @import("document.zig");
    const interop = @import("pi_interop.zig");
    const Reader = @import("reader.zig").ReplayReader;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const text = try a.alloc(u8, 4096);
    defer a.free(text);
    @memset(text, 'x');
    {
        const assistant: @import("../providers/api.zig").PiAssistant = .{
            .api = "api",
            .provider = "provider",
            .model = "model",
            .content = &.{.{ .text = text }},
            .stop_reason = .done,
        };
        var session = try doc.init(a, "s");
        defer session.deinit();
        try doc.appendEvents(&session, &.{
            .{ .at_ms = 1, .data = .{ .text = .{ .text = text } } },
            .{ .at_ms = 2, .data = .{ .stop = .{ .reason = .done } }, .pi_assistant = &assistant },
        });
        try doc.save(a, tmp.dir, "s", &session);
    }
    var summary = try doc.loadSummary(a, tmp.dir, "s");
    defer summary.deinit();
    try std.testing.expectError(error.ReadOnlySession, interop.importEvents(a, &summary));
    for ([_]bool{ false, true }) |display| {
        var replay = if (display)
            try Reader.initView(a, tmp.dir, "s", .{ .pi_carriers = true })
        else
            try Reader.initForStore(a, a, tmp.dir, "s", .{ .pi_carriers = true });
        defer replay.deinit();
        try std.testing.expectEqual(@as(usize, 2), replay.events.len);
        try std.testing.expectEqualStrings(text, replay.events[0].data.text.text);
        const carrier = replay.events[1].pi_assistant orelse return error.MissingCarrier;
        try std.testing.expectEqualStrings("model", carrier.model);
        try std.testing.expectEqualStrings(text, carrier.content[0].text);
    }
}

test "RAM-28 save keeps a large native prefix byte exact with bounded scratch" {
    const io = @import("iog").get();
    const Writer = @import("writer.zig").Writer;
    const raw = try streamHistory();
    defer a.free(raw);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "s.jsonl", .data = raw });
    const mem = try a.alloc(u8, raw.len - 1);
    defer a.free(mem);
    var fixed = std.heap.FixedBufferAllocator.init(mem);
    var writer = try Writer.init(a, tmp.dir, .{ .work = fixed.allocator() });
    defer writer.deinit();
    try writer.append("s", .{ .at_ms = 10, .data = .{ .text = .{ .text = "reply" } } });
    const after = try tmp.dir.readFileAlloc(io, "s.jsonl", a, .limited(depth.max_bytes));
    defer a.free(after);
    try std.testing.expect(std.mem.startsWith(u8, after, raw));
    try std.testing.expect(std.mem.indexOf(u8, after[raw.len..], "reply") != null);
}

test "RAM-28 pure appends keep the original file identity on large histories" {
    const io = @import("iog").get();
    const writer = @import("writer.zig");
    const raw = try streamHistory();
    defer a.free(raw);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "s.jsonl", .data = raw });
    const before = try tmp.dir.statFile(io, "s.jsonl", .{});
    var wr = try writer.Writer.init(a, tmp.dir, .{});
    defer wr.deinit();
    try wr.append("s", .{ .at_ms = 1, .data = .{ .text = .{ .text = "more" } } });
    const after = try tmp.dir.statFile(io, "s.jsonl", .{});
    try std.testing.expect(after.size > before.size);
    try std.testing.expectEqual(before.inode, after.inode);
}

test "RAM-28 a live reader always sees the original revision during a save" {
    const io = @import("iog").get();
    const Writer = @import("writer.zig").Writer;
    const raw = try streamHistory();
    defer a.free(raw);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "s.jsonl", .data = raw });
    var wr = try Writer.init(a, tmp.dir, .{});
    defer wr.deinit();
    {
        const view = try @import("append_log.zig").openRead(a, tmp.dir, "s.jsonl");
        defer view.close(io);
        const index = try @import("index.zig").Builder.open(a, tmp.dir, "s.jsonl");
        defer index.deinit();
        try std.testing.expect(!try index.step(1));
        try wr.append("s", .{ .at_ms = 1, .data = .{ .text = .{ .text = "more" } } });
        try std.testing.expect((try tmp.dir.statFile(io, "s.jsonl", .{})).size > raw.len);
        try std.testing.expect(try index.step(100));
        try std.testing.expectEqual(raw.len, index.pos);
        try std.testing.expectEqual(raw.len, try view.length(io));
        const old = try a.alloc(u8, raw.len);
        defer a.free(old);
        try std.testing.expectEqual(old.len, try view.readPositionalAll(io, old, 0));
        try std.testing.expectEqualSlices(u8, raw, old);
    }
    try wr.flushAll();
    var replay = try @import("reader.zig").ReplayReader.init(a, tmp.dir, "s", .{});
    defer replay.deinit();
    try std.testing.expectEqual(@as(usize, 3), replay.events.len);
    try std.testing.expectEqualStrings("more", replay.events[2].data.text.text);
    const after = try tmp.dir.readFileAlloc(io, "s.jsonl", a, .limited(depth.max_bytes));
    defer a.free(after);
    try std.testing.expect(std.mem.startsWith(u8, after, raw));
    try std.testing.expect(std.mem.indexOf(u8, after[raw.len..], "more") != null);
}

test "RAM-28 file views validate compacted batches with less than one file of scratch" {
    const io = @import("iog").get();
    const doc = @import("document.zig");
    const reader = @import("reader.zig");
    const raw = try streamHistory();
    defer a.free(raw);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "s.jsonl", .data = raw });
    const mem = try a.alloc(u8, raw.len - 1);
    defer a.free(mem);
    {
        var fixed = std.heap.FixedBufferAllocator.init(mem);
        var view = try doc.loadSummary(fixed.allocator(), tmp.dir, "s");
        defer view.deinit();
        try std.testing.expectEqualStrings("tail", doc.leaf(&view).?);
        try std.testing.expectError(error.ReadOnlySession, doc.save(a, tmp.dir, "s", &view));
    }
    {
        var fixed = std.heap.FixedBufferAllocator.init(mem);
        var view = try reader.ReplayReader.initForStore(a, fixed.allocator(), tmp.dir, "s", .{});
        defer view.deinit();
        try std.testing.expectEqual(@as(usize, 2), view.events.len);
        try std.testing.expectEqualStrings("recent", view.events[1].data.prompt.text);
    }
    const bad = std.mem.indexOf(u8, raw, "fragment").?;
    raw[bad] = 0xff;
    try tmp.dir.writeFile(io, .{ .sub_path = "s.jsonl", .data = raw });
    try std.testing.expectError(error.MalformedSessionLine, doc.loadSummary(a, tmp.dir, "s"));
    var diag: pi.Diagnostic = .{};
    try std.testing.expectError(error.MalformedSessionLine, reader.ReplayReader.initDiagnostic(a, tmp.dir, "s", .{}, &diag));
    try std.testing.expectEqual(@as(usize, 3), diag.line);
}

test "B6-F4 session JSON writes long text in runs with exact Pi escaping" {
    const Sink = struct {
        writer: std.Io.Writer = .{ .vtable = &.{ .drain = drain }, .buffer = &.{} },
        output: std.Io.Writer,
        calls: usize = 0,

        fn drain(writer: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
            const self: *@This() = @fieldParentPtr("writer", writer);
            self.calls += 1;
            const start = self.output.end;
            for (data[0 .. data.len - 1]) |part| try self.output.writeAll(part);
            for (0..splat) |_| try self.output.writeAll(data[data.len - 1]);
            return self.output.end - start;
        }
    };
    var text: [8192]u8 = @splat('x');
    const special = "\"\\\x00\x08\t\n\x0c\r\x1f\xed\xa0\x80é🌙";
    @memcpy(text[4095..][0..special.len], special);
    const expected = try std.mem.concat(a, u8, &.{
        "\"", text[0..4095], "\\\"\\\\\\u0000\\b\\t\\n\\f\\r\\u001f\\ud800é🌙", text[4095 + special.len ..], "\"",
    });
    defer a.free(expected);
    var actual: [8448]u8 = undefined;
    var sink = Sink{ .output = std.Io.Writer.fixed(&actual) };
    try @import("pi_json.zig").scalar(&sink.writer, std.json.Value{ .string = &text });
    try std.testing.expectEqualStrings(expected, sink.output.buffered());
    try std.testing.expectEqual(expected.len, try depth.valueSize(.{ .string = &text }, 0, expected.len));
    try std.testing.expectError(error.SessionTooLarge, depth.valueSize(.{ .string = &text }, 0, expected.len - 1));
    try std.testing.expect(sink.calls < 64);
}

test "B6-F4 session JSON preserves escape boundaries and rejects malformed strings before output" {
    const codec = @import("pi_json.zig");
    const Case = struct { input: []const u8, expected: []const u8 };
    const cases = [_]Case{
        .{ .input = "", .expected = "\"\"" },
        .{ .input = "x\\", .expected = "\"x\\\\\"" },
        .{ .input = "\"x\"", .expected = "\"\\\"x\\\"\"" },
        .{ .input = "한글\xed\xbf\xbf", .expected = "\"한글\\udfff\"" },
        .{ .input = "\xed\xa0\x80\xed\xb0\x80", .expected = "\"\\ud800\\udc00\"" },
        .{ .input = "\x00\x07\x0b\x0e\x1f", .expected = "\"\\u0000\\u0007\\u000b\\u000e\\u001f\"" },
    };
    var buf: [64]u8 = undefined;
    for (cases) |case| {
        var writer = std.Io.Writer.fixed(&buf);
        const value: std.json.Value = .{ .string = case.input };
        try codec.scalar(&writer, value);
        try std.testing.expectEqualStrings(case.expected, writer.buffered());
        try std.testing.expectEqual(case.expected.len, try depth.valueSize(value, 0, case.expected.len));
    }
    for ([_][]const u8{ "left\xed", "left\xed\xa0", "left\xed\xa0\x7f", "left\xff" }) |bad| {
        var writer = std.Io.Writer.fixed(&buf);
        const value: std.json.Value = .{ .string = bad };
        try std.testing.expectError(error.InvalidUtf8, codec.scalar(&writer, value));
        try std.testing.expectEqual(@as(usize, 0), writer.end);
        try std.testing.expectError(error.InvalidSessionJson, depth.valueSize(value, 0, buf.len));
    }
}

test "B6-F4 replay owns the same Pi and native history as the editable document" {
    const interop = @import("pi_interop.zig");
    const schema = @import("schema.zig");
    const edited =
        \\{"type":"session","version":3,"id":"s","parentSession":"parent.jsonl"}
        \\{"type":"future","id":"a","parentId":null,"extra":{"n":2.3400e-05,"nested":["\ud800"]}}
        \\{"type":"message","id":"b","parentId":"a","message":{"role":"user","content":"original"}}
        \\{"type":"session_info","id":"side","parentId":"a","name":"title"}
        \\{"type":"context_edit","id":"c","parentId":"b","targetId":"b","replacement":{"content":[{"type":"text","text":"edited"},{"type":"image","mimeType":"image/png","data":"AA=="}]}}
        \\{"type":"message","id":"d","parentId":"c","message":{"role":"toolResult","toolCallId":"t","content":"ordinary"}}
        \\{"type":"custom","id":"e","parentId":"d","customType":"pz.events","data":{"version":1,"entryIds":["d"],"events":[{"version":1,"at_ms":7,"data":{"tool_result":{"id":"t","output":"native","is_err":false}}}]}}
        \\
    ;
    const migrated =
        \\{"type":"session","id":"legacy"}
        \\{"type":"message","message":{"role":"hookMessage","text":"before migration"}}
        \\
    ;
    for ([_][]const u8{ @embedFile("fixtures/pi_session_v3.jsonl"), edited, migrated }) |source| {
        var doc = try pi.parseSession(a, source);
        defer doc.deinit();
        var diagnostic: pi.Diagnostic = .{};
        const scratch = try a.dupe(u8, source);
        defer a.free(scratch);
        var replay = try pi.parseReplay(a, scratch, &diagnostic);
        defer replay.deinit();
        @memset(scratch, '?');
        try std.testing.expectError(error.ReadOnlySession, pi.writeSessionAlloc(a, &replay));
        for ([_]bool{ false, true }) |carriers| {
            const options = interop.ImportOptions{ .pi_carriers = carriers };
            const expected = try interop.importEventsOpts(a, &doc, options);
            defer interop.freeEvents(a, expected);
            const actual = try interop.importEventsOpts(a, &replay, options);
            defer interop.freeEvents(a, actual);
            try std.testing.expectEqual(expected.len, actual.len);
            for (expected, actual) |left, right| {
                const x = try schema.encodeAlloc(a, left);
                defer a.free(x);
                const y = try schema.encodeAlloc(a, right);
                defer a.free(y);
                try std.testing.expectEqualStrings(x, y);
                try std.testing.expectEqual(left.pi_assistant != null, right.pi_assistant != null);
                if (left.pi_assistant) |assistant| {
                    try std.testing.expectEqualStrings(assistant.model, right.pi_assistant.?.model);
                    try std.testing.expectEqual(assistant.content.len, right.pi_assistant.?.content.len);
                }
            }
        }
    }
}

test "B6-F4 replay rejects invalid hidden rows at their original physical lines" {
    const Case = struct { row: []const u8, err: anyerror, line: usize = 4 };
    const cases = [_]Case{
        .{ .row = "{\"type\":\"future\",\"id\":\"x\",\"parentId\":null,\"opaque\":[,]}", .err = error.MalformedSessionLine },
        .{ .row = "{\"type\":\"future\",\"id\":\"x\",\"parentId\":\"lost\"}", .err = error.MissingParent },
        .{ .row = "{\"type\":\"future\",\"id\":\"x\",\"parentId\":\"x\"}", .err = error.CyclicParentGraph },
        .{ .row = "{\"type\":\"future\",\"id\":\"last\",\"parentId\":null}", .err = error.DuplicateEntryId, .line = 5 },
    };
    for (cases) |case| {
        const raw = try std.mem.concat(a, u8, &.{
            "\r\n{\"type\":\"session\",\"version\":3,\"id\":\"s\"}\r\n\t\r\n",
            case.row,
            "\r\n{\"type\":\"message\",\"id\":\"last\",\"parentId\":null,\"message\":{\"role\":\"user\",\"content\":\"ok\"}}\n",
        });
        defer a.free(raw);
        var diagnostic: pi.Diagnostic = .{};
        try std.testing.expectError(case.err, pi.parseReplay(a, raw, &diagnostic));
        try std.testing.expectEqual(case.line, diagnostic.line);
    }
}

test "H0c R2 scalar quotes count toward the public output ceiling" {
    const text = try a.alloc(u8, depth.max_bytes);
    defer a.free(text);
    @memset(text, 'a');
    var writer = std.Io.Writer.fixed(&.{});
    const codec = @import("pi_json.zig");
    try std.testing.expectError(error.SessionTooLarge, codec.scalar(&writer, std.json.Value{ .string = text }));
    try std.testing.expectEqual(@as(usize, 0), writer.end);
    // Exactly fitting output still reaches the writer rather than a size error.
    try std.testing.expectError(error.WriteFailed, codec.scalar(&writer, std.json.Value{ .string = text[0 .. text.len - 2] }));
}

test "H0c R2 scalar control escapes count toward the public output ceiling" {
    const count = (depth.max_bytes - 2) / 6;
    const text = try a.alloc(u8, count + 1);
    defer a.free(text);
    @memset(text, 0);
    var writer = std.Io.Writer.fixed(&.{});
    const codec = @import("pi_json.zig");
    try std.testing.expectError(error.SessionTooLarge, codec.scalar(&writer, std.json.Value{ .string = text }));
    try std.testing.expectEqual(@as(usize, 0), writer.end);
    try std.testing.expectError(error.WriteFailed, codec.scalar(&writer, std.json.Value{ .string = text[0..count] }));
}

test "H0c R2 edited header preflight measures replacement not superseded raw cwd" {
    // Programmatically build the same retained header as a parsed source, without
    // allocating its 132 MiB escaped source/baseline too. Each old/new tree fits;
    // only measuring the superseded cwd plus the new entry exceeds the limit.
    const old_cwd = try a.alloc(u8, 22 * 1024 * 1024);
    @memset(old_cwd, 0);
    var doc = pi.initSession(a, .{ .id = "s", .timestamp = "t", .cwd = old_cwd, .parent_session = null, .version = 3 }) catch |err| {
        a.free(old_cwd);
        return err;
    };
    a.free(old_cwd);
    defer doc.deinit();
    var header = try pi.newObjectMap(doc.allocator());
    try header.put(doc.allocator(), "cwd", .{ .string = doc.header.cwd });
    doc.header_obj = header;
    doc.header.cwd = "short";
    try pi.appendEntry(&doc, try pi.newCustom(doc.allocator(), "a", null, "t", "test", .null));
    const text = try doc.allocator().alloc(u8, 1024);
    @memset(text, 'a');
    var value: std.json.Value = .{ .string = text };
    for (0..17) |_| {
        var array: std.json.Array = .init(doc.allocator());
        try array.append(value);
        try array.append(value);
        value = .{ .array = array };
    }
    try doc.entries.items[0].obj.put(doc.allocator(), "data", value);
    try pi.validateJson(&doc);
    try pi.validate(&doc);
    const bytes = try pi.writeSessionAlloc(a, &doc);
    defer a.free(bytes);
    try std.testing.expect(bytes.len < depth.max_bytes);
    try std.testing.expect(std.mem.startsWith(u8, bytes, "{\"cwd\":\"short\""));
}

test "H0c R2 validators bound the edited typed header rather than the old raw header" {
    var doc = try pi.parseSession(a, "{\"type\":\"session\",\"version\":3,\"id\":\"s\",\"cwd\":\"old\"}\n");
    defer doc.deinit();
    const text = try doc.allocator().alloc(u8, (depth.max_bytes - 2) / 6 + 1);
    @memset(text, 0);
    doc.header.cwd = text;
    try std.testing.expectError(error.SessionTooLarge, pi.validateJson(&doc));
    try std.testing.expectError(error.SessionTooLarge, pi.validate(&doc));
}

const h0c_r2_header = " { \"type\":\"session\",\"version\":3.0,\"id\":\"s\",\"timestamp\":\"old-time\",\"cwd\":\"old\",\"parentSession\":null,\"plugin\":1e-300 }\r\n";

test "H0c R2 raw header field edits are not silently replaced by the typed projection" {
    var doc = try pi.parseSession(a, h0c_r2_header);
    defer doc.deinit();
    try doc.header_obj.?.put(doc.allocator(), "cwd", .{ .string = "raw-cwd" });
    try doc.header_obj.?.put(doc.allocator(), "id", .{ .string = "raw-id" });
    try doc.header_obj.?.put(doc.allocator(), "timestamp", .{ .string = "raw-time" });
    try doc.header_obj.?.put(doc.allocator(), "parentSession", .{ .string = "raw-parent" });
    const bytes = try pi.writeSessionAlloc(a, &doc);
    defer a.free(bytes);
    var reloaded = try pi.parseSession(a, bytes);
    defer reloaded.deinit();
    const summary = try std.fmt.allocPrint(a, "{s};{s};{s};{s};{s};{s}", .{
        reloaded.header.cwd, reloaded.header.id, reloaded.header.timestamp, reloaded.header.parent_session orelse "<missing>",
        reloaded.header_obj.?.get("version").?.number_string, reloaded.header_obj.?.get("plugin").?.number_string,
    });
    defer a.free(summary);
    const oh = @import("ohsnap"){};
    try oh.snap(@src(),
        \\[]const u8
        \\  "raw-cwd;raw-id;raw-time;raw-parent;3.0;1e-300"
    ).expectEqual(@as([]const u8, summary));
}

test "H0c R2 typed header edits and raw opaque edits both reach the output" {
    var doc = try pi.parseSession(a, h0c_r2_header);
    defer doc.deinit();
    doc.header.cwd = "typed-cwd";
    doc.header.id = "typed-id";
    doc.header.timestamp = "typed-time";
    doc.header.parent_session = "typed-parent";
    try doc.header_obj.?.put(doc.allocator(), "plugin", .{ .number_string = "2e-300" });
    const bytes = try pi.writeSessionAlloc(a, &doc);
    defer a.free(bytes);
    var reloaded = try pi.parseSession(a, bytes);
    defer reloaded.deinit();
    const summary = try std.fmt.allocPrint(a, "{s};{s};{s};{s};{s};{s}", .{
        reloaded.header.cwd, reloaded.header.id, reloaded.header.timestamp, reloaded.header.parent_session orelse "<missing>",
        reloaded.header_obj.?.get("version").?.number_string, reloaded.header_obj.?.get("plugin").?.number_string,
    });
    defer a.free(summary);
    const oh = @import("ohsnap"){};
    try oh.snap(@src(),
        \\[]const u8
        \\  "typed-cwd;typed-id;typed-time;typed-parent;3.0;2e-300"
    ).expectEqual(@as([]const u8, summary));
}

test "H0c R2 conflicting header edit routes refuse instead of losing an edit" {
    var doc = try pi.parseSession(a, h0c_r2_header);
    defer doc.deinit();
    doc.header.cwd = "typed-cwd";
    try doc.header_obj.?.put(doc.allocator(), "cwd", .{ .string = "raw-cwd" });
    if (pi.writeSessionAlloc(a, &doc)) |bytes| {
        a.free(bytes);
        return error.TestExpectedError;
    } else |err| try std.testing.expectEqual(error.ConflictingSessionHeader, err);
    var diagnostic: pi.Diagnostic = .{};
    try std.testing.expectError(error.ConflictingSessionHeader, pi.validateJsonDiagnostic(&doc, &diagnostic));
    try std.testing.expectEqual(@as(usize, 1), diagnostic.line);
    try std.testing.expectError(error.ConflictingSessionHeader, pi.validate(&doc));
}

test "H0c R2 header resolver merges disjoint and identical edits and preserves raw omissions" {
    var doc = try pi.parseSession(a, h0c_r2_header);
    defer doc.deinit();
    doc.header.cwd = "both-cwd";
    try doc.header_obj.?.put(doc.allocator(), "cwd", .{ .string = "both-cwd" });
    try doc.header_obj.?.put(doc.allocator(), "timestamp", .{ .string = "raw-time" });
    _ = doc.header_obj.?.orderedRemove("parentSession");
    try pi.validateJson(&doc);
    try pi.validate(&doc);
    const bytes = try pi.writeSessionAlloc(a, &doc);
    defer a.free(bytes);
    var reloaded = try pi.parseSession(a, bytes);
    defer reloaded.deinit();
    const summary = try std.fmt.allocPrint(a, "cwd={s};timestamp={s};parentPresent={};version={s}", .{
        reloaded.header.cwd, reloaded.header.timestamp, reloaded.header_obj.?.contains("parentSession"), reloaded.header_obj.?.get("version").?.number_string,
    });
    defer a.free(summary);
    const oh = @import("ohsnap"){};
    try oh.snap(@src(),
        \\[]const u8
        \\  "cwd=both-cwd;timestamp=raw-time;parentPresent=false;version=3.0"
    ).expectEqual(@as([]const u8, summary));
}

test "H0c R2 header conflicts distinguish null missing defaults and compound raw values" {
    const cases = [_]struct { fields: []const u8, field: []const u8, edit: enum { null_value, remove, empty_string, nested, bytes } }{
        .{ .fields = ",\"cwd\":\"\"", .field = "cwd", .edit = .null_value },
        .{ .fields = ",\"cwd\":\"\"", .field = "cwd", .edit = .remove },
        .{ .fields = ",\"cwd\":null", .field = "cwd", .edit = .empty_string },
        .{ .fields = "", .field = "cwd", .edit = .null_value },
        .{ .fields = ",\"parentSession\":null", .field = "parentSession", .edit = .remove },
        .{ .fields = "", .field = "parentSession", .edit = .null_value },
        .{ .fields = ",\"cwd\":{}", .field = "cwd", .edit = .nested },
        .{ .fields = ",\"cwd\":\"old\"", .field = "cwd", .edit = .bytes },
    };
    var summary: std.Io.Writer.Allocating = .init(a);
    defer summary.deinit();
    for (cases) |case| {
        const source = try std.fmt.allocPrint(a, "{{\"type\":\"session\",\"version\":3,\"id\":\"s\"{s}}}\n", .{case.fields});
        defer a.free(source);
        var doc = try pi.parseSession(a, source);
        defer doc.deinit();
        if (std.mem.eql(u8, case.field, "cwd")) doc.header.cwd = "typed" else doc.header.parent_session = "typed";
        switch (case.edit) {
            .null_value => try doc.header_obj.?.put(doc.allocator(), case.field, .null),
            .remove => {
                _ = doc.header_obj.?.orderedRemove(case.field);
            },
            .empty_string => try doc.header_obj.?.put(doc.allocator(), case.field, .{ .string = "" }),
            .nested => try doc.header_obj.?.getPtr(case.field).?.object.put(doc.allocator(), "edited", .{ .bool = true }),
            // The parse-owned allocation is mutable even though the public
            // Value exposes a const slice; editing it must not alter provenance.
            .bytes => @memcpy(@constCast(doc.header_obj.?.getPtr(case.field).?.string), "raw"),
        }
        if (pi.writeSessionAlloc(a, &doc)) |bytes| {
            a.free(bytes);
            try summary.writer.writeAll("wrote;");
        } else |err| try summary.writer.print("{s};", .{@errorName(err)});
    }
    const oh = @import("ohsnap"){};
    try oh.snap(@src(),
        \\[]const u8
        \\  "ConflictingSessionHeader;ConflictingSessionHeader;ConflictingSessionHeader;ConflictingSessionHeader;ConflictingSessionHeader;ConflictingSessionHeader;ConflictingSessionHeader;ConflictingSessionHeader;"
    ).expectEqual(@as([]const u8, summary.written()));
}

test "H0c R2 unchanged raw defaults permit typed replacements and identical raw forms survive" {
    var summary: std.Io.Writer.Allocating = .init(a);
    defer summary.deinit();
    for ([_][]const u8{ "", ",\"cwd\":null", ",\"cwd\":{}" }) |fields| {
        const source = try std.fmt.allocPrint(a, "{{\"type\":\"session\",\"version\":3,\"id\":\"s\"{s}}}\n", .{fields});
        defer a.free(source);
        var doc = try pi.parseSession(a, source);
        defer doc.deinit();
        doc.header.cwd = "typed";
        const bytes = try pi.writeSessionAlloc(a, &doc);
        defer a.free(bytes);
        var reloaded = try pi.parseSession(a, bytes);
        defer reloaded.deinit();
        try summary.writer.print("{s};", .{reloaded.header.cwd});
    }
    var doc = try pi.parseSession(a, "{\"type\":\"session\",\"version\":2,\"id\":\"s\",\"parentSession\":\"old\"}\n");
    defer doc.deinit();
    try doc.header_obj.?.put(doc.allocator(), "version", .{ .number_string = "3e0" });
    doc.header.parent_session = null;
    try doc.header_obj.?.put(doc.allocator(), "parentSession", .null);
    const bytes = try pi.writeSessionAlloc(a, &doc);
    defer a.free(bytes);
    try summary.writer.print("versionLexeme={};parentNull={}", .{
        std.mem.indexOf(u8, bytes, "\"version\":3e0") != null,
        std.mem.indexOf(u8, bytes, "\"parentSession\":null") != null,
    });
    const oh = @import("ohsnap"){};
    try oh.snap(@src(),
        \\[]const u8
        \\  "typed;typed;typed;versionLexeme=true;parentNull=true"
    ).expectEqual(@as([]const u8, summary.written()));
}

fn h0cR2CompoundHeaderAlloc(alloc: std.mem.Allocator) !void {
    var doc = try pi.parseSession(alloc, "{\"type\":\"session\",\"version\":3,\"id\":\"s\",\"cwd\":{\"x\":[]}}\n");
    defer doc.deinit();
    doc.header.cwd = "typed";
    try pi.validateJson(&doc);
    try pi.validate(&doc);
    const bytes = try pi.writeSessionAlloc(alloc, &doc);
    defer alloc.free(bytes);
    try std.testing.expect(std.mem.indexOf(u8, bytes, "\"cwd\":\"typed\"") != null);
}

test "H0c R2 compound raw header snapshot propagates every allocation failure" {
    try std.testing.checkAllAllocationFailures(a, h0cR2CompoundHeaderAlloc, .{});
}

test "H0c R2 public parser resource and malformed input classifications stay distinct" {
    const codec = @import("pi_json.zig");
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const raw = "{\"type\":\"session\",\"version\":3,\"id\":\"s\"}";
    try std.testing.expectError(error.LimitExceeded, codec.parseLeaky(arena.allocator(), raw, .{ .max_work_bytes = 0 }));
    try std.testing.expectError(error.LimitExceeded, codec.parseLeaky(arena.allocator(), raw, .{ .max_nodes = 0 }));
    var doc = try pi.parseSession(a, raw ++ "\n");
    defer doc.deinit();
    var diagnostic: pi.Diagnostic = .{};
    try std.testing.expectError(error.MalformedSessionLine, pi.parseSessionWithDiagnostic(a, raw ++ "!\n", &diagnostic));
    try std.testing.expectEqual(@as(usize, 1), diagnostic.line);
}

// Captured stdout, not hand-authored Pi expectations. Run tests from repo root.
fn h0cReference() !std.json.Parsed(std.json.Value) {
    const bytes = try std.Io.Dir.cwd().readFileAlloc(@import("iog").get(), "tools/thinking_history_oracle/h0c-session-reference.json", a, .limited(64 * 1024));
    defer a.free(bytes);
    return std.json.parseFromSlice(std.json.Value, a, bytes, .{ .allocate = .alloc_always });
}

test "H0c item1 unchanged omitted and null header fields keep exact physical bytes" {
    var reference_doc = try h0cReference();
    defer reference_doc.deinit();
    for (reference_doc.value.object.get("headers").?.array.items[0..2]) |row| {
        const raw = try std.fmt.allocPrint(a, " \t{s}\r\n", .{row.object.get("raw").?.string});
        defer a.free(raw);
        var doc = try pi.parseSession(a, raw);
        defer doc.deinit();
        const written = try pi.writeSessionAlloc(a, &doc);
        defer a.free(written);
        try std.testing.expect(std.mem.eql(u8, raw, written));
    }
}

test "H0c item1 append keeps omitted and explicit null physical headers" {
    const document = @import("document.zig");
    var reference_doc = try h0cReference();
    defer reference_doc.deinit();
    for (reference_doc.value.object.get("headers").?.array.items[0..2]) |row| {
        const raw = try std.fmt.allocPrint(a, "{s}\r\n", .{row.object.get("raw").?.string});
        defer a.free(raw);
        var doc = try pi.parseSession(a, raw);
        defer doc.deinit();
        try document.appendEvents(&doc, &.{.{ .at_ms = 1, .data = .{ .text = .{ .text = "answer" } } }});
        const written = try pi.writeSessionAlloc(a, &doc);
        defer a.free(written);
        try std.testing.expect(std.mem.startsWith(u8, written, raw));
    }
}

test "H0c item2 integral version spellings interpret like Pi without rewriting lexemes" {
    var reference_doc = try h0cReference();
    defer reference_doc.deinit();
    for (reference_doc.value.object.get("headers").?.array.items[2..]) |row| {
        const raw = try std.fmt.allocPrint(a, "{s}\n", .{row.object.get("raw").?.string});
        defer a.free(raw);
        var doc = try pi.parseSession(a, raw);
        defer doc.deinit();
        try std.testing.expectEqual(row.object.get("header").?.object.get("version").?.integer, doc.header.version);
        const written = try pi.writeSessionAlloc(a, &doc);
        defer a.free(written);
        try std.testing.expect(std.mem.eql(u8, raw, written));
    }
}

test "H0c item2 integral compaction indices migrate and select the Pi context" {
    var reference_doc = try h0cReference();
    defer reference_doc.deinit();
    for (reference_doc.value.object.get("migrations").?.array.items) |row| {
        const captured = row.object.get("raw").?.string;
        // Isolate the entry-index regression from the version-lexeme regression.
        const raw = try std.fmt.allocPrint(a, "{{\"type\":\"session\",\"version\":1,\"id\":\"s\"}}\n{s}", .{captured[std.mem.indexOfScalar(u8, captured, '\n').? + 1 ..]});
        defer a.free(raw);
        var doc = try pi.parseSession(a, raw);
        defer doc.deinit();
        const compaction = &doc.entries.items[2];
        const kept_ordinal = row.object.get("keptEntryOrdinal").?.integer;
        try std.testing.expectEqualStrings(doc.entries.items[@intCast(kept_ordinal - 1)].id().?, compaction.compactionFirstKeptEntryId() orelse return error.TestUnexpectedResult);
        try std.testing.expectEqual(row.object.get("hasIndex").?.bool, compaction.field("firstKeptEntryIndex") != null);
        try std.testing.expectEqual(row.object.get("tokensBefore").?.integer, compaction.compactionTokensBefore());
        const context = try pi.buildContextEntries(a, &doc, compaction.id());
        defer a.free(context);
        try std.testing.expectEqual(row.object.get("messages").?.array.items.len, context.len);
        try std.testing.expectEqualStrings(row.object.get("messages").?.array.items[1].object.get("content").?.string, context[1].messageObject().?.get("content").?.string);
    }
}

test "H0c item3 finite out of range floats refuse instead of trapping in typed accessors" {
    var doc = try pi.initSession(a, .{ .id = "s", .timestamp = "t", .cwd = "c", .parent_session = null, .version = 3 });
    defer doc.deinit();
    var entry = try pi.newCompaction(doc.allocator(), "c", null, "t", "summary", "u", 0);
    for ([_]f64{ 1e300, -1e300, std.math.inf(f64), std.math.nan(f64), 2.5 }) |value| {
        try entry.obj.put(doc.allocator(), "tokensBefore", .{ .float = value });
        try std.testing.expect(entry.compactionTokensBefore() == null);
    }
}

test "H0c item2 typed numeric reads match captured Pi numbers within the i64 domain" {
    var reference_doc = try h0cReference();
    defer reference_doc.deinit();
    var doc = try pi.initSession(a, .{ .id = "s", .timestamp = "t", .cwd = "c", .parent_session = null, .version = 3 });
    defer doc.deinit();
    var entry = try pi.newCompaction(doc.allocator(), "c", null, "t", "summary", null, null);
    for (reference_doc.value.object.get("numbers").?.array.items) |row| {
        try entry.obj.put(doc.allocator(), "tokensBefore", .{ .number_string = row.object.get("raw").?.string });
        // JSON fixture integers fit i64; its fractional/oversize floats do not.
        const expected: ?i64 = switch (row.object.get("value").?) {
            .integer => |n| n,
            else => null,
        };
        try std.testing.expectEqual(expected, entry.compactionTokensBefore());
    }
    for ([_]f64{ -0x1p63, 0x1.fffffffffffffp62 }) |number| {
        try entry.obj.put(doc.allocator(), "tokensBefore", .{ .float = number });
        try std.testing.expectEqual(@as(i64, @intFromFloat(number)), entry.compactionTokensBefore());
    }
    try entry.obj.put(doc.allocator(), "tokensBefore", .{ .integer = std.math.maxInt(i64) });
    try std.testing.expectEqual(std.math.maxInt(i64), entry.compactionTokensBefore());
}

test "H0c item4 public session validation shares one budget across DAG entries" {
    var doc = try pi.initSession(a, .{ .id = "s", .timestamp = "t", .cwd = "c", .parent_session = null, .version = 3 });
    defer doc.deinit();
    try pi.appendEntry(&doc, try pi.newCustom(doc.allocator(), "a", null, "t", "test", .null));
    try pi.appendEntry(&doc, try pi.newCustom(doc.allocator(), "b", "a", "t", "test", .null));
    // 34 child slots and a 1 KiB string in memory; each expanded entry is
    // ~129 MiB, below the per-value ceiling, but their session exceeds it.
    const text = try doc.allocator().alloc(u8, 1024);
    @memset(text, 'a');
    var value: std.json.Value = .{ .string = text };
    for (0..17) |_| {
        var array: std.json.Array = .init(doc.allocator());
        try array.append(value);
        try array.append(value);
        value = .{ .array = array };
    }
    for (doc.entries.items, 0..) |*entry, i| {
        try entry.obj.put(doc.allocator(), "data", value);
        entry.source_line = 7 + i;
    }
    var diagnostic: pi.Diagnostic = .{};
    try std.testing.expectError(error.SessionTooLarge, pi.validateJsonDiagnostic(&doc, &diagnostic));
    try std.testing.expectEqual(@as(usize, 8), diagnostic.line);
}

test "H0c item5 public scalar refuses oversized input before validation or writer failure" {
    // One boundary allocation, no scan/generator: byte zero is invalid, so RED
    // returns InvalidNumber/InvalidUtf8 immediately instead of the size refusal.
    const text = try a.alloc(u8, depth.max_bytes + 1);
    defer a.free(text);
    text[0] = 0xff;
    var writer = std.Io.Writer.fixed(&.{});
    const codec = @import("pi_json.zig");
    try std.testing.expectError(error.SessionTooLarge, codec.scalar(&writer, std.json.Value{ .number_string = text }));
    try std.testing.expectError(error.SessionTooLarge, codec.scalar(&writer, std.json.Value{ .string = text }));
    try std.testing.expectError(error.InvalidNumber, codec.scalar(&writer, std.json.Value{ .number_string = "no" }));
    try std.testing.expectError(error.InvalidUtf8, codec.scalar(&writer, std.json.Value{ .string = "\xff" }));
    try std.testing.expectError(error.WriteFailed, codec.scalar(&writer, std.json.Value{ .string = "ok" }));
}

test "H0c item7 parse propagates every allocation failure and still classifies malformed input" {
    const Case = struct {
        fn run(alloc: std.mem.Allocator) !void {
            var doc = try pi.parseSession(alloc, "{\"type\":\"session\",\"version\":3,\"id\":\"s\"}\n" ++
                "{\"type\":\"custom\",\"id\":\"e\",\"parentId\":null,\"data\":{\"text\":\"\\ud800\",\"number\":1e300}}\n");
            defer doc.deinit();
        }
    };
    try std.testing.checkAllAllocationFailures(a, Case.run, .{});
    try std.testing.expectError(error.MalformedSessionLine, pi.parseSession(a, "{\"type\":\"session\",\"version\":3,\"id\":\"\\uZZZZ\"}\n"));
}

const h0c_checkpoint = " {\"type\":\"session\",\"version\":3,\"id\":\"s\",\"timestamp\":\"t\",\"cwd\":\"c\"}\r\n" ++
    " {\"type\":\"compaction\",\"id\":\"c\",\"parentId\":null,\"timestamp\":\"t\",\"summary\":\"summary\",\"details\":{\"pz\":{\"checkpoint\":{\"version\":1}}}}\r\n";
const h0c_later = "{\"type\":\"custom\",\"id\":\"x\",\"parentId\":\"c\",\"customType\":\"later\"}\n \r\n\t\n";

test "H0c item8 truncated public session view cannot inherit a later physical tail" {
    var doc = try pi.parseSession(a, h0c_checkpoint ++ h0c_later);
    defer doc.deinit();
    const full = try pi.writeSessionAlloc(a, &doc);
    defer a.free(full);
    try std.testing.expect(std.mem.eql(u8, h0c_checkpoint ++ h0c_later, full));
    var prefix = doc;
    prefix.entries.items = doc.entries.items[0..1];
    const written = try pi.writeSessionAlloc(a, &prefix);
    defer a.free(written);
    try std.testing.expect(std.mem.eql(u8, h0c_checkpoint, written));
}

test "H0c item8 public checkpoint byte count excludes blank lines appended after publication" {
    const compact = @import("compact.zig");
    const io = @import("iog").get();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "s.jsonl", .data = h0c_checkpoint });
    const before = (try compact.loadCheckpoint(a, tmp.dir, "s")) orelse return error.TestUnexpectedResult;
    try tmp.dir.writeFile(io, .{ .sub_path = "s.jsonl", .data = h0c_checkpoint ++ h0c_later });
    const after = (try compact.loadCheckpoint(a, tmp.dir, "s")) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(before.out_bytes, after.out_bytes);
}

test "H0c item8 whitespace only appends cannot change public checkpoint byte count" {
    const compact = @import("compact.zig");
    const io = @import("iog").get();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "s.jsonl", .data = h0c_checkpoint });
    const before = (try compact.loadCheckpoint(a, tmp.dir, "s")) orelse return error.TestUnexpectedResult;
    try tmp.dir.writeFile(io, .{ .sub_path = "s.jsonl", .data = h0c_checkpoint ++ " \r\n\t\n" });
    const after = (try compact.loadCheckpoint(a, tmp.dir, "s")) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(before.out_bytes, after.out_bytes);
}

test "H0c item9 native Writer retains physical pz prefix and native sanitization" {
    const io = @import("iog").get();
    const Writer = @import("writer.zig").Writer;
    const Reader = @import("reader.zig").ReplayReader;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var writer = try Writer.init(a, tmp.dir, .{});
    defer writer.deinit();
    try writer.append("s", .{ .at_ms = 1, .data = .{ .prompt = .{ .text = "old" } } });
    try writer.append("s", .{ .at_ms = 2, .data = .{ .text = .{ .text = "seed" } } });
    try writer.append("s", .{ .at_ms = 3, .data = .{ .stop = .{ .reason = .done } } });
    const compact_bytes = try tmp.dir.readFileAlloc(io, "s.jsonl", a, .limited(depth.max_bytes));
    defer a.free(compact_bytes);
    var physical: std.ArrayList(u8) = .empty;
    defer physical.deinit(a);
    var lines = std.mem.splitScalar(u8, compact_bytes, '\n');
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        try physical.appendSlice(a, " \t");
        try physical.appendSlice(a, line);
        try physical.appendSlice(a, " \r\n");
    }
    try physical.appendSlice(a, "\t\r\n");
    try tmp.dir.writeFile(io, .{ .sub_path = "s.jsonl", .data = physical.items });
    try writer.append("s", .{ .at_ms = 2, .data = .{ .text = .{ .text = "\xed\xa0\x80" } } });
    const after = try tmp.dir.readFileAlloc(io, "s.jsonl", a, .limited(depth.max_bytes));
    defer a.free(after);
    var replay = try Reader.init(a, tmp.dir, "s", .{});
    defer replay.deinit();
    const old = (try replay.next()) orelse return error.TestUnexpectedResult;
    const seed = (try replay.next()) orelse return error.TestUnexpectedResult;
    const stop = (try replay.next()) orelse return error.TestUnexpectedResult;
    const new = (try replay.next()) orelse return error.TestUnexpectedResult;
    const summary = try std.fmt.allocPrint(a, "prefix={};prompt={s};seed={s};stop={s};text={s};eof={}", .{
        std.mem.startsWith(u8, after, physical.items), old.data.prompt.text, seed.data.text.text, @tagName(stop.data.stop.reason), new.data.text.text, (try replay.next()) == null,
    });
    defer a.free(summary);
    const oh = @import("ohsnap"){};
    try oh.snap(@src(),
        \\[]const u8
        \\  "prefix=true;prompt=old;seed=seed;stop=done;text=???;eof=true"
    ).expectEqual(@as([]const u8, summary));
}

test "H0c item10 public replay rejects the dormant golden native v1 rows" {
    // Exact first rows of golden.zig's replay_golden, not canonical documents.
    const raw = "{\"version\":1,\"at_ms\":1,\"data\":{\"prompt\":{\"text\":\"hello\"}}}\n" ++
        "{\"version\":1,\"at_ms\":2,\"data\":{\"text\":{\"text\":\"world\"}}}\n";
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(@import("iog").get(), .{ .sub_path = "s.jsonl", .data = raw });
    try std.testing.expectError(error.LegacySessionFormat, @import("reader.zig").ReplayReader.init(a, tmp.dir, "s", .{}));
}

test "H0 review F1 append preserves the complete existing physical JSONL prefix" {
    const iog = @import("iog");
    const document = @import("document.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const raw =
        \\{ "type": "session", "version": 3, "id": "raw", "timestamp": "2026-10-26T00:00:00.000Z", "cwd": "C:/fixture" }
        \\{ "type":"message", "id":"u", "parentId":null, "timestamp":"2026-10-26T00:00:00.000Z", "message": { "role":"user", "content":"question" }, "data": { "opaque": 2.5000e+03, "surrogate":"\ud800" } }
        \\
    ;
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "raw.jsonl", .data = raw });
    var doc = try document.load(a, tmp.dir, "raw");
    defer doc.deinit();
    try document.appendEvents(&doc, &.{.{ .at_ms = 1, .data = .{ .text = .{ .text = "answer" } } }});
    try document.save(a, tmp.dir, "raw", &doc);
    const after = try tmp.dir.readFileAlloc(iog.get(), "raw.jsonl", a, .limited(depth.max_bytes));
    defer a.free(after);
    try std.testing.expect(std.mem.startsWith(u8, after, raw));
}

test "H0 review F2 returned and moved session arrays retain the actual live arena" {
    var doc = try pi.parseSession(a, "{\"type\":\"session\",\"version\":3,\"id\":\"s\",\"timestamp\":\"t\",\"cwd\":\"c\"}\n" ++
        "{\"type\":\"message\",\"id\":\"a\",\"parentId\":null,\"timestamp\":\"t\",\"message\":{\"role\":\"assistant\",\"content\":[{\"type\":\"text\",\"text\":\"one\"}]}}\n");
    defer doc.deinit();
    const value = doc.entries.items[0].obj.getPtr("message").?.object.getPtr("content").?;
    // Refuse to dereference the known-stale allocator on the preceding source.
    // Once ownership is corrected, the real growth and reload below also run.
    try std.testing.expectEqual(@intFromPtr(doc.allocator().ptr), @intFromPtr(value.array.allocator.ptr));
    try value.array.append(.{ .string = try doc.allocator().dupe(u8, "two") });
    const written = try pi.writeSessionAlloc(a, &doc);
    defer a.free(written);
    var reloaded = try pi.parseSession(a, written);
    defer reloaded.deinit();
    try std.testing.expectEqualStrings("two", reloaded.entries.items[0].messageContent().?.items[1].string);
}

test "H0 review F4 scalar input length refuses before scanning beyond byte budget" {
    const text = try a.alloc(u8, 1024 * 1024);
    defer a.free(text);
    @memset(text, 'a');
    text[text.len - 1] = 0xff;
    try std.testing.expectError(error.SessionTooLarge, depth.valueSize(.{ .string = text }, 0, 1));
}

test "H0 review F4 short malformed scalar still reports invalid session JSON" {
    try std.testing.expectError(error.InvalidSessionJson, depth.valueSize(.{ .string = "\xff" }, 0, 8));
}

test "H0 review F1 physical blank CRLF tail survives append and legitimate mutations are written" {
    const document = @import("document.zig");
    const raw = " \t\r\n" ++
        " { \"type\":\"session\",\"version\":3,\"id\":\"s\",\"timestamp\":\"t\",\"cwd\":\"c\" } \r\n" ++
        "\t\r\n" ++
        " { \"type\":\"custom\",\"id\":\"e\",\"parentId\":null,\"timestamp\":\"t\",\"customType\":\"opaque\",\"data\":2.5000e+03 }\r\n" ++
        " \r\n\t\n";
    var doc = try pi.parseSession(a, raw);
    defer doc.deinit();
    try document.appendEvents(&doc, &.{.{ .at_ms = 1, .data = .{ .text = .{ .text = "answer" } } }});
    const appended = try pi.writeSessionAlloc(a, &doc);
    defer a.free(appended);
    try std.testing.expect(std.mem.startsWith(u8, appended, raw));
    doc.header.cwd = "changed";
    try doc.entries.items[0].obj.put(doc.allocator(), "data", .{ .number_string = "3.1400" });
    const edited = try pi.writeSessionAlloc(a, &doc);
    defer a.free(edited);
    var reloaded = try pi.parseSession(a, edited);
    defer reloaded.deinit();
    try std.testing.expectEqualStrings("changed", reloaded.header.cwd);
    try std.testing.expectEqualStrings("3.1400", reloaded.entries.items[0].obj.get("data").?.number_string);
    try std.testing.expect(std.mem.startsWith(u8, edited, " \t\r\n"));
    try std.testing.expect(std.mem.indexOf(u8, edited, " \r\n\t\n{\"type\":\"message\"") != null);
}

test "H0 review F1 original v1 physical lines never suppress required migration" {
    const raw = " {\"type\":\"session\",\"version\":1,\"id\":\"s\",\"timestamp\":\"t\",\"cwd\":\"c\"}\n" ++
        " {\"type\":\"message\",\"timestamp\":\"t\",\"message\":{\"role\":\"user\",\"content\":\"hello\"}}\n";
    var doc = try pi.parseSession(a, raw);
    defer doc.deinit();
    try std.testing.expect(doc.migrated);
    const bytes = try pi.writeSessionAlloc(a, &doc);
    defer a.free(bytes);
    var reloaded = try pi.parseSession(a, bytes);
    defer reloaded.deinit();
    try std.testing.expectEqual(@as(u32, 3), reloaded.header.version);
    try std.testing.expect(!reloaded.migrated);
    try std.testing.expect(reloaded.entries.items[0].id() != null);
}

test "H0 review F1 F2 stable ownership raw baseline and actual growth propagate every allocation failure" {
    const Case = struct {
        fn run(alloc: std.mem.Allocator) !void {
            var doc = try pi.parseSession(alloc, " {\"type\":\"session\",\"version\":3,\"id\":\"s\",\"timestamp\":\"t\",\"cwd\":\"c\"}\r\n" ++
                " {\"type\":\"message\",\"id\":\"e\",\"parentId\":null,\"timestamp\":\"t\",\"message\":{\"role\":\"assistant\",\"content\":[]}}\r\n \n");
            defer doc.deinit();
            const content = doc.entries.items[0].obj.getPtr("message").?.object.getPtr("content").?;
            try content.array.append(.{ .string = try doc.allocator().dupe(u8, "\xed\xa0\x80") });
            const bytes = try pi.writeSessionAlloc(alloc, &doc);
            defer alloc.free(bytes);
            var reloaded = try pi.parseSession(alloc, bytes);
            defer reloaded.deinit();
            try std.testing.expectEqualStrings("\xed\xa0\x80", reloaded.entries.items[0].messageContent().?.items[0].string);
        }
    };
    try std.testing.checkAllAllocationFailures(a, Case.run, .{});
}

test "H0 review F4 public writer measures repeated DAG before emitting any output" {
    const codec = @import("pi_json.zig");
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var value: std.json.Value = .null;
    for (0..28) |_| {
        var array: std.json.Array = .init(arena.allocator());
        try array.append(value);
        try array.append(value);
        value = .{ .array = array };
    }
    var writer = std.Io.Writer.fixed(&.{});
    try std.testing.expectError(error.SessionTooLarge, codec.write(&writer, value, depth.max_depth));
    try std.testing.expectEqual(@as(usize, 0), writer.end);
}

test "H0 review F4 budget retains concatenated surrogate values through exact escapes and reload" {
    const text = "\xed\xa0\x80\xed\xb0\x80" ++ "\xed\xa0\x80\xed\xb0\x80";
    try std.testing.expectEqual(@as(usize, 26), try depth.valueSize(.{ .string = text }, 0, 26));
    try std.testing.expectError(error.SessionTooLarge, depth.valueSize(.{ .string = text }, 0, 25));
    var buffer: [26]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    try @import("pi_json.zig").write(&writer, .{ .string = text }, depth.max_depth);
    try std.testing.expectEqualStrings("\"\\ud800\\udc00\\ud800\\udc00\"", &buffer);
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const reloaded = try @import("pi_json.zig").parseLeaky(arena.allocator(), &buffer, depth.piLimits(buffer.len, 0));
    try std.testing.expectEqualStrings("\xf0\x90\x80\x80\xf0\x90\x80\x80", reloaded.string);
}

test "H0 review F3 session measurement rejects noncanonical programmatic keys" {
    var object = try pi.newObjectMap(a);
    defer object.deinit(a);
    try object.put(a, "\xed\xa0\x80\xed\xb0\x80", .null);
    try std.testing.expectError(error.InvalidSessionJson, depth.valueSize(.{ .object = object }, 0, 1024));
}

test "H0 review F3 public session writer rejects noncanonical programmatic keys" {
    var object = try pi.newObjectMap(a);
    defer object.deinit(a);
    try object.put(a, "\xed\xa0\x80\xed\xb0\x80", .null);
    var bytes: [128]u8 = undefined;
    var writer = std.Io.Writer.fixed(&bytes);
    try std.testing.expectError(error.InvalidSessionJson, @import("pi_json.zig").write(&writer, .{ .object = object }, depth.max_depth));
}

test "H0 review F3 session canonical scalar lone keys and concatenated values remain supported" {
    var object = try pi.newObjectMap(a);
    defer object.deinit(a);
    try object.put(a, "\xf0\x90\x80\x80", .{ .string = "\xed\xa0\x80\xed\xb0\x80" });
    try object.put(a, "\xed\xa0\x80", .{ .integer = 1 });
    try object.put(a, "\xed\xb0\x80", .{ .integer = 2 });
    var bytes: [128]u8 = undefined;
    var writer = std.Io.Writer.fixed(&bytes);
    try @import("pi_json.zig").write(&writer, .{ .object = object }, depth.max_depth);
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const reloaded = try @import("pi_json.zig").parseLeaky(arena.allocator(), bytes[0..writer.end], depth.piLimits(writer.end, 0));
    try std.testing.expectEqual(@as(usize, 3), reloaded.object.count());
    try std.testing.expectEqualStrings("\xf0\x90\x80\x80", reloaded.object.get("\xf0\x90\x80\x80").?.string);
    try std.testing.expectEqualStrings("1", reloaded.object.get("\xed\xa0\x80").?.number_string);
    try std.testing.expectEqualStrings("2", reloaded.object.get("\xed\xb0\x80").?.number_string);
}

// Exact stdout from h0-session.mjs; mirrored in tools/thinking_history_oracle.
const reference =
    \\{"runtime":"v25.9.0","package":"0.85.1","authority":{"path":"C:/pz/pi-oracle/node_modules/@earendil-works/pi-coding-agent/dist/core/session-manager.js","sha256":"ccace64949db25379a43971ecea750c1b7ec6344e1bc31b9d5fe596ac2f1c9f3"},"rows":[{"id":"high-low","textUnits":[55296],"signatureUnits":[56320],"rawBase64":"eyJ0eXBlIjoic2Vzc2lvbiIsInZlcnNpb24iOjMsImlkIjoiaDAiLCJ0aW1lc3RhbXAiOiIyMDI2LTEwLTI2VDAwOjAwOjAwLjAwMFoiLCJjd2QiOiJDOi9maXh0dXJlIn0KeyJ0eXBlIjoibWVzc2FnZSIsImlkIjoiYSIsInBhcmVudElkIjpudWxsLCJ0aW1lc3RhbXAiOiIyMDI2LTEwLTI2VDAwOjAwOjAwLjAwMFoiLCJtZXNzYWdlIjp7InJvbGUiOiJhc3Npc3RhbnQiLCJjb250ZW50IjpbeyJ0eXBlIjoidGhpbmtpbmciLCJ0aGlua2luZyI6Ilx1ZDgwMCIsInRoaW5raW5nU2lnbmF0dXJlIjoiXHVkYzAwIn0seyJ0eXBlIjoidGV4dCIsInRleHQiOiJhbnN3ZXIifV0sImFwaSI6Im9wZW5haS1jb21wbGV0aW9ucyIsInByb3ZpZGVyIjoiZml4dHVyZSIsIm1vZGVsIjoiZml4dHVyZSIsInN0b3BSZWFzb24iOiJzdG9wIiwidGltZXN0YW1wIjowfSwib3BhcXVlIjp7Ilx1ZGMwMCI6Ilx1ZDgwMCJ9fQo="},{"id":"low-high","textUnits":[57343],"signatureUnits":[56319],"rawBase64":"eyJ0eXBlIjoic2Vzc2lvbiIsInZlcnNpb24iOjMsImlkIjoiaDAiLCJ0aW1lc3RhbXAiOiIyMDI2LTEwLTI2VDAwOjAwOjAwLjAwMFoiLCJjd2QiOiJDOi9maXh0dXJlIn0KeyJ0eXBlIjoibWVzc2FnZSIsImlkIjoiYSIsInBhcmVudElkIjpudWxsLCJ0aW1lc3RhbXAiOiIyMDI2LTEwLTI2VDAwOjAwOjAwLjAwMFoiLCJtZXNzYWdlIjp7InJvbGUiOiJhc3Npc3RhbnQiLCJjb250ZW50IjpbeyJ0eXBlIjoidGhpbmtpbmciLCJ0aGlua2luZyI6Ilx1ZGZmZiIsInRoaW5raW5nU2lnbmF0dXJlIjoiXHVkYmZmIn0seyJ0eXBlIjoidGV4dCIsInRleHQiOiJhbnN3ZXIifV0sImFwaSI6Im9wZW5haS1jb21wbGV0aW9ucyIsInByb3ZpZGVyIjoiZml4dHVyZSIsIm1vZGVsIjoiZml4dHVyZSIsInN0b3BSZWFzb24iOiJzdG9wIiwidGltZXN0YW1wIjowfSwib3BhcXVlIjp7Ilx1ZGJmZiI6Ilx1ZGZmZiJ9fQo="},{"id":"pair","textUnits":[55296,56320],"signatureUnits":[55357,56898],"rawBase64":"eyJ0eXBlIjoic2Vzc2lvbiIsInZlcnNpb24iOjMsImlkIjoiaDAiLCJ0aW1lc3RhbXAiOiIyMDI2LTEwLTI2VDAwOjAwOjAwLjAwMFoiLCJjd2QiOiJDOi9maXh0dXJlIn0KeyJ0eXBlIjoibWVzc2FnZSIsImlkIjoiYSIsInBhcmVudElkIjpudWxsLCJ0aW1lc3RhbXAiOiIyMDI2LTEwLTI2VDAwOjAwOjAwLjAwMFoiLCJtZXNzYWdlIjp7InJvbGUiOiJhc3Npc3RhbnQiLCJjb250ZW50IjpbeyJ0eXBlIjoidGhpbmtpbmciLCJ0aGlua2luZyI6IvCQgIAiLCJ0aGlua2luZ1NpZ25hdHVyZSI6IvCfmYIifSx7InR5cGUiOiJ0ZXh0IiwidGV4dCI6ImFuc3dlciJ9XSwiYXBpIjoib3BlbmFpLWNvbXBsZXRpb25zIiwicHJvdmlkZXIiOiJmaXh0dXJlIiwibW9kZWwiOiJmaXh0dXJlIiwic3RvcFJlYXNvbiI6InN0b3AiLCJ0aW1lc3RhbXAiOjB9LCJvcGFxdWUiOnsi8J+ZgiI6IvCQgIAifX0K"},{"id":"mixed","textUnits":[65,55296,66,56320,67],"signatureUnits":[55296,55296,56320,56320],"rawBase64":"eyJ0eXBlIjoic2Vzc2lvbiIsInZlcnNpb24iOjMsImlkIjoiaDAiLCJ0aW1lc3RhbXAiOiIyMDI2LTEwLTI2VDAwOjAwOjAwLjAwMFoiLCJjd2QiOiJDOi9maXh0dXJlIn0KeyJ0eXBlIjoibWVzc2FnZSIsImlkIjoiYSIsInBhcmVudElkIjpudWxsLCJ0aW1lc3RhbXAiOiIyMDI2LTEwLTI2VDAwOjAwOjAwLjAwMFoiLCJtZXNzYWdlIjp7InJvbGUiOiJhc3Npc3RhbnQiLCJjb250ZW50IjpbeyJ0eXBlIjoidGhpbmtpbmciLCJ0aGlua2luZyI6IkFcdWQ4MDBCXHVkYzAwQyIsInRoaW5raW5nU2lnbmF0dXJlIjoiXHVkODAw8JCAgFx1ZGMwMCJ9LHsidHlwZSI6InRleHQiLCJ0ZXh0IjoiYW5zd2VyIn1dLCJhcGkiOiJvcGVuYWktY29tcGxldGlvbnMiLCJwcm92aWRlciI6ImZpeHR1cmUiLCJtb2RlbCI6ImZpeHR1cmUiLCJzdG9wUmVhc29uIjoic3RvcCIsInRpbWVzdGFtcCI6MH0sIm9wYXF1ZSI6eyJcdWQ4MDDwkICAXHVkYzAwIjoiQVx1ZDgwMEJcdWRjMDBDIn19Cg=="},{"id":"controls","textUnits":[0,10,13,9,34,92],"signatureUnits":[111,112,97,113,117,101,58,55296],"rawBase64":"eyJ0eXBlIjoic2Vzc2lvbiIsInZlcnNpb24iOjMsImlkIjoiaDAiLCJ0aW1lc3RhbXAiOiIyMDI2LTEwLTI2VDAwOjAwOjAwLjAwMFoiLCJjd2QiOiJDOi9maXh0dXJlIn0KeyJ0eXBlIjoibWVzc2FnZSIsImlkIjoiYSIsInBhcmVudElkIjpudWxsLCJ0aW1lc3RhbXAiOiIyMDI2LTEwLTI2VDAwOjAwOjAwLjAwMFoiLCJtZXNzYWdlIjp7InJvbGUiOiJhc3Npc3RhbnQiLCJjb250ZW50IjpbeyJ0eXBlIjoidGhpbmtpbmciLCJ0aGlua2luZyI6Ilx1MDAwMFxuXHJcdFwiXFwiLCJ0aGlua2luZ1NpZ25hdHVyZSI6Im9wYXF1ZTpcdWQ4MDAifSx7InR5cGUiOiJ0ZXh0IiwidGV4dCI6ImFuc3dlciJ9XSwiYXBpIjoib3BlbmFpLWNvbXBsZXRpb25zIiwicHJvdmlkZXIiOiJmaXh0dXJlIiwibW9kZWwiOiJmaXh0dXJlIiwic3RvcFJlYXNvbiI6InN0b3AiLCJ0aW1lc3RhbXAiOjB9LCJvcGFxdWUiOnsib3BhcXVlOlx1ZDgwMCI6Ilx1MDAwMFxuXHJcdFwiXFwifX0K"},{"id":"empty-signed","textUnits":[],"signatureUnits":[91,123,34,116,121,112,101,34,58,34,114,101,97,115,111,110,105,110,103,46,101,110,99,114,121,112,116,101,100,34,44,34,100,97,116,97,34,58,34,55296,34,125,93],"rawBase64":"eyJ0eXBlIjoic2Vzc2lvbiIsInZlcnNpb24iOjMsImlkIjoiaDAiLCJ0aW1lc3RhbXAiOiIyMDI2LTEwLTI2VDAwOjAwOjAwLjAwMFoiLCJjd2QiOiJDOi9maXh0dXJlIn0KeyJ0eXBlIjoibWVzc2FnZSIsImlkIjoiYSIsInBhcmVudElkIjpudWxsLCJ0aW1lc3RhbXAiOiIyMDI2LTEwLTI2VDAwOjAwOjAwLjAwMFoiLCJtZXNzYWdlIjp7InJvbGUiOiJhc3Npc3RhbnQiLCJjb250ZW50IjpbeyJ0eXBlIjoidGhpbmtpbmciLCJ0aGlua2luZyI6IiIsInRoaW5raW5nU2lnbmF0dXJlIjoiW3tcInR5cGVcIjpcInJlYXNvbmluZy5lbmNyeXB0ZWRcIixcImRhdGFcIjpcIlx1ZDgwMFwifV0ifSx7InR5cGUiOiJ0ZXh0IiwidGV4dCI6ImFuc3dlciJ9XSwiYXBpIjoib3BlbmFpLWNvbXBsZXRpb25zIiwicHJvdmlkZXIiOiJmaXh0dXJlIiwibW9kZWwiOiJmaXh0dXJlIiwic3RvcFJlYXNvbiI6InN0b3AiLCJ0aW1lc3RhbXAiOjB9LCJvcGFxdWUiOnsiW3tcInR5cGVcIjpcInJlYXNvbmluZy5lbmNyeXB0ZWRcIixcImRhdGFcIjpcIlx1ZDgwMFwifV0iOiIifX0K"}]}
;
const Reference = struct {
    rows: []const struct { id: []const u8, textUnits: []const u16, signatureUnits: []const u16, rawBase64: []const u8 },
};

fn fixture() !std.json.Parsed(Reference) {
    return std.json.parseFromSlice(Reference, a, reference, .{ .ignore_unknown_fields = true });
}

fn decoded(alloc: std.mem.Allocator, encoded: []const u8) ![]u8 {
    const bytes = try alloc.alloc(u8, try std.base64.standard.Decoder.calcSizeForSlice(encoded));
    errdefer alloc.free(bytes);
    try std.base64.standard.Decoder.decode(bytes, encoded);
    return bytes;
}

fn units(alloc: std.mem.Allocator, text: []const u8) ![]const u16 {
    var out: std.ArrayList(u16) = .empty;
    errdefer out.deinit(alloc);
    var i: usize = 0;
    while (i < text.len) {
        const n = try std.unicode.utf8ByteSequenceLength(text[i]);
        if (n > text.len - i) return error.InvalidCodecString;
        const s = text[i..][0..n];
        const cp: u21 = if (n == 3 and s[0] == 0xed and s[1] >= 0xa0 and s[1] <= 0xbf and s[2] >= 0x80 and s[2] <= 0xbf)
            0xd000 + (@as(u21, s[1] & 63) << 6) + (s[2] & 63)
        else
            try std.unicode.utf8Decode(s);
        if (cp > 0xffff) {
            try out.append(alloc, @intCast(0xd800 + ((cp - 0x10000) >> 10)));
            try out.append(alloc, @intCast(0xdc00 + ((cp - 0x10000) & 1023)));
        } else try out.append(alloc, @intCast(cp));
        i += n;
    }
    return out.toOwnedSlice(alloc);
}

fn thought(doc: *const pi.Session) std.json.ObjectMap {
    return doc.entries.items[0].messageContent().?.items[0].object;
}

test "H0 existing session parse write reload matches six actual Pi UTF16 rows" {
    var f = try fixture();
    defer f.deinit();
    for (f.value.rows) |row| {
        const raw = try decoded(a, row.rawBase64);
        defer a.free(raw);
        var first = try pi.parseSession(a, raw);
        defer first.deinit();
        const written = try pi.writeSessionAlloc(a, &first);
        defer a.free(written);
        // Node JSON.stringify supplies exact escaping and field-order reference.
        try std.testing.expectEqualStrings(raw, written);
        var loaded = try pi.parseSession(a, written);
        defer loaded.deinit();
        const block = thought(&loaded);
        const text = try units(a, block.get("thinking").?.string);
        defer a.free(text);
        const signature = try units(a, block.get("thinkingSignature").?.string);
        defer a.free(signature);
        try std.testing.expectEqualSlices(u16, row.textUnits, text);
        try std.testing.expectEqualSlices(u16, row.signatureUnits, signature);
    }
}

test "H0 existing session writer escapes newly retained lone values and keys" {
    var f = try fixture();
    defer f.deinit();
    const raw = try decoded(a, f.value.rows[2].rawBase64); // valid scalar pairs on preceding parser
    defer a.free(raw);
    var doc = try pi.parseSession(a, raw);
    defer doc.deinit();
    const content = doc.entries.items[0].obj.getPtr("message").?.object.getPtr("content").?;
    try content.array.items[0].object.put(doc.allocator(), "thinking", .{ .string = "\xed\xa0\x80" });
    try doc.entries.items[0].obj.put(doc.allocator(), "\xed\xb0\x80", .{ .string = "\xed\xa0\x80" });
    const written = try pi.writeSessionAlloc(a, &doc);
    defer a.free(written);
    try std.testing.expect(std.mem.indexOf(u8, written, "\"thinking\":\"\\ud800\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, written, "\"\\udc00\":\"\\ud800\"") != null);
    var loaded = try pi.parseSession(a, written);
    defer loaded.deinit();
    try std.testing.expectEqualStrings("\xed\xa0\x80", thought(&loaded).get("thinking").?.string);
}

const numeric = @import("depth_fixture.zig").header ++
    "{\"type\":\"custom\",\"id\":\"a\",\"parentId\":null,\"customType\":\"opaque\",\"data\":{\"2\":0.000036,\"1\":9007199254740993,\"big\":1e400,\"tiny\":1e-9999,\"negative\":-0,\"__proto__\":{\"opaque\":true}}}\n" ++
    "{\"type\":\"unknown-plugin\",\"id\":\"b\",\"parentId\":null,\"opaque\":{\"inactive\":true,\"value\":2.5000e+03}}\n";

test "H0 session disk write and reopen preserves actual Pi surrogate content" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var f = try fixture();
    defer f.deinit();
    for (f.value.rows) |row| {
        const raw = try decoded(a, row.rawBase64);
        defer a.free(raw);
        try pi.writeSessionFile(tmp.dir, "h0.jsonl", raw);
        var doc = try pi.readSessionFile(a, tmp.dir, "h0.jsonl");
        defer doc.deinit();
        const written = try pi.writeSessionAlloc(a, &doc);
        defer a.free(written);
        try std.testing.expectEqualStrings(raw, written);
    }
}

test "H0 session limits count escaped bytes and admit text beyond argument parser defaults" {
    const value: std.json.Value = .{ .string = "\xed\xa0\x80" };
    try std.testing.expectEqual(@as(usize, 8), try depth.valueSize(value, 0, 8));
    try std.testing.expectError(error.SessionTooLarge, depth.valueSize(value, 0, 7));
    try std.testing.expectError(error.InvalidSessionJson, depth.checkValue(.{ .string = "\xff" }, 0));
    try std.testing.expectError(error.InvalidSessionJson, depth.checkValue(.{ .number_string = "1e+" }, 0));
    var raw: std.Io.Writer.Allocating = .init(a);
    defer raw.deinit();
    try raw.writer.writeAll(@import("depth_fixture.zig").header ++ "{\"type\":\"custom\",\"id\":\"a\",\"parentId\":null,\"customType\":\"opaque\",\"data\":\"");
    try raw.writer.splatByteAll('x', 1024 * 1024 + 17);
    try raw.writer.writeAll("\\ud800\"}\n");
    var doc = try pi.parseSession(a, raw.written());
    defer doc.deinit();
    const written = try pi.writeSessionAlloc(a, &doc);
    defer a.free(written);
    try std.testing.expectEqualStrings(raw.written(), written);
}

test "H0 native event bytes retain public fields and existing sanitization" {
    const schema = @import("schema.zig");
    const event: schema.Event = .{ .data = .{ .text = .{ .text = "native" } } };
    const public = try std.json.Stringify.valueAlloc(a, event, .{});
    defer a.free(public);
    try std.testing.expectEqualStrings("{\"version\":1,\"at_ms\":0,\"name\":null,\"parent\":null,\"state\":null,\"custom\":null,\"data\":{\"text\":{\"text\":\"native\",\"images\":null}}}", public);
    const encoded = try schema.encodeAlloc(a, event);
    defer a.free(encoded);
    try std.testing.expectEqualStrings("{\"version\":1,\"at_ms\":0,\"data\":{\"text\":{\"text\":\"native\"}}}", encoded);
    const sanitized = try schema.encodeAlloc(a, .{ .data = .{ .text = .{ .text = "a\xffb" } } });
    defer a.free(sanitized);
    try std.testing.expectEqualStrings("{\"version\":1,\"at_ms\":0,\"data\":{\"text\":{\"text\":\"a?b\"}}}", sanitized);
}

test "H0 existing raw entries preserve number lexemes order opaque branches and malformed rejection" {
    var doc = try pi.parseSession(a, numeric);
    defer doc.deinit();
    const written = try pi.writeSessionAlloc(a, &doc);
    defer a.free(written);
    try std.testing.expectEqualStrings(numeric, written);
    var loaded = try pi.parseSession(a, written);
    defer loaded.deinit();
    const data = loaded.entries.items[0].field("data").?.object;
    try std.testing.expectEqualStrings("0.000036", data.get("2").?.number_string);
    try std.testing.expectEqualStrings("9007199254740993", data.get("1").?.number_string);
    try std.testing.expectEqualStrings("1e400", data.get("big").?.number_string);
    try std.testing.expectError(error.MalformedSessionLine, pi.parseSession(a, @import("depth_fixture.zig").header ++ "{\"type\":\"custom\",\"id\":\"a\",\"x\":01}\n"));
}

test "H0 existing session depth admits escaped surrogate at limit and rejects over limit" {
    const prefix = "{\"type\":\"custom\",\"id\":\"a\",\"parentId\":null,\"customType\":\"opaque\",\"data\":";
    var raw: std.Io.Writer.Allocating = .init(a);
    defer raw.deinit();
    try raw.writer.writeAll(@import("depth_fixture.zig").header ++ prefix);
    try raw.writer.splatByteAll('[', depth.max_depth - 1);
    try raw.writer.writeAll("\"\\ud800\"");
    try raw.writer.splatByteAll(']', depth.max_depth - 1);
    try raw.writer.writeAll("}\n");
    var exact = try pi.parseSession(a, raw.written());
    defer exact.deinit();
    const written = try pi.writeSessionAlloc(a, &exact);
    defer a.free(written);
    try std.testing.expectEqualStrings(raw.written(), written);
    const too_deep = try @import("depth_fixture.zig").nested(a, 100_000);
    defer a.free(too_deep);
    const disk = try @import("depth_fixture.zig").disk(a, too_deep);
    defer a.free(disk);
    try std.testing.expectError(error.SessionJsonDepthExceeded, pi.parseSession(a, disk));
}

test "H0 existing session surrogate parse write reload propagates every allocation failure" {
    var f = try fixture();
    defer f.deinit();
    const raw = try decoded(a, f.value.rows[0].rawBase64);
    defer a.free(raw);
    try std.testing.checkAllAllocationFailures(a, struct {
        fn check(alloc: std.mem.Allocator, source: []const u8) !void {
            var doc = try pi.parseSession(alloc, source);
            defer doc.deinit();
            const written = try pi.writeSessionAlloc(alloc, &doc);
            defer alloc.free(written);
            var loaded = try pi.parseSession(alloc, written);
            defer loaded.deinit();
            try std.testing.expectEqualStrings("\xed\xa0\x80", thought(&loaded).get("thinking").?.string);
        }
    }.check, .{raw});
}

// Keep the original sweep above unchanged. Force the backing allocator to take
// allocate/copy paths too, independently of the host's resize/remap support.
test "H0c R3 surrogate roundtrip allocation failures survive declined resize and remap" {
    var f = try fixture();
    defer f.deinit();
    const raw = try decoded(a, f.value.rows[0].rawBase64);
    defer a.free(raw);
    var backing = std.testing.FailingAllocator.init(a, .{ .resize_fail_index = 0 });
    try std.testing.checkAllAllocationFailures(backing.allocator(), struct {
        fn check(alloc: std.mem.Allocator, source: []const u8) !void {
            var doc = try pi.parseSession(alloc, source);
            defer doc.deinit();
            const written = try pi.writeSessionAlloc(alloc, &doc);
            defer alloc.free(written);
            var loaded = try pi.parseSession(alloc, written);
            defer loaded.deinit();
            try std.testing.expectEqualStrings("\xed\xa0\x80", thought(&loaded).get("thinking").?.string);
        }
    }.check, .{raw});
}

// The session reader must request the same bytes in the same order whether or
// not the backing allocator can extend a block in place. FailingAllocator
// counts allocations separately from resize/remap, so a reader whose block
// count depends on that support cannot be swept by a fixed failure index.
test "H0c R3 session allocation order does not depend on backing resize support" {
    const Trace = struct {
        const Self = @This();
        const Kind = enum { alloc, resize, remap, free };
        const Op = struct { kind: Kind, len: usize, new_len: usize = 0 };
        backing: std.mem.Allocator,
        decline: bool,
        ops: [256]Op = undefined,
        len: usize = 0,

        fn record(self: *Self, op: Op) void {
            self.ops[self.len] = op;
            self.len += 1;
        }
        fn allocator(self: *Self) std.mem.Allocator {
            return .{ .ptr = self, .vtable = &.{ .alloc = allocate, .resize = resize, .remap = remap, .free = free } };
        }
        fn allocate(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
            const self: *Self = @ptrCast(@alignCast(ctx));
            const result = self.backing.rawAlloc(len, alignment, ret_addr);
            self.record(.{ .kind = .alloc, .len = len });
            return result;
        }
        fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
            const self: *Self = @ptrCast(@alignCast(ctx));
            const result = if (self.decline) false else self.backing.rawResize(memory, alignment, new_len, ret_addr);
            self.record(.{ .kind = .resize, .len = memory.len, .new_len = new_len });
            return result;
        }
        fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
            const self: *Self = @ptrCast(@alignCast(ctx));
            const result = if (self.decline) null else self.backing.rawRemap(memory, alignment, new_len, ret_addr);
            self.record(.{ .kind = .remap, .len = memory.len, .new_len = new_len });
            return result;
        }
        fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
            const self: *Self = @ptrCast(@alignCast(ctx));
            self.backing.rawFree(memory, alignment, ret_addr);
            self.record(.{ .kind = .free, .len = memory.len });
        }
    };
    const Case = struct {
        fn run(alloc: std.mem.Allocator, source: []const u8) !void {
            var doc = try pi.parseSession(alloc, source);
            defer doc.deinit();
            try std.testing.expect(doc.entries.items.len == 4);
        }
    };
    var raw: std.Io.Writer.Allocating = .init(a);
    defer raw.deinit();
    try raw.writer.writeAll("{\"type\":\"session\",\"version\":3,\"id\":\"s\",\"timestamp\":\"t\",\"cwd\":\"c\"}\n");
    for (0..4) |i| {
        try raw.writer.print("{{\"type\":\"custom\",\"id\":\"e{d}\",\"parentId\":null,\"timestamp\":\"t\",\"customType\":\"x\",\"data\":\"", .{i});
        try raw.writer.splatByteAll('a', 700);
        try raw.writer.writeAll("\"}\n");
    }
    var normal: Trace = .{ .backing = a, .decline = false };
    try Case.run(normal.allocator(), raw.written());
    var declined: Trace = .{ .backing = a, .decline = true };
    try Case.run(declined.allocator(), raw.written());
    try std.testing.expectEqual(normal.len, declined.len);
    for (normal.ops[0..normal.len], declined.ops[0..declined.len]) |expected, actual| {
        try std.testing.expectEqual(expected.kind, actual.kind);
        try std.testing.expectEqual(expected.len, actual.len);
        try std.testing.expectEqual(expected.new_len, actual.new_len);
    }
}

// DIAGNOSTIC ONLY. Keep fixture setup and check's body identical to the original
// surrogate allocation sweep. The helper records normal backing growth decisions
// and fails after dumping the first pre-injection divergence to stderr.
test "H0c diag divergent allocation trace" {
    var f = try fixture();
    defer f.deinit();
    const raw = try decoded(a, f.value.rows[0].rawBase64);
    defer a.free(raw);
    try @import("pi_json_diag.zig").checkAllAllocationFailures(a, struct {
        fn check(alloc: std.mem.Allocator, source: []const u8) !void {
            var doc = try pi.parseSession(alloc, source);
            defer doc.deinit();
            const written = try pi.writeSessionAlloc(alloc, &doc);
            defer alloc.free(written);
            var loaded = try pi.parseSession(alloc, written);
            defer loaded.deinit();
            try std.testing.expectEqualStrings("\xed\xa0\x80", thought(&loaded).get("thinking").?.string);
        }
    }.check, .{raw});
}
