//! Session compaction: summarize history to fit context window.
const std = @import("std");
const iog = @import("iog");
const Allocator = std.mem.Allocator;
const schema = @import("schema.zig");
const reader = @import("reader.zig");
const sid_path = @import("path.zig");
const document = @import("document.zig");
const pi = @import("pi_format.zig");
const interop = @import("pi_interop.zig");
const providers = @import("../providers.zig");
const prov_api = @import("../providers/api.zig");
const timing = @import("../providers/deadline.zig");
const summary_types = @import("summary.zig");
const fs_secure = @import("../fs_secure.zig");
const shared = @import("../tools/shared.zig");
const pc = @import("pi_compaction.zig");
const pi_errors = @import("../pi_errors.zig");
const pi_http_error = @import("../providers/pi_http_error.zig");
const log = std.log.scoped(.compact);

test "thinking history compaction cut counts escaped lone high as JSON string" {
    try losslessCutFixture("\\ud800", 1, "u2");
    try losslessCutFixture("\\ud800", 0, "u3");
}

test "thinking history compaction cut counts escaped lone low as JSON string" {
    try losslessCutFixture("\\udfff", 1, "u2");
    try losslessCutFixture("\\udfff", 0, "u3");
}

test "thinking history compaction cut keeps the existing native whole turn boundary" {
    try losslessCutFixture("native", 1, "u2");
    // Exact-equal budget: catches an undercount by one, not only an overcount.
    try losslessCutFixture("native", 0, "u3");
}

fn losslessCutFixture(escaped: []const u8, slack: usize, first_kept: []const u8) !void {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const prefix =
        \\{"type":"session","version":3,"id":"cut","timestamp":"2026-10-26T00:00:00.000Z","cwd":"C:/fixture"}
        \\{"type":"message","id":"u1","parentId":null,"timestamp":"2026-10-26T00:00:00.000Z","message":{"role":"user","content":"first question"}}
        \\{"type":"message","id":"a1","parentId":"u1","timestamp":"2026-10-26T00:00:00.000Z","message":{"role":"assistant","content":[{"type":"text","text":"first answer"}]}}
        \\{"type":"message","id":"u2","parentId":"a1","timestamp":"2026-10-26T00:00:00.000Z","message":{"role":"user","content":"second question"}}
        \\{"type":"message","id":"a2","parentId":"u2","timestamp":"2026-10-26T00:00:00.000Z","message":{"role":"assistant","content":[{"type":"text","text":"second answer"}]}}
        \\
    ;
    const latest_user = "{\"type\":\"message\",\"id\":\"u3\",\"parentId\":\"a2\",\"timestamp\":\"2026-10-26T00:00:00.000Z\",\"message\":{\"role\":\"user\",\"content\":\"latest question\"}}";
    const latest_assistant = try std.mem.concat(alloc, u8, &.{
        "{\"type\":\"message\",\"id\":\"a3\",\"parentId\":\"u3\",\"timestamp\":\"2026-10-26T00:00:00.000Z\",\"message\":{\"role\":\"assistant\",\"content\":[{\"type\":\"text\",\"text\":\"",
        escaped,
        "\"}]},\"opaque\":{\"precise\":0.000036,\"2\":1,\"1\":2}}",
    });
    defer alloc.free(latest_assistant);
    const raw = try std.mem.concat(alloc, u8, &.{ prefix, latest_user, "\n", latest_assistant, "\n" });
    defer alloc.free(raw);
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "cut.jsonl", .data = raw });

    // One byte beyond the newest complete turn must retain the preceding turn.
    // These are actual serialized raw entry bytes, excluding JSONL newlines,
    // rather than a std JSON projection of the decoded WTF-8 Value.
    const budget = latest_user.len + latest_assistant.len + slack;
    var provider = FixedSummaryProvider{};
    const outcome = try compactWithSummary(alloc, tmp.dir, "cut", 4242, .{
        .provider = &provider.provider,
        .model = "m",
        .keep_tail_bytes = budget,
    });
    try std.testing.expect(outcome == .compacted);
    try std.testing.expectEqual(@as(usize, 1), provider.calls);
    var session = try document.load(alloc, tmp.dir, "cut");
    defer session.deinit();
    const marker = session.entries.items[session.entries.items.len - 1];
    try std.testing.expectEqualStrings(first_kept, marker.compactionFirstKeptEntryId().?);
    const after = try readSessionBytes(alloc, tmp.dir, "cut");
    defer alloc.free(after);
    try std.testing.expect(std.mem.startsWith(u8, after, raw));
}

test "compaction retains raw branches and plugin metadata" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const raw =
        \\{"type":"session","version":3,"id":"source","timestamp":"2026-10-20T00:00:00.000Z","cwd":"C:/work","pluginHeader":true}
        \\{"type":"message","id":"u1","parentId":null,"timestamp":"2026-10-20T00:00:00.000Z","message":{"role":"user","content":"first"}}
        \\{"type":"message","id":"a1","parentId":"u1","timestamp":"2026-10-20T00:00:00.000Z","message":{"role":"assistant","content":[{"type":"text","text":"old branch"}]},"unknown":true}
        \\{"type":"custom","id":"p1","parentId":"u1","timestamp":"2026-10-20T00:00:00.000Z","customType":"plugin.state","data":{"value":17}}
        \\
    ;
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "source.jsonl", .data = raw });
    _ = try run(alloc, tmp.dir, "source", 4242);
    var retained = try pi.readSessionFile(alloc, tmp.dir, "source.jsonl");
    defer retained.deinit();
    try std.testing.expectEqual(@as(usize, 3), retained.entries.items.len);
    try std.testing.expect(retained.findEntry("a1") != null);
    try std.testing.expect(retained.findEntry("p1") != null);
    const after = try tmp.dir.readFileAlloc(iog.get(), "source.jsonl", alloc, .limited(8192));
    defer alloc.free(after);
    try std.testing.expect(std.mem.indexOf(u8, after, "\"pluginHeader\":true") != null);
    try std.testing.expect(std.mem.indexOf(u8, after, "\"unknown\":true") != null);
}

test "summarised compaction retains the original document and selected tail" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "source.jsonl", .data = @embedFile("fixtures/pi_session_v3.jsonl") });
    var original = try document.load(alloc, tmp.dir, "source");
    defer original.deinit();
    const before = try pi.writeSessionAlloc(alloc, &original);
    defer alloc.free(before);
    _ = try writeCompacted(alloc, tmp.dir, "source", &original, "fresh summary", "e000000a", 2, 9, 4242, .{});
    var retained = try pi.readSessionFile(alloc, tmp.dir, "source.jsonl");
    defer retained.deinit();
    try std.testing.expectEqual(@as(usize, 13), retained.entries.items.len);
    const after = try readSessionBytes(alloc, tmp.dir, "source");
    defer alloc.free(after);
    try std.testing.expect(std.mem.startsWith(u8, after, before));
    const marker = retained.entries.items[retained.entries.items.len - 1];
    try std.testing.expectEqualStrings("fresh summary", marker.compactionSummary().?);
    try std.testing.expectEqualStrings("e000000c", marker.parentId().?);
    var rdr = try reader.ReplayReader.init(alloc, tmp.dir, "source", .{});
    defer rdr.deinit();
    const a = (try rdr.next()).?;
    try std.testing.expectEqualStrings("fresh summary", a.data.prompt.text);
    const b = (try rdr.next()).?;
    try std.testing.expectEqualStrings("from the extension", b.data.prompt.text);
    const c = (try rdr.next()).?;
    try std.testing.expectEqualStrings("greeting", c.name.?);
    try std.testing.expect((try rdr.next()) == null);
}

test "Pi compaction keeps original raw messages and a standard tail reference" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const raw =
        \\{"type":"session","version":3,"id":"s1","timestamp":"2026-10-20T00:00:00.000Z","cwd":"C:/work","pluginHeader":true}
        \\{"type":"message","id":"u1","parentId":null,"timestamp":"2026-10-20T00:00:00.000Z","message":{"role":"user","content":"old question"}}
        \\{"type":"message","id":"a1","parentId":"u1","timestamp":"2026-10-20T00:00:00.000Z","message":{"role":"assistant","content":[{"type":"text","text":"old answer"}]}}
        \\{"type":"message","id":"abandoned","parentId":"u1","timestamp":"2026-10-20T00:00:00.000Z","message":{"role":"assistant","content":[{"type":"text","text":"other branch"}]},"unknown":true}
        \\{"type":"message","id":"u2","parentId":"a1","timestamp":"2026-10-20T00:00:00.000Z","message":{"role":"user","content":[{"type":"text","text":"keep question"},{"type":"image","data":"YWJj","mimeType":"image/png"}],"userExtra":{"retain":true}}}
        \\{"type":"message","id":"a2","parentId":"u2","timestamp":"2026-10-20T00:00:00.000Z","message":{"role":"assistant","api":"anthropic-messages","provider":"anthropic","model":"raw-model","content":[{"type":"thinking","thinking":"working","thinkingSignature":"opaque-signature"},{"type":"text","text":"keep answer"},{"type":"toolCall","id":"call-1","name":"read","arguments":{"path":"safe"},"opaqueTool":true}],"usage":{"input":1,"output":2,"totalTokens":3},"stopReason":"toolUse","providerMetadata":{"opaque":true}}}
        \\{"type":"message","id":"t2","parentId":"a2","timestamp":"2026-10-20T00:00:00.000Z","message":{"role":"toolResult","toolCallId":"call-1","toolName":"read","content":[{"type":"text","text":"result"}],"isError":false,"toolExtra":17}}
        \\{"type":"custom","id":"p2","parentId":"t2","timestamp":"2026-10-20T00:00:00.000Z","customType":"plugin.state","data":{"value":17}}
        \\{"type":"label","id":"l2","parentId":"p2","timestamp":"2026-10-20T00:00:00.000Z","targetId":"a2","label":"saved"}
        \\
    ;
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "s1.jsonl", .data = raw });
    var original = try document.load(alloc, tmp.dir, "s1");
    defer original.deinit();
    const before = try pi.writeSessionAlloc(alloc, &original);
    defer alloc.free(before);
    var provider = FixedSummaryProvider{};
    const outcome = try compactWithSummary(alloc, tmp.dir, "s1", 4242, .{ .provider = &provider.provider, .model = "m", .keep_tail_bytes = 1 });
    try std.testing.expect(outcome == .compacted);
    var session = try document.load(alloc, tmp.dir, "s1");
    defer session.deinit();
    const marker = session.entries.items[session.entries.items.len - 1];
    try std.testing.expectEqualStrings("u2", marker.compactionFirstKeptEntryId() orelse return error.TestUnexpectedResult);
    // The legacy field is gone from the format: pz never writes one.
    try std.testing.expect(marker.field("retainedTail") == null);
    const context = try pi.buildContextEntries(alloc, &session, null);
    defer alloc.free(context);
    try std.testing.expectEqual(@as(usize, 6), context.len);
    try std.testing.expectEqualStrings("u2", context[1].id().?);
    try std.testing.expectEqualStrings("a2", context[2].id().?);
    const assistant = context[2].messageObject().?;
    try std.testing.expectEqualStrings("anthropic-messages", assistant.get("api").?.string);
    try std.testing.expectEqualStrings("anthropic", assistant.get("provider").?.string);
    try std.testing.expectEqualStrings("raw-model", assistant.get("model").?.string);
    try std.testing.expectEqualStrings("opaque-signature", context[2].messageContent().?.items[0].object.get("thinkingSignature").?.string);
    try std.testing.expect(assistant.get("providerMetadata").?.object.get("opaque").?.bool);
    const after = try readSessionBytes(alloc, tmp.dir, "s1");
    defer alloc.free(after);
    try std.testing.expect(std.mem.startsWith(u8, after, before));
    const events = try interop.importEvents(alloc, &session);
    defer interop.freeEvents(alloc, events);
    try std.testing.expectEqualStrings("## Goal\nShip it.", events[0].data.prompt.text);
    try std.testing.expectEqualStrings("keep question", events[1].data.prompt.text);
    try std.testing.expectEqual(@as(usize, 1), events[1].data.prompt.images.?.len);
    var env = try iog.environMap(alloc);
    defer env.deinit();
    // Explicit test artifact for the real Pi-reader integration probe.
    if (env.get("PZ_SESSION_COMPAT_DIR")) |out_path| {
        var out_dir = try iog.cwd().openDir(iog.get(), out_path, .{});
        defer out_dir.close(iog.get());
        try out_dir.writeFile(iog.get(), .{ .sub_path = "raw-tail-compacted.jsonl", .data = after });
    }
}

test "Pi compaction checkpoint publication does not depend on a sidecar" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeCompactionFixture(alloc, tmp.dir, "s1", "tail question", "tail answer");
    try tmp.dir.createDir(iog.get(), "s1.compact.json", .default_dir);
    var provider = FixedSummaryProvider{};
    const outcome = try compactWithSummary(alloc, tmp.dir, "s1", 4242, .{ .provider = &provider.provider, .model = "m", .keep_tail_bytes = 1 });
    try std.testing.expect(outcome == .compacted);
    const checkpoint = (try loadCheckpoint(alloc, tmp.dir, "s1")) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(outcome.compacted.checkpoint.out_bytes, checkpoint.out_bytes);
    try std.testing.expectEqual(outcome.compacted.checkpoint.compacted_at_ms, checkpoint.compacted_at_ms);
    var session = try document.load(alloc, tmp.dir, "s1");
    defer session.deinit();
    try document.appendEvents(&session, &.{
        .{ .at_ms = 5, .data = .{ .prompt = .{ .text = "later question" } } },
        .{ .at_ms = 6, .data = .{ .text = .{ .text = "later answer" } } },
    });
    try document.save(alloc, tmp.dir, "s1", &session);
    const after_append = (try loadCheckpoint(alloc, tmp.dir, "s1")).?;
    try std.testing.expectEqual(checkpoint.out_bytes, after_append.out_bytes);
    try std.testing.expectEqual(checkpoint.compacted_at_ms, after_append.compacted_at_ms);
    try std.testing.expect(after_append.out_bytes < try sessionBytes(alloc, tmp.dir, "s1"));
}

test "Pi compaction excludes native events whose batch spans the raw cut" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var session = try document.init(alloc, "s1");
    defer session.deinit();
    try document.appendEvents(&session, &.{
        .{ .at_ms = 1, .data = .{ .prompt = .{ .text = "old question" } } },
        .{ .at_ms = 2, .data = .{ .text = .{ .text = "old answer" } } },
        .{ .at_ms = 3, .data = .{ .prompt = .{ .text = "keep question" } } },
        .{ .at_ms = 4, .data = .{ .text = .{ .text = "keep answer" } } },
    });
    try document.saveExclusive(alloc, tmp.dir, "s1", &session);
    var provider = FixedSummaryProvider{};
    const outcome = try compactWithSummary(alloc, tmp.dir, "s1", 4242, .{ .provider = &provider.provider, .model = "m", .keep_tail_bytes = 1 });
    try std.testing.expect(outcome == .compacted);
    var retained = try document.load(alloc, tmp.dir, "s1");
    defer retained.deinit();
    const events = try interop.importEvents(alloc, &retained);
    defer interop.freeEvents(alloc, events);
    try std.testing.expectEqual(@as(usize, 3), events.len);
    try std.testing.expectEqualStrings("## Goal\nShip it.", events[0].data.prompt.text);
    try std.testing.expectEqualStrings("keep question", events[1].data.prompt.text);
    try std.testing.expectEqualStrings("keep answer", events[2].data.text.text);
    try std.testing.expectEqual(@as(usize, 6), retained.entries.items.len);
}

test "Pi compaction allocation failures preserve the source" {
    const base = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeCompactionFixture(base, tmp.dir, "s1", "keep question", "keep answer");
    const before = try readSessionBytes(base, tmp.dir, "s1");
    defer base.free(before);
    // Keep SafeAllocator remap/bucket state out of the allocation count.
    var stable = std.testing.FailingAllocator.init(base, .{ .resize_fail_index = 0 });
    try std.testing.checkAllAllocationFailures(stable.allocator(), struct {
        fn run(alloc: Allocator, dir: std.Io.Dir, source: []const u8) !void {
            try dir.writeFile(iog.get(), .{ .sub_path = "s1.jsonl", .data = source });
            var provider = FixedSummaryProvider{};
            const outcome = compactWithSummary(alloc, dir, "s1", 4242, .{ .provider = &provider.provider, .model = "m", .keep_tail_bytes = 1 }) catch |err| {
                const after = try readSessionBytes(std.testing.allocator, dir, "s1");
                defer std.testing.allocator.free(after);
                try std.testing.expectEqualStrings(source, after);
                return err;
            };
            try std.testing.expect(outcome == .compacted);
        }
    }.run, .{ tmp.dir, before });
}

test "Pi compaction keeps a turn crossing the previous checkpoint intact" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeCompactionFixture(alloc, tmp.dir, "s1", "keep question", "keep answer");
    var provider = FixedSummaryProvider{};
    _ = try compactWithSummary(alloc, tmp.dir, "s1", 4242, .{ .provider = &provider.provider, .model = "m", .keep_tail_bytes = 1 });
    var session = try document.load(alloc, tmp.dir, "s1");
    defer session.deinit();
    try document.appendEvents(&session, &.{.{ .data = .{ .text = .{ .text = "continued answer" } } }});
    try document.save(alloc, tmp.dir, "s1", &session);
    const before = try readSessionBytes(alloc, tmp.dir, "s1");
    defer alloc.free(before);
    var never = NeverAskedProvider{};
    const outcome = try compactWithSummary(alloc, tmp.dir, "s1", 5252, .{ .provider = &never.provider, .model = "m", .keep_tail_bytes = 1 });
    try std.testing.expect(outcome == .nothing_to_summarize);
    const after = try readSessionBytes(alloc, tmp.dir, "s1");
    defer alloc.free(after);
    try std.testing.expectEqualStrings(before, after);
}

pub const checkpoint_version: u16 = 1;

pub const Checkpoint = struct {
    version: u16 = checkpoint_version,
    in_lines: u64 = 0,
    out_lines: u64 = 0,
    in_bytes: u64 = 0,
    out_bytes: u64 = 0,
    compacted_at_ms: i64 = 0,
};

/// Validate and measure the current document without rewriting its history.
pub fn run(
    alloc: std.mem.Allocator,
    dir: std.Io.Dir,
    sid: []const u8,
    compacted_at_ms: i64,
) !Checkpoint {
    var session = try document.load(alloc, dir, sid);
    defer session.deinit();
    const events = try interop.importEvents(alloc, &session);
    defer interop.freeEvents(alloc, events);
    const bytes = try sessionBytes(alloc, dir, sid);
    return .{
        .in_lines = events.len,
        .out_lines = events.len,
        .in_bytes = bytes,
        .out_bytes = bytes,
        .compacted_at_ms = compacted_at_ms,
    };
}

/// A checkpoint is part of its compaction entry, so it cannot fail to publish
/// after the context has changed. Ignore sidecars: the document is authoritative.
pub fn loadCheckpoint(
    alloc: std.mem.Allocator,
    dir: std.Io.Dir,
    sid: []const u8,
) !?Checkpoint {
    var session = document.load(alloc, dir, sid) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    defer session.deinit();
    var current = document.leaf(&session);
    var visited: usize = 0;
    while (current) |id| {
        if (visited >= session.entries.items.len) return error.CyclicParentGraph;
        visited += 1;
        const index = session.by_id.get(id) orelse return error.MissingParent;
        const entry = &session.entries.items[index];
        current = entry.parentId();
        if (entry.kind != .compaction) continue;
        const details = entry.field("details") orelse continue;
        if (details != .object) continue;
        const pz = details.object.get("pz") orelse continue;
        if (pz != .object) return error.MalformedCheckpoint;
        const value = pz.object.get("checkpoint") orelse continue;
        const raw = try std.json.Stringify.valueAlloc(alloc, value, .{});
        defer alloc.free(raw);
        const parsed = try std.json.parseFromSlice(Checkpoint, alloc, raw, .{});
        defer parsed.deinit();
        var ck = parsed.value;
        if (ck.version != checkpoint_version) return error.UnsupportedCheckpointVersion;
        // out_bytes is derived to avoid a self-referential serialized byte count.
        // Restrict the view to its publication point even after later appends.
        var at_compaction = session;
        at_compaction.entries.items = session.entries.items[0 .. index + 1];
        // Publication ends at this entry, even if only blank lines were added
        // afterwards (then there is no later entry to establish tail provenance).
        at_compaction.original_tail = "";
        const bytes = try pi.writeSessionAlloc(alloc, &at_compaction);
        defer alloc.free(bytes);
        ck.out_bytes = bytes.len;
        return ck;
    }
    return null;
}

fn collectSemanticJson(
    alloc: std.mem.Allocator,
    dir: std.Io.Dir,
    sid: []const u8,
) ![][]u8 {
    var rdr = try reader.ReplayReader.init(alloc, dir, sid, .{});
    defer rdr.deinit();

    var out: std.ArrayListUnmanaged([]u8) = .empty;
    errdefer {
        for (out.items) |item| alloc.free(item);
        out.deinit(alloc);
    }

    while (try rdr.next()) |ev| {
        if (ev.data == .noop) continue;
        const raw = try schema.encodeAlloc(alloc, ev);
        try out.append(alloc, raw);
    }

    return try out.toOwnedSlice(alloc);
}

fn freeJsonSlice(alloc: std.mem.Allocator, rows: [][]u8) void {
    for (rows) |row| alloc.free(row);
    alloc.free(rows);
}

pub const GeneratedSummary = struct {
    req: summary_types.SummaryReq,
    file_ops: ?[]const u8,
    event_jsons: [][]u8,
};

pub fn generateSummary(alloc: Allocator, events: []const schema.Event) !?GeneratedSummary {
    if (events.len == 0) return null;

    var jsons: std.ArrayListUnmanaged([]u8) = .empty;
    errdefer {
        for (jsons.items) |j| alloc.free(j);
        jsons.deinit(alloc);
    }

    for (events) |ev| {
        if (ev.data == .noop) continue;
        if (ev.isBashExecution() and ev.data.tool_result.bash.?.exclude_from_context) continue;
        const raw = try schema.encodeAlloc(alloc, ev);
        defer alloc.free(raw);
        const wrapped = try prov_api.wrapUntrustedNamed(alloc, "session-event", @tagName(ev.data), raw);
        errdefer alloc.free(wrapped);
        try jsons.append(alloc, wrapped);
    }

    if (jsons.items.len == 0) {
        jsons.deinit(alloc);
        return null;
    }

    const owned = try jsons.toOwnedSlice(alloc);
    errdefer {
        for (owned) |j| alloc.free(j);
        alloc.free(owned);
    }

    const fops = blk: {
        const raw = try formatFileOps(alloc, events);
        if (raw) |text| {
            defer alloc.free(text);
            break :blk try prov_api.wrapUntrusted(alloc, "file-ops", text);
        }
        break :blk null;
    };

    const const_jsons: []const []const u8 = @as([*]const []const u8, @ptrCast(owned.ptr))[0..owned.len];

    return .{
        .req = .{
            .events_json = const_jsons,
            .file_ops = fops,
        },
        .file_ops = fops,
        .event_jsons = owned,
    };
}

pub fn freeGeneratedSummary(alloc: Allocator, summary: GeneratedSummary) void {
    if (summary.file_ops) |fo| alloc.free(fo);
    for (summary.event_jsons) |j| alloc.free(j);
    alloc.free(summary.event_jsons);
}

pub fn escapeXml(alloc: std.mem.Allocator, input: []const u8) ![]u8 {
    var len: usize = 0;
    for (input) |c| {
        len += switch (c) {
            '&' => 5, // &amp;
            '<' => 4, // &lt;
            '>' => 4, // &gt;
            '"' => 6, // &quot;
            '\'' => 6, // &apos;
            else => 1,
        };
    }

    const buf = try alloc.alloc(u8, len);
    var i: usize = 0;
    for (input) |c| {
        switch (c) {
            '&' => {
                @memcpy(buf[i..][0..5], "&amp;");
                i += 5;
            },
            '<' => {
                @memcpy(buf[i..][0..4], "&lt;");
                i += 4;
            },
            '>' => {
                @memcpy(buf[i..][0..4], "&gt;");
                i += 4;
            },
            '"' => {
                @memcpy(buf[i..][0..6], "&quot;");
                i += 6;
            },
            '\'' => {
                @memcpy(buf[i..][0..6], "&apos;");
                i += 6;
            },
            else => {
                buf[i] = c;
                i += 1;
            },
        }
    }
    return buf;
}

// -- File operations extraction (F1) --

const FileOps = struct {
    read: []const []const u8,
    modified: []const []const u8,
};

const read_tools = [_][]const u8{ "read", "grep", "find", "ls" };
const write_tools = [_][]const u8{ "write", "edit" };

fn isToolKind(name: []const u8, comptime table: []const []const u8) bool {
    inline for (table) |t| {
        if (std.mem.eql(u8, name, t)) return true;
    }
    return false;
}

fn extractPath(alloc: std.mem.Allocator, args: []const u8) !?[]const u8 {
    const parsed = std.json.parseFromSlice(
        struct { path: ?[]const u8 = null, file_path: ?[]const u8 = null },
        alloc,
        args,
        .{ .allocate = .alloc_always },
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null, // JSON parse failure
    };
    defer parsed.deinit();
    const p = parsed.value.path orelse parsed.value.file_path orelse return null;
    if (p.len == 0) return null;
    return try alloc.dupe(u8, p);
}

/// Extract read and modified file paths from tool_call events.
/// Files appearing in both read and write are placed only in modified.
fn extractFileOps(alloc: std.mem.Allocator, events: []const schema.Event) !?FileOps {
    var read_set: std.StringArrayHashMapUnmanaged(void) = .empty;
    defer {
        for (read_set.keys()) |k| alloc.free(k);
        read_set.deinit(alloc);
    }
    var mod_set: std.StringArrayHashMapUnmanaged(void) = .empty;
    defer {
        for (mod_set.keys()) |k| alloc.free(k);
        mod_set.deinit(alloc);
    }

    var skipped: usize = 0;
    for (events) |ev| {
        const tc = switch (ev.data) {
            .tool_call => |tc| tc,
            else => {
                skipped += 1;
                continue;
            },
        };
        const p = try extractPath(alloc, tc.args) orelse continue;
        if (isToolKind(tc.name, &write_tools)) {
            if (read_set.fetchOrderedRemove(p)) |kv| {
                alloc.free(kv.key);
            }
            const gop = try mod_set.getOrPut(alloc, p);
            if (gop.found_existing) alloc.free(p);
        } else if (isToolKind(tc.name, &read_tools)) {
            if (mod_set.contains(p)) {
                alloc.free(p);
                continue;
            }
            const gop = try read_set.getOrPut(alloc, p);
            if (gop.found_existing) alloc.free(p);
        } else {
            alloc.free(p);
        }
    }
    if (skipped > 0) log.debug("extractFileOps: skipped {d} non-tool_call events", .{skipped});

    if (read_set.count() == 0 and mod_set.count() == 0) return null;

    // Transfer ownership to caller
    const r = try alloc.dupe([]const u8, read_set.keys());
    errdefer alloc.free(r);
    read_set.clearRetainingCapacity();
    std.sort.pdq([]const u8, r, {}, lessPath);

    const m = try alloc.dupe([]const u8, mod_set.keys());
    errdefer alloc.free(m);
    mod_set.clearRetainingCapacity();
    std.sort.pdq([]const u8, m, {}, lessPath);

    return FileOps{ .read = r, .modified = m };
}

fn lessPath(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.order(u8, a, b) == .lt;
}

fn freeFileOps(alloc: std.mem.Allocator, ops: FileOps) void {
    for (ops.read) |p| alloc.free(p);
    alloc.free(ops.read);
    for (ops.modified) |p| alloc.free(p);
    alloc.free(ops.modified);
}

// .off: summarization is mechanical; thinking tokens waste output budget
/// Format file operations as XML-style tags for compaction summaries.
/// Returns null if no file operations found.
pub fn formatFileOps(alloc: std.mem.Allocator, events: []const schema.Event) !?[]const u8 {
    const ops = try extractFileOps(alloc, events) orelse return null;
    defer freeFileOps(alloc, ops);

    var buf: std.ArrayListUnmanaged(u8) = .empty;
    errdefer buf.deinit(alloc);

    if (ops.read.len > 0) {
        try buf.appendSlice(alloc, "<read-files>\n");
        for (ops.read) |p| {
            try buf.appendSlice(alloc, p);
            try buf.append(alloc, '\n');
        }
        try buf.appendSlice(alloc, "</read-files>\n");
    }
    if (ops.modified.len > 0) {
        try buf.appendSlice(alloc, "<modified-files>\n");
        for (ops.modified) |p| {
            try buf.appendSlice(alloc, p);
            try buf.append(alloc, '\n');
        }
        try buf.appendSlice(alloc, "</modified-files>\n");
    }

    return try buf.toOwnedSlice(alloc);
}

pub fn appendFileOpsFooter(
    alloc: std.mem.Allocator,
    summary: []const u8,
    events: []const schema.Event,
) ![]u8 {
    const footer = try formatFileOps(alloc, events);
    if (footer == null) return try alloc.dupe(u8, summary);
    defer alloc.free(footer.?);

    if (summary.len == 0) return try alloc.dupe(u8, footer.?);
    return try std.fmt.allocPrint(alloc, "{s}\n\n{s}", .{ summary, footer.? });
}

const summary_conv_open = "<conversation>\n";
const summary_conv_close = "\n</conversation>";
const summary_chunk_sep = "\n\n";

const SummaryCall = struct {
    req: providers.Request,
    msgs: []providers.Msg,
    prompt: []u8,
    meta: summary_types.SummaryMeta,
};

fn freeSummaryCall(alloc: std.mem.Allocator, call: SummaryCall) void {
    alloc.free(call.prompt);
    alloc.free(call.msgs[0].parts.ptr[0..3]);
    alloc.free(call.msgs);
}

fn pushTextMeta(meta: *summary_types.SummaryMeta, text: []const u8) void {
    meta.input_bytes = shared.satAdd(u64, meta.input_bytes, text.len);
    // Exact provider tokenizers vary; byte count is a deterministic upper bound.
    meta.input_tokens = shared.satAdd(u32, meta.input_tokens, text.len);
}

fn clampCount(n: usize) u32 {
    return if (n > std.math.maxInt(u32)) std.math.maxInt(u32) else @intCast(n);
}

fn summaryInputMeta(events_json: []const []const u8, file_ops: ?[]const u8, budget: summary_types.SummaryBudget) summary_types.SummaryMeta {
    var meta = summary_types.SummaryMeta{
        .max_bytes = budget.max_bytes,
        .max_input_tokens = budget.max_input_tokens,
        .kept_events = clampCount(events_json.len),
        .dropped_events = 0,
    };

    pushTextMeta(&meta, prov_api.prompt_guard);
    pushTextMeta(&meta, summary_types.system_prompt);
    pushTextMeta(&meta, summary_conv_open);
    for (events_json, 0..) |ev, i| {
        if (i != 0) pushTextMeta(&meta, summary_chunk_sep);
        pushTextMeta(&meta, ev);
    }
    pushTextMeta(&meta, summary_conv_close);
    if (file_ops) |footer| {
        pushTextMeta(&meta, summary_chunk_sep);
        pushTextMeta(&meta, footer);
    }
    pushTextMeta(&meta, summary_chunk_sep);
    pushTextMeta(&meta, summary_types.prompt);
    return meta;
}

fn metaWithinBudget(meta: summary_types.SummaryMeta) bool {
    return meta.input_bytes <= meta.max_bytes and meta.input_tokens <= meta.max_input_tokens;
}

fn fitSummaryReq(req: summary_types.SummaryReq) summary_types.SummaryReq {
    var out = req;
    const full = summaryInputMeta(req.events_json, req.file_ops, req.budget);
    if (metaWithinBudget(full)) {
        out.meta = full;
        return out;
    }

    var keep_start = req.events_json.len;
    var keep_len: usize = 0;
    while (keep_start > 0) {
        const next_start = keep_start - 1;
        const meta = summaryInputMeta(req.events_json[next_start..], req.file_ops, req.budget);
        if (metaWithinBudget(meta)) {
            keep_start = next_start;
            keep_len = req.events_json.len - next_start;
            break;
        }
        keep_start = next_start;
    }

    if (keep_len == 0) {
        out.events_json = req.events_json[req.events_json.len..];
        out.meta = summary_types.SummaryMeta{
            .outcome = .over_budget,
            .input_bytes = full.input_bytes,
            .input_tokens = full.input_tokens,
            .max_bytes = req.budget.max_bytes,
            .max_input_tokens = req.budget.max_input_tokens,
            .kept_events = 0,
            .dropped_events = clampCount(req.events_json.len),
        };
        return out;
    }

    out.events_json = req.events_json[keep_start..];
    out.meta = summaryInputMeta(out.events_json, req.file_ops, req.budget);
    out.meta.outcome = .scaled;
    out.meta.kept_events = clampCount(out.events_json.len);
    out.meta.dropped_events = clampCount(req.events_json.len - out.events_json.len);
    return out;
}

fn buildSummaryPromptAlloc(
    alloc: std.mem.Allocator,
    req: summary_types.SummaryReq,
) ![]u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(alloc);

    try out.appendSlice(alloc, summary_conv_open);
    for (req.events_json, 0..) |ev, i| {
        if (i != 0) try out.appendSlice(alloc, summary_chunk_sep);
        try out.appendSlice(alloc, ev);
    }
    try out.appendSlice(alloc, summary_conv_close);
    if (req.file_ops) |footer| {
        try out.appendSlice(alloc, summary_chunk_sep);
        try out.appendSlice(alloc, footer);
    }
    try out.appendSlice(alloc, summary_chunk_sep);
    try out.appendSlice(alloc, summary_types.prompt);
    return try out.toOwnedSlice(alloc);
}

fn buildSummaryCall(
    alloc: std.mem.Allocator,
    model: []const u8,
    req: summary_types.SummaryReq,
) !SummaryCall {
    const fit_req = fitSummaryReq(req);
    if (fit_req.meta.outcome == .over_budget) return error.SummaryInputOverBudget;

    const prompt = try buildSummaryPromptAlloc(alloc, fit_req);
    errdefer alloc.free(prompt);

    const msgs = try alloc.alloc(providers.Msg, 2);
    errdefer alloc.free(msgs);
    const parts = try alloc.alloc(providers.Part, 3);
    errdefer alloc.free(parts);

    parts[0] = .{ .text = prov_api.prompt_guard };
    parts[1] = .{ .text = summary_types.system_prompt };
    parts[2] = .{ .text = prompt };
    msgs[0] = .{ .role = .system, .parts = parts[0..2] };
    msgs[1] = .{ .role = .user, .parts = parts[2..3] };

    return .{
        .req = .{
            .model = model,
            .msgs = msgs,
            .tools = &.{},
            .opts = .{
                .max_out = fit_req.max_tokens,
                .thinking = .off,
            },
        },
        .msgs = msgs,
        .prompt = prompt,
        .meta = fit_req.meta,
    };
}

fn checkSummaryRead(control: SummaryControl, deadline: *timing.Deadline) !void {
    try control.checkCanceled();
    if (deadline.expired()) return if (deadline.idleExpired()) error.SummaryIdleTimeout else error.SummaryTimedOut;
}

fn collectSummaryText(
    alloc: std.mem.Allocator,
    provider: *providers.Provider,
    req: providers.Request,
    control: SummaryControl,
) ![]u8 {
    const interrupt = control.interrupt;
    try control.checkCanceled();
    var deadline: timing.Deadline = .{};
    try deadline.begin(interrupt.provider_retry.timeout_ms, control.idle_ms, control.request_clock, interrupt.slot, interrupt.cancel);
    var opened: ?*prov_api.Stream = null;
    defer {
        deadline.end();
        if (interrupt.slot) |slot| slot.set(null);
        if (opened) |stream| stream.deinit();
    }
    const stream = deadline.open(provider, req, .{
        .slot = deadline.slot,
        .cancel = deadline.poll(),
        .provider_retry = interrupt.provider_retry,
    }) catch |err| {
        try checkSummaryRead(control, &deadline);
        return err;
    };
    opened = stream;
    if (deadline.slot) |slot| slot.set(stream.aborter());

    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(alloc);
    while (true) {
        try checkSummaryRead(control, &deadline);
        const read = deadline.next(stream);
        try checkSummaryRead(control, &deadline);
        const ev = try read orelse break;
        switch (ev) {
            .text => |text| {
                deadline.streaming();
                try out.appendSlice(alloc, text);
            },
            .stop => |stop| if (stop.reason != .done) return error.SummaryFailed,
            .err, .tool_call, .tool_result => return error.SummaryFailed,
            .thinking => deadline.streaming(),
            .usage => {},
        }
    }
    return try out.toOwnedSlice(alloc);
}

pub fn generateSummaryWithProvider(
    alloc: std.mem.Allocator,
    provider: *providers.Provider,
    model: []const u8,
    events: []const schema.Event,
    budget: ?summary_types.SummaryBudget,
) !?summary_types.SummaryResult {
    const generated = (try generateSummary(alloc, events)) orelse return null;
    defer freeGeneratedSummary(alloc, generated);

    return try summarizeWithProvider(alloc, provider, model, events, generated, budget orelse generated.req.budget, null, .{});
}

/// Ask the provider for the summary of `events`.
///
/// The summary request carries the whole span, so the caller decides the
/// budget it has to fit in.
fn summarizeWithProvider(
    alloc: std.mem.Allocator,
    provider: *providers.Provider,
    model: []const u8,
    events: []const schema.Event,
    generated: GeneratedSummary,
    budget: summary_types.SummaryBudget,
    provider_label: ?[]const u8,
    control: SummaryControl,
) !summary_types.SummaryResult {
    var req = generated.req;
    req.budget = budget;

    const call = try buildSummaryCall(alloc, model, req);
    defer freeSummaryCall(alloc, call);

    var request = call.req;
    request.provider = provider_label;
    const text = try collectSummaryText(alloc, provider, request, control);
    defer alloc.free(text);

    const trimmed = std.mem.trim(u8, text, " \n\t");
    if (trimmed.len == 0) return error.SummaryFailed;

    const summary = try appendFileOpsFooter(alloc, trimmed, events);
    return .{
        .summary = summary,
        .meta = call.meta,
    };
}

// -- Summarised compaction --

/// How many bytes of the newest events a compaction keeps verbatim.
///
/// The tail is the part of the conversation the model still needs in full.
/// Everything before it is replaced by the summary.
pub const default_keep_tail_bytes: u64 = 80 * 1024;

/// What a summarised compaction needs.
pub const SummaryCompactOptions = struct {
    control: SummaryControl = .{},
    provider_label: ?[]const u8 = null,
    /// The provider that writes the summary. It is called with thinking off.
    provider: *providers.Provider,
    /// The model that writes the summary.
    model: []const u8,
    /// The budget of the summary request. Null means the budget follows the
    /// size of the summarised span: the request carries the whole span, and
    /// the provider's own context window is the real limit.
    budget: ?summary_types.SummaryBudget = null,
    /// How many bytes of the newest events are kept verbatim.
    keep_tail_bytes: u64 = default_keep_tail_bytes,
};

/// What a summarised compaction did.
pub const SummaryCompactStats = struct {
    /// What the session holds after the compaction.
    shape: summary_types.CompactionShape,
    /// The events the summary replaced.
    summarised_events: u32,
    /// The events that were kept verbatim.
    kept_events: u32,
    /// The metadata of the summary request.
    meta: summary_types.SummaryMeta,
    /// The checkpoint of the compaction.
    checkpoint: Checkpoint,
};

/// The outcome of a summarised compaction.
pub const SummaryCompactRun = union(enum) {
    /// The session was rewritten: the summary and the retained tail.
    compacted: SummaryCompactStats,
    /// The summary did not fit the budget. The session was not touched.
    stopped: summary_types.SummaryMeta,
    /// There was nothing old enough to summarise. The session was not
    /// touched; the stats say so.
    nothing_to_summarize: SummaryCompactStats,
};

fn freeAllEvents(alloc: Allocator, events: []schema.Event) void {
    for (events) |ev| ev.free(alloc);
    alloc.free(events);
}

/// Select a whole original user turn. Counting the raw message representation
/// includes images, signatures and tool blocks instead of splitting a projected
/// assistant message into independently retained events.
fn findCutPoint(context: []const pi.Entry, keep_tail_bytes: u64) !?usize {
    var bytes: u64 = 0;
    var i = context.len;
    while (i > 0) {
        i -= 1;
        const entry = &context[i];
        switch (entry.kind) {
            .message, .custom_message, .branch_summary, .compaction => {
                const depth = @import("json_depth.zig");
                bytes +|= try depth.valueSize(.{ .object = entry.obj }, 0, depth.max_bytes);
            },
            else => {},
        }
        if (entry.kind != .message or !std.mem.eql(u8, entry.messageRole() orelse "", "user")) continue;
        if (bytes < keep_tail_bytes) continue;
        return if (i > 0) i else null;
    }
    return null;
}

/// The size of the session file.
fn sessionBytes(alloc: Allocator, dir: std.Io.Dir, sid: []const u8) !u64 {
    const src_path = try sid_path.sidJsonlAlloc(alloc, sid);
    defer alloc.free(src_path);

    const file = try fs_secure.openConfined(dir, src_path, .{ .mode = .read_only });
    defer file.close(iog.get());
    return try file.length(iog.get());
}

/// The metadata of a summary request that does not fit the budget.
fn overBudgetMeta(generated: GeneratedSummary, budget: summary_types.SummaryBudget) summary_types.SummaryMeta {
    var req = generated.req;
    req.budget = budget;
    var meta = fitSummaryReq(req).meta;
    if (meta.outcome != .over_budget) meta.outcome = .over_budget;
    return meta;
}

/// The stats of a session that was not compacted: nothing in it was old
/// enough to summarise.
fn nothingToSummarize(
    alloc: Allocator,
    dir: std.Io.Dir,
    sid: []const u8,
    events: usize,
    now_ms: i64,
) !SummaryCompactStats {
    const bytes = try sessionBytes(alloc, dir, sid);
    return .{
        .shape = .latest,
        .summarised_events = 0,
        .kept_events = clampCount(events),
        .meta = .{},
        .checkpoint = .{
            .in_lines = events,
            .out_lines = events,
            .in_bytes = bytes,
            .out_bytes = bytes,
            .compacted_at_ms = now_ms,
        },
    };
}

/// Append a standard Pi compaction pointing at the existing raw tail. The
/// source fingerprint covers both summary generation and checkpoint publication.
fn writeCompacted(
    alloc: Allocator,
    dir: std.Io.Dir,
    sid: []const u8,
    session: *pi.Session,
    summary: []const u8,
    first_kept_id: []const u8,
    kept_events: usize,
    in_lines: usize,
    now_ms: i64,
    control: SummaryControl,
) !Checkpoint {
    var ck = Checkpoint{
        .in_lines = @intCast(in_lines),
        .out_lines = kept_events + 1,
        .in_bytes = try sessionBytes(alloc, dir, sid),
        .compacted_at_ms = now_ms,
    };
    const stamp = pi.isoFromUnixMs(now_ms);
    const arena = session.allocator();
    const parent = document.leaf(session);
    const id = try document.nextId(session, @bitCast(now_ms));
    var marker = try pi.newCompaction(arena, id, parent, try arena.dupe(u8, &stamp), try arena.dupe(u8, summary), first_kept_id, null);
    const raw_checkpoint = try std.json.Stringify.valueAlloc(alloc, ck, .{});
    defer alloc.free(raw_checkpoint);
    const value = try std.json.parseFromSliceLeaky(std.json.Value, arena, raw_checkpoint, .{ .allocate = .alloc_always });
    var pz: std.json.ObjectMap = .{};
    try pz.put(arena, "checkpoint", value);
    var details: std.json.ObjectMap = .{};
    try details.put(arena, "pz", .{ .object = pz });
    try marker.obj.put(arena, "details", .{ .object = details });
    try pi.appendEntry(session, marker);
    // Complete every allocation before publication; errors cannot report a
    // failed transaction after the canonical document has already changed.
    const bytes = try pi.writeSessionAlloc(alloc, session);
    defer alloc.free(bytes);
    ck.out_bytes = bytes.len;
    try control.checkCanceled();
    try document.saveGuarded(alloc, dir, sid, session, .{
        .context = &control,
        .check = SummaryControl.beforeReplace,
    });
    return ck;
}

/// Compact a session with a model-written summary.
///
/// The context becomes one summary and the retained tail; the complete original
/// document remains available for navigation. The provider writes the summary.
///
/// Fail closed. When the provider fails, or the summary does not fit the
/// budget, the session file is not touched: it stays byte for byte as it
/// was. A compaction that loses the conversation is worse than no
/// compaction.
pub fn compactWithSummary(
    alloc: Allocator,
    dir: std.Io.Dir,
    sid: []const u8,
    now_ms: i64,
    opts: SummaryCompactOptions,
) !SummaryCompactRun {
    try opts.control.checkCanceled();
    var session = try document.load(alloc, dir, sid);
    defer session.deinit();
    const events = try interop.importEvents(alloc, &session);
    defer freeAllEvents(alloc, events);

    const context = try pi.buildContextEntries(alloc, &session, null);
    defer alloc.free(context);
    if (context.len == 0 or session.entries.items[session.entries.items.len - 1].kind == .compaction)
        return .{ .nothing_to_summarize = try nothingToSummarize(alloc, dir, sid, events.len, now_ms) };
    const cut = (try findCutPoint(context, opts.keep_tail_bytes)) orelse
        return .{ .nothing_to_summarize = try nothingToSummarize(alloc, dir, sid, events.len, now_ms) };
    const first_kept_id = context[cut].id() orelse return error.MalformedSessionLine;
    const kept_position = session.by_id.get(first_kept_id) orelse return error.MissingParent;
    // A whole retained turn must start after the previous checkpoint. Otherwise
    // native Pi would put that older summary back inside the kept suffix.
    for (context) |entry| {
        if (entry.kind != .compaction) continue;
        const position = session.by_id.get(entry.id().?) orelse return error.MissingParent;
        if (kept_position <= position)
            return .{ .nothing_to_summarize = try nothingToSummarize(alloc, dir, sid, events.len, now_ms) };
    }
    const old = try interop.importContext(alloc, context[0..cut]);
    defer interop.freeEvents(alloc, old);
    const tail = try interop.importContext(alloc, context[cut..]);
    defer interop.freeEvents(alloc, tail);

    const generated = (try generateSummary(alloc, old)) orelse
        return .{ .nothing_to_summarize = try nothingToSummarize(alloc, dir, sid, events.len, now_ms) };
    defer freeGeneratedSummary(alloc, generated);

    // The budget follows the size of the request: the summary carries the
    // whole span it replaces, and the provider's own context window is the
    // real limit. A caller that wants a hard cap sets one.
    const full = summaryInputMeta(generated.req.events_json, generated.req.file_ops, generated.req.budget);
    const budget = opts.budget orelse summary_types.SummaryBudget{
        .max_bytes = full.input_bytes,
        .max_input_tokens = full.input_tokens,
    };

    // A summary that does not cover the whole span it replaces would lose
    // the events it dropped, so the compaction stops instead. The provider
    // is not called: there is nothing to ask it.
    var req = generated.req;
    req.budget = budget;
    const fit = fitSummaryReq(req);
    if (fit.meta.outcome != .fit) return .{ .stopped = fit.meta };

    // The provider is called before anything is written: when it fails, the
    // session file is still the one that was there.
    const result = summarizeWithProvider(alloc, opts.provider, opts.model, old, generated, budget, opts.provider_label, opts.control) catch |err| switch (err) {
        error.SummaryInputOverBudget => return .{ .stopped = overBudgetMeta(generated, budget) },
        else => return err,
    };
    defer alloc.free(result.summary);

    const ck = try writeCompacted(alloc, dir, sid, &session, result.summary, first_kept_id, tail.len, events.len, now_ms, opts.control);

    return .{ .compacted = .{
        .shape = if (tail.len == 0) .old else .middle,
        .summarised_events = clampCount(old.len),
        .kept_events = clampCount(tail.len),
        .meta = result.meta,
        .checkpoint = ck,
    } };
}

// -- Pi-profile compaction --
//
// Pi 0.85.1 semantics (cut point, summarization request, summary wrapper, file-operation footer,
// `details`) live in `pi_compaction.zig` and are pinned by `tools/compaction_oracle`. This is the
// session-level driver: it reads the branch, runs Pi's `prepareCompaction` and `compact`, and appends
// Pi's compaction entry. The native `compactWithSummary` above is unchanged.

/// `retryAssistantCall`'s policy and the run's cancel, for the summarization requests
/// (`completeSummarization`, compaction.js:454-466; pi-ai `utils/retry.js:114-157`).
/// Exactly one terminal decision wins. Cancellation is possible throughout
/// validation, serialization and file sync. After beginSave wins, the only
/// remaining operation on disk is the atomic rename.
pub const SummaryPublication = struct {
    pub const State = enum(u8) { preparing, canceled, saving };
    state: std.atomic.Value(State) = .init(.preparing),

    pub fn cancel(self: *SummaryPublication) bool {
        return self.state.cmpxchgStrong(.preparing, .canceled, .acq_rel, .acquire) == null;
    }

    fn beginSave(self: *SummaryPublication) error{SummaryCanceled}!void {
        if (self.state.cmpxchgStrong(.preparing, .saving, .acq_rel, .acquire) != null)
            return error.SummaryCanceled;
    }
};

test "PZZ compaction publication honors the first decision through rename" {
    var canceled: SummaryPublication = .{};
    try std.testing.expect(canceled.cancel());
    try std.testing.expectError(error.SummaryCanceled, canceled.beginSave());
    var saved: SummaryPublication = .{};
    try saved.beginSave();
    try std.testing.expect(!saved.cancel());
    try std.testing.expect(saved.state.load(.acquire) == .saving);
}

pub const SummaryControl = struct {
    publication: ?*SummaryPublication = null,
    interrupt: prov_api.StartInterrupt = .{ .slot = null, .cancel = null },
    idle_ms: u64 = 0,
    request_clock: ?*timing.RequestClock = null,
    /// `settings.retry.enabled` / `maxRetries` / `baseDelayMs` / `maxAgentDelayMs`.
    enabled: bool = false,
    max_retries: u32 = 3,
    base_delay_ms: f64 = 2000,
    /// `settings.retry.maxAgentDelayMs`; 60000 ms is Pi's default.
    max_agent_delay_ms: f64 = 60000,
    context: ?*anyopaque = null,
    /// Waits `ms` between attempts; true when the wait was canceled. Null with a retry due is
    /// `error.MissingSleeper`.
    sleep: ?*const fn (context: ?*anyopaque, ms: u64) bool = null,
    /// True once the user canceled the run: a request that then fails is a cancel, not a failure.
    is_canceled: ?*const fn (context: ?*anyopaque) bool = null,

    fn beforeReplace(raw: *const anyopaque) anyerror!void {
        const self: *const SummaryControl = @ptrCast(@alignCast(raw));
        try self.checkCanceled();
        if (self.publication) |publication| try publication.beginSave();
    }

    fn checkCanceled(self: SummaryControl) error{SummaryCanceled}!void {
        if (self.publication) |publication| if (publication.state.load(.acquire) == .canceled) return error.SummaryCanceled;
        if (self.interrupt.cancel) |cancel| if (cancel.isCanceled()) return error.SummaryCanceled;
        if (self.is_canceled) |canceled| if (canceled(self.context)) return error.SummaryCanceled;
    }
};

/// The time at which the compaction entry is appended: Pi stamps it after the summaries exist.
pub const Clock = struct {
    context: ?*anyopaque = null,
    now_ms: *const fn (context: ?*anyopaque) i64,
};

/// What a Pi-profile compaction needs.
/// Optional caller-owned response. Prepare it before saving, and expose it
/// only once the session has been published. Other modes need no extra copy.
pub const PiCompactReport = struct {
    arena: Allocator,
    result: ?Result = null,

    pub const Result = struct {
        summary: []const u8,
        firstKeptEntryId: []const u8,
        tokensBefore: std.json.Value,
        details: struct { readFiles: []const []const u8, modifiedFiles: []const []const u8 },
        usage: ?std.json.Value,
    };

    fn files(a: Allocator, source: []const []const u8) ![]const []const u8 {
        const copy = try a.alloc([]const u8, source.len);
        for (source, copy) |name, *dest| dest.* = try a.dupe(u8, name);
        return copy;
    }

    fn prepare(self: *PiCompactReport, entry: *const pi.Entry, lists: pc.FileLists, usage: ?pc.Usage) !Result {
        const a = self.arena;
        return .{
            .summary = try a.dupe(u8, entry.compactionSummary() orelse return error.MalformedMessage),
            .firstKeptEntryId = try a.dupe(u8, entry.compactionFirstKeptEntryId() orelse return error.MalformedMessage),
            .tokensBefore = entry.field("tokensBefore") orelse return error.MalformedMessage,
            .details = .{
                .readFiles = try files(a, lists.read_files),
                .modifiedFiles = try files(a, lists.modified_files),
            },
            .usage = if (usage) |u| try pc.usageValue(a, u) else null,
        };
    }
};

pub const PiCompactOptions = struct {
    report: ?*PiCompactReport = null,
    provider_label: ?[]const u8 = null,
    control: SummaryControl = .{},
    /// When set, the entry is stamped with this clock read after the summary requests, not with
    /// the caller's earlier `now_ms`.
    clock: ?Clock = null,
    /// The provider that writes the summary. The loop passes the session's own provider and model, as Pi does.
    provider: *providers.Provider,
    model: []const u8,
    /// `model.maxTokens` (0 when unknown): the summary request's own output limit. Pi 1.4.0
    /// asks the model for as much as the model can produce; `reserveTokens` does not cap it.
    model_max_tokens: u64 = 0,
    /// `settings.compaction` (`enabled`, `reserveTokens`, `keepRecentTokens`).
    settings: pc.Settings = .{},
    /// `/compact <instructions>`: appended to the summary prompt as "Additional focus".
    custom_instructions: ?[]const u8 = null,
    /// Pi sends `reasoning` only for a reasoning model whose thinking level is not "off"
    /// (`pc.summaryReasoning`). The caller maps that level to the provider's thinking mode.
    thinking: prov_api.ThinkingMode = .off,
    thinking_budget: u32 = 0,
};

/// What a Pi-profile compaction did.
pub const PiCompactStats = struct {
    /// `tokensBefore` of the compaction entry.
    tokens_before: f64,
    /// `estimatedTokensAfter`: the estimate of the rebuilt context.
    tokens_after: u64,
    summary_bytes: usize,
    read_files: usize,
    modified_files: usize,
    /// Summarization requests made (1, or 2 for a split turn that has history).
    requests: u8,
};

/// The outcome of a Pi-profile compaction.
pub const PiCompactRun = union(enum) {
    /// The compaction entry was appended and the session saved.
    compacted: PiCompactStats,
    /// Pi: "Already compacted" (the branch ends in a compaction). Session untouched.
    already_compacted,
    /// Pi: "Nothing to compact (session too small)". Session untouched.
    nothing_to_compact,
    /// A summarization request failed. The text is Pi's message (`Summarization failed: ...`);
    /// the caller prefixes it ("Auto-compaction failed: ", "Context overflow recovery failed: ").
    /// Session untouched. Owned by the caller.
    failed: []u8,

    pub fn deinit(self: PiCompactRun, alloc: Allocator) void {
        if (self == .failed) alloc.free(self.failed);
    }
};

/// One attempt's result; `error_stop` is true when the response had stopReason "error".
const PiAttempt = struct { result: PiSummaryText, error_stop: bool };

const PiSummaryText = union(enum) {
    ok: struct { text: []u8, usage: ?pc.Usage },
    failed: []u8,
};

fn piFailure(alloc: Allocator, label: []const u8, message: []const u8) !PiSummaryText {
    return .{ .failed = try std.fmt.allocPrint(alloc, "{s} failed: {s}", .{ label, message }) };
}

/// A request or stream that fails at the transport is an error response whose message is Pi's
/// transport text (`lazyStream`); a failure after the run was canceled is a cancel (F8).
fn piTransportFailure(alloc: Allocator, label: []const u8, err: anyerror, phase: pi_http_error.Phase) !PiAttempt {
    const message = pi_http_error.transportText(err, phase) orelse @errorName(err);
    return .{ .result = try piFailure(alloc, label, message), .error_stop = true };
}

fn piUsage(u: prov_api.Usage) pc.Usage {
    return .{ .input = u.in_tok, .output = u.out_tok, .cache_read = u.cache_read, .cache_write = u.cache_write, .total = u.tot_tok };
}

/// One summarization request: Pi's system prompt and the prompt as the only user message, no tools.
///
/// The request is Pi's (`completeSummarization`): `cacheRetention: "none"` and no session id (Pi sends a
/// fresh uuid, which only matters with caching on). The answer is `contentText(response.content)`: the
/// text blocks joined with "\n", reasoning dropped. Block boundaries come from the provider's Pi carrier
/// (`Stream.copyPiAssistant`); a provider without one yields a single text run (the deltas concatenated).
fn piSummaryRequest(
    alloc: Allocator,
    opts: PiCompactOptions,
    user_text: []const u8,
    label: []const u8,
    tool_call_failure: []const u8,
) !PiSummaryText {
    // `retryAssistantCall`: an error response that `isRetryableAssistantError` accepts is requested
    // again after baseDelayMs * 2^(attempt-1) while the budget lasts; aborts and other stops return.
    const ctl = opts.control;
    const max: u32 = if (ctl.enabled) ctl.max_retries else 0;
    var attempt: u32 = 0;
    while (true) {
        const got = try piSummaryAttempt(alloc, opts, user_text, label, tool_call_failure);
        const text = switch (got.result) {
            .ok => return got.result,
            .failed => |t| t,
        };
        if (!got.error_stop or attempt >= max or !pi_errors.isRetryable(text)) return got.result;
        alloc.free(text);
        attempt += 1;
        const delay = pi_errors.retryDelayMs(.{
            .base_delay_ms = ctl.base_delay_ms,
            .max_agent_delay_ms = ctl.max_agent_delay_ms,
        }, attempt);
        const sleep = ctl.sleep orelse return error.MissingSleeper;
        if (sleep(ctl.context, pi_errors.timerMs(delay))) return error.SummaryCanceled;
    }
}

fn piSummaryAttempt(
    alloc: Allocator,
    opts: PiCompactOptions,
    user_text: []const u8,
    label: []const u8,
    tool_call_failure: []const u8,
) !PiAttempt {
    const parts = [2]providers.Part{ .{ .text = pc.summarization_system_prompt }, .{ .text = user_text } };
    const msgs = [2]providers.Msg{
        .{ .role = .system, .parts = parts[0..1] },
        .{ .role = .user, .parts = parts[1..2] },
    };
    // Pi 1.4.0: the summary request asks for the model's own output limit; `reserveTokens` does
    // not cap it any more (pi issue #9512).
    const req: providers.Request = .{
        .provider = opts.provider_label,
        .model = opts.model,
        .msgs = &msgs,
        .tools = &.{},
        .opts = .{
            .max_out = pc.summaryMaxTokens(opts.model_max_tokens),
            .thinking = opts.thinking,
            .thinking_budget = opts.thinking_budget,
        },
        .session_id = null,
        .cache_none = true,
        // Pi's compaction request is a Pi-profile request: the dialect writers
        // send pi-ai's shape for it too.
        .pi_profile = true,
    };
    const ctl = opts.control;
    const interrupt = ctl.interrupt;
    try ctl.checkCanceled();
    var deadline: timing.Deadline = .{};
    try deadline.begin(interrupt.provider_retry.timeout_ms, ctl.idle_ms, ctl.request_clock, interrupt.slot, interrupt.cancel);
    var opened: ?*prov_api.Stream = null;
    defer {
        deadline.end();
        if (interrupt.slot) |slot| slot.set(null);
        if (opened) |stream| stream.deinit();
    }
    const stream = deadline.open(opts.provider, req, .{
        .slot = deadline.slot,
        .cancel = deadline.poll(),
        .provider_retry = interrupt.provider_retry,
    }) catch |err| {
        try ctl.checkCanceled();
        if (deadline.expired()) return .{ .result = try piFailure(alloc, label, deadline.message()), .error_stop = true };
        return piTransportFailure(alloc, label, err, .request);
    };
    opened = stream;
    if (deadline.slot) |slot| slot.set(stream.aborter());

    var deltas: std.ArrayListUnmanaged(u8) = .empty;
    defer deltas.deinit(alloc);
    var error_text: ?[]u8 = null;
    defer if (error_text) |t| alloc.free(t);
    var stop: ?prov_api.StopReason = null;
    var saw_tool_call = false;
    var event_usage: ?prov_api.Usage = null;
    while (true) {
        // Both opening and reading can finish after a timeout or cancellation.
        // Check before blocking and before accepting any bytes, including EOF.
        try ctl.checkCanceled();
        const read = if (deadline.expired()) error.Timeout else deadline.next(stream);
        try ctl.checkCanceled();
        if (deadline.expired()) return .{ .result = try piFailure(alloc, label, deadline.message()), .error_stop = true };
        const ev = read catch |err| return piTransportFailure(alloc, label, err, .stream);
        switch (ev orelse break) {
            .text => |text| {
                deadline.streaming();
                try deltas.appendSlice(alloc, text);
            },
            .thinking => deadline.streaming(),
            .usage => |u| event_usage = u,
            .tool_call, .tool_result => saw_tool_call = true,
            .err => |message| {
                if (error_text) |old| alloc.free(old);
                error_text = try alloc.dupe(u8, message);
            },
            .stop => |s| stop = s.reason,
        }
    }
    var carrier = try stream.copyPiAssistant(alloc);
    defer if (carrier) |*c| c.deinit();
    if (carrier) |c| {
        for (c.value.content) |block| if (block == .tool_call) {
            saw_tool_call = true;
        };
        if (error_text == null) if (c.value.error_message) |m| {
            error_text = try alloc.dupe(u8, m);
        };
    }

    const reason = stop orelse if (error_text != null) prov_api.StopReason.err else {
        return .{ .result = try piFailure(alloc, label, pi_errors.stream_ended_without_finish), .error_stop = true };
    };
    // Pi order: the stop reason (error, length) first, then a tool call in the content.
    const kind: pc.FailureStop = switch (reason) {
        .done => .stop,
        .tool => .tool_use,
        .max_out => .length,
        .err => .error_stop,
        .canceled => return error.SummaryCanceled,
    };
    if (try pc.summarizationFailure(alloc, label, kind, error_text orelse "")) |text| return .{ .result = .{ .failed = text }, .error_stop = kind == .error_stop };
    if (saw_tool_call) return .{ .result = .{ .failed = try alloc.dupe(u8, tool_call_failure) }, .error_stop = false };

    var usage: ?pc.Usage = null;
    if (carrier) |c| {
        if (c.value.usage) |u| usage = piUsage(u);
    }
    if (usage == null) if (event_usage) |u| {
        usage = piUsage(u);
    };
    if (carrier) |c| {
        var joined: std.ArrayListUnmanaged(u8) = .empty;
        errdefer joined.deinit(alloc);
        var first = true;
        for (c.value.content) |block| switch (block) {
            .text => |t| {
                if (!first) try joined.append(alloc, '\n');
                first = false;
                try joined.appendSlice(alloc, t);
            },
            else => {},
        };
        return .{ .result = .{ .ok = .{ .text = try joined.toOwnedSlice(alloc), .usage = usage } }, .error_stop = false };
    }
    return .{ .result = .{ .ok = .{ .text = try alloc.dupe(u8, deltas.items), .usage = usage } }, .error_stop = false };
}

/// Compact a session the way Pi 0.85.1 does (`compact()` after `prepareCompaction()`).
///
/// The summary is produced by one or two provider calls, nothing is written until they have all
/// succeeded, and the entry appended is Pi's: summary, `firstKeptEntryId`, `tokensBefore`,
/// `details: {readFiles, modifiedFiles}`, `fromHook: false`. The next request is built from the
/// session by `pc.contextEntries` / `pc.contextMessages`, where the summary becomes the user-role text
/// `pc.compactionSummaryText`.
///
/// Pi accepts an empty summary text; so does this. A canceled stream returns `error.SummaryCanceled`.
pub fn compactPi(
    alloc: Allocator,
    dir: std.Io.Dir,
    sid: []const u8,
    now_ms: i64,
    opts: PiCompactOptions,
) !PiCompactRun {
    var session = try document.load(alloc, dir, sid);
    defer session.deinit();
    const path = try pc.branchEntries(alloc, &session);
    defer alloc.free(path);
    var prep = (try pc.prepare(alloc, path, opts.settings)) orelse return switch (pc.whyNotPrepared(path)) {
        .already_compacted => .already_compacted,
        .nothing_to_compact => .nothing_to_compact,
    };
    defer prep.deinit(alloc);
    const plan = try pc.plan(alloc, &prep, opts.custom_instructions);
    defer plan.deinit(alloc);

    var history: ?[]u8 = null;
    defer if (history) |h| alloc.free(h);
    var prefix: ?[]u8 = null;
    defer if (prefix) |p| alloc.free(p);
    var history_usage: ?pc.Usage = null;
    var prefix_usage: ?pc.Usage = null;
    var requests: u8 = 0;
    if (plan.history) |text| {
        requests += 1;
        switch (try piSummaryRequest(alloc, opts, text, pc.history_label, pc.history_tool_call_failure)) {
            .ok => |ok| {
                history = ok.text;
                history_usage = ok.usage;
            },
            .failed => |f| return .{ .failed = f },
        }
    }
    if (plan.turn_prefix) |text| {
        requests += 1;
        switch (try piSummaryRequest(alloc, opts, text, pc.turn_prefix_label, pc.turn_prefix_tool_call_failure)) {
            .ok => |ok| {
                prefix = ok.text;
                prefix_usage = ok.usage;
            },
            .failed => |f| return .{ .failed = f },
        }
    }

    const lists = try pc.computeFileLists(alloc, &prep.file_ops);
    defer lists.deinit(alloc);
    const summary = try pc.mergeSummary(alloc, history, prefix, lists);
    defer alloc.free(summary);

    const stamp_ms = if (opts.clock) |c| c.now_ms(c.context) else now_ms;
    const id = try document.nextId(&session, @bitCast(stamp_ms));
    const stamp = pi.isoFromUnixMs(stamp_ms);
    // `summaryUsage`: the history usage, the prefix usage, or `combineUsage` of both for a split turn.
    const usage: ?pc.Usage = if (history_usage != null and prefix_usage != null) pc.combineUsage(history_usage.?, prefix_usage.?) else history_usage orelse prefix_usage;
    try pc.appendCompaction(&session, id, &stamp, summary, prep.first_kept_entry_id, prep.tokens_before, lists, usage);
    const receipt = if (opts.report) |capture| try capture.prepare(&session.entries.items[session.entries.items.len - 1], lists, usage) else null;
    // Rebuild what the next request will carry before publishing, so the stats describe the saved file.
    const after_path = try pc.branchEntries(alloc, &session);
    defer alloc.free(after_path);
    const ctx_entries = try pc.contextEntries(alloc, after_path);
    defer alloc.free(ctx_entries);
    const ctx = try pc.contextMessages(alloc, ctx_entries);
    defer alloc.free(ctx);
    const tokens_after = try pc.estimateMessagesTokens(alloc, ctx);
    // Stream teardown and rebuilding context can both outlast the last
    // provider read. Honor a cancellation up to the publication boundary.
    try opts.control.checkCanceled();
    try document.saveGuarded(alloc, dir, sid, &session, .{
        .context = &opts.control,
        .check = SummaryControl.beforeReplace,
    });
    if (opts.report) |capture| capture.result = receipt;
    return .{ .compacted = .{
        .tokens_before = prep.tokens_before,
        .tokens_after = tokens_after,
        .summary_bytes = summary.len,
        .read_files = lists.read_files.len,
        .modified_files = lists.modified_files.len,
        .requests = requests,
    } };
}

test "compaction rewrites stream and preserves semantic events" {
    const OhSnap = @import("ohsnap");
    const oh = OhSnap{};
    const SessionSnap = struct {
        before: [][]u8,
        after: [][]u8,
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const writer = @import("writer.zig");
    var wr = try writer.Writer.init(std.testing.allocator, tmp.dir, .{
        .flush = .{ .always = {} },
    });
    defer wr.deinit();

    try wr.append("s1", .{
        .at_ms = 1,
        .data = .{ .prompt = .{ .text = "a" } },
    });
    try wr.append("s1", .{
        .at_ms = 2,
        .data = .{ .noop = {} },
    });
    try wr.append("s1", .{
        .at_ms = 3,
        .data = .{ .text = .{ .text = "b" } },
    });
    try wr.append("s1", .{
        .at_ms = 4,
        .data = .{ .noop = {} },
    });
    try wr.append("s1", .{
        .at_ms = 5,
        .data = .{ .stop = .{ .reason = .done } },
    });

    const before = try collectSemanticJson(std.testing.allocator, tmp.dir, "s1");
    defer freeJsonSlice(std.testing.allocator, before);

    const ck = try run(std.testing.allocator, tmp.dir, "s1", 777);
    try std.testing.expectEqual(ck.in_bytes, ck.out_bytes);
    try oh.snap(@src(),
        \\core.session.compact.Checkpoint
        \\  .version: u16 = 1
        \\  .in_lines: u64 = 5
        \\  .out_lines: u64 = 5
        \\  .in_bytes: u64 = <^[0-9]+$>
        \\  .out_bytes: u64 = <^[0-9]+$>
        \\  .compacted_at_ms: i64 = 777
    ).expectEqual(ck);

    const after = try collectSemanticJson(std.testing.allocator, tmp.dir, "s1");
    defer freeJsonSlice(std.testing.allocator, after);

    try oh.snap(@src(),
        \\core.session.compact.test.compaction rewrites stream and preserves semantic events.SessionSnap
        \\  .before: [][]u8
        \\    [0]: []u8
        \\      "{"version":1,"at_ms":1,"data":{"prompt":{"text":"a"}}}"
        \\    [1]: []u8
        \\      "{"version":1,"at_ms":3,"data":{"text":{"text":"b"}}}"
        \\    [2]: []u8
        \\      "{"version":1,"at_ms":5,"data":{"stop":{"reason":"done"}}}"
        \\  .after: [][]u8
        \\    [0]: []u8
        \\      "{"version":1,"at_ms":1,"data":{"prompt":{"text":"a"}}}"
        \\    [1]: []u8
        \\      "{"version":1,"at_ms":3,"data":{"text":{"text":"b"}}}"
        \\    [2]: []u8
        \\      "{"version":1,"at_ms":5,"data":{"stop":{"reason":"done"}}}"
    ).expectEqual(SessionSnap{
        .before = before,
        .after = after,
    });

    try std.testing.expect((try loadCheckpoint(std.testing.allocator, tmp.dir, "s1")) == null);
}

test "session depth: public compaction summarizes and retains deep argument text" {
    const alloc = std.testing.allocator;
    const fixture = @import("depth_fixture.zig");
    for (fixture.levels) |levels| {
        const args = try fixture.nested(alloc, levels);
        defer alloc.free(args);
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var doc = try document.init(alloc, "s");
        defer doc.deinit();
        try document.appendEvents(&doc, &.{
            .{ .data = .{ .prompt = .{ .text = "old question" } } },
            .{ .data = .{ .tool_call = .{ .id = "old", .name = "bash", .args = args } } },
            .{ .data = .{ .stop = .{ .reason = .tool } } },
            .{ .data = .{ .prompt = .{ .text = "retained question" } } },
            .{ .data = .{ .tool_call = .{ .id = "tc", .name = "bash", .args = args } } },
            .{ .data = .{ .stop = .{ .reason = .tool } } },
        });
        try document.save(alloc, tmp.dir, "s", &doc);
        var provider = FixedSummaryProvider{};
        const outcome = try compactWithSummary(alloc, tmp.dir, "s", 1000, .{ .provider = &provider.provider, .model = "m", .keep_tail_bytes = 1 });
        try std.testing.expect(outcome == .compacted);
        try std.testing.expectEqual(@as(usize, 1), provider.calls);
        var reloaded = try document.load(alloc, tmp.dir, "s");
        defer reloaded.deinit();
        const events = try interop.importEvents(alloc, &reloaded);
        defer interop.freeEvents(alloc, events);
        var found = false;
        for (events) |event| {
            if (event.data != .tool_call) continue;
            found = true;
            try std.testing.expect(std.mem.eql(u8, args, event.data.tool_call.args));
        }
        try std.testing.expect(found);
        try std.testing.expect((try loadCheckpoint(alloc, tmp.dir, "s")) != null);
    }
}

test "compaction checkpoint returns null when absent" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try std.testing.expect((try loadCheckpoint(std.testing.allocator, tmp.dir, "missing")) == null);
}

test "compaction checkpoint rejects unsupported canonical version" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeCompactionFixture(alloc, tmp.dir, "s1", "tail question", "tail answer");
    var provider = FixedSummaryProvider{};
    _ = try compactWithSummary(alloc, tmp.dir, "s1", 4242, .{ .provider = &provider.provider, .model = "m", .keep_tail_bytes = 1 });
    var session = try document.load(alloc, tmp.dir, "s1");
    defer session.deinit();
    const marker = &session.entries.items[session.entries.items.len - 1];
    const version = marker.obj.getPtr("details").?.object.getPtr("pz").?.object.getPtr("checkpoint").?.object.getPtr("version").?;
    version.* = .{ .integer = checkpoint_version + 1 };
    try document.save(alloc, tmp.dir, "s1", &session);
    try std.testing.expectError(error.UnsupportedCheckpointVersion, loadCheckpoint(alloc, tmp.dir, "s1"));
}

test "escapeXml escapes mixed content" {
    const alloc = std.testing.allocator;
    const out = try escapeXml(alloc, "A<B&C");
    defer alloc.free(out);
    try std.testing.expectEqualStrings("A&lt;B&amp;C", out);
}

test "escapeXml no escapes returns same content" {
    const alloc = std.testing.allocator;
    const out = try escapeXml(alloc, "no escapes");
    defer alloc.free(out);
    try std.testing.expectEqualStrings("no escapes", out);
}

test "escapeXml all five special chars" {
    const alloc = std.testing.allocator;
    const out = try escapeXml(alloc, "&<>\"'");
    defer alloc.free(out);
    try std.testing.expectEqualStrings("&amp;&lt;&gt;&quot;&apos;", out);
}

// Property: escapeXml output never contains raw special chars
test "escapeXml property: no raw specials in output" {
    const zc = @import("zcheck");
    try zc.check(struct {
        fn prop(args: struct { input: zc.String }) bool {
            const s = args.input.slice();
            const out = escapeXml(std.testing.allocator, s) catch return true;
            defer std.testing.allocator.free(out);
            // Verify no raw & < > " ' remain (they must be entity-encoded)
            var i: usize = 0;
            while (i < out.len) : (i += 1) {
                const c = out[i];
                if (c == '&') {
                    // Must be start of entity: &amp; &lt; &gt; &quot; &apos;
                    if (std.mem.startsWith(u8, out[i..], "&amp;") or
                        std.mem.startsWith(u8, out[i..], "&lt;") or
                        std.mem.startsWith(u8, out[i..], "&gt;") or
                        std.mem.startsWith(u8, out[i..], "&quot;") or
                        std.mem.startsWith(u8, out[i..], "&apos;")) continue;
                    return false; // bare &
                }
                if (c == '<' or c == '>' or c == '"' or c == '\'') return false;
            }
            return true;
        }
    }.prop, .{ .iterations = 500 });
}

// Property: escapeXml output length >= input length
test "escapeXml property: output never shorter than input" {
    const zc = @import("zcheck");
    try zc.check(struct {
        fn prop(args: struct { input: zc.String }) bool {
            const s = args.input.slice();
            const out = escapeXml(std.testing.allocator, s) catch return true;
            defer std.testing.allocator.free(out);
            return out.len >= s.len;
        }
    }.prop, .{ .iterations = 500 });
}

fn mkEv(name: []const u8, args: []const u8) schema.Event {
    return .{ .at_ms = 1, .data = .{ .tool_call = .{
        .id = "c1",
        .name = name,
        .args = args,
    } } };
}

test "formatFileOps mixed read and write" {
    const OhSnap = @import("ohsnap");
    const oh = OhSnap{};

    const evs = [_]schema.Event{
        mkEv("read", "{\"path\":\"/src/a.zig\"}"),
        mkEv("grep", "{\"path\":\"/src/b.zig\"}"),
        mkEv("write", "{\"path\":\"/src/c.zig\"}"),
        mkEv("edit", "{\"path\":\"/src/d.zig\"}"),
    };
    const got = try formatFileOps(std.testing.allocator, &evs) orelse return error.TestUnexpectedResult;
    defer std.testing.allocator.free(got);

    try oh.snap(@src(),
        \\[]const u8
        \\  "<read-files>
        \\/src/a.zig
        \\/src/b.zig
        \\</read-files>
        \\<modified-files>
        \\/src/c.zig
        \\/src/d.zig
        \\</modified-files>
        \\"
    ).expectEqual(got);
}

test "formatFileOps read only" {
    const OhSnap = @import("ohsnap");
    const oh = OhSnap{};

    const evs = [_]schema.Event{
        mkEv("read", "{\"path\":\"/x.zig\"}"),
        mkEv("find", "{\"path\":\"/y\"}"),
    };
    const got = try formatFileOps(std.testing.allocator, &evs) orelse return error.TestUnexpectedResult;
    defer std.testing.allocator.free(got);

    try oh.snap(@src(),
        \\[]const u8
        \\  "<read-files>
        \\/x.zig
        \\/y
        \\</read-files>
        \\"
    ).expectEqual(got);
}

test "formatFileOps write only" {
    const OhSnap = @import("ohsnap");
    const oh = OhSnap{};

    const evs = [_]schema.Event{
        mkEv("write", "{\"path\":\"/out.txt\"}"),
    };
    const got = try formatFileOps(std.testing.allocator, &evs) orelse return error.TestUnexpectedResult;
    defer std.testing.allocator.free(got);

    try oh.snap(@src(),
        \\[]const u8
        \\  "<modified-files>
        \\/out.txt
        \\</modified-files>
        \\"
    ).expectEqual(got);
}

test "formatFileOps returns null when no file tools" {
    const evs = [_]schema.Event{
        .{ .at_ms = 1, .data = .{ .text = .{ .text = "hello" } } },
        mkEv("bash", "{\"cmd\":\"ls\"}"),
    };
    try std.testing.expect(try formatFileOps(std.testing.allocator, &evs) == null);
}

test "appendFileOpsFooter appends read and modified lists after summary" {
    const OhSnap = @import("ohsnap");
    const oh = OhSnap{};

    const evs = [_]schema.Event{
        mkEv("read", "{\"path\":\"/src/a.zig\"}"),
        mkEv("edit", "{\"path\":\"/src/b.zig\"}"),
    };
    const got = try appendFileOpsFooter(std.testing.allocator, "Session summary.", &evs);
    defer std.testing.allocator.free(got);

    try oh.snap(@src(),
        \\[]u8
        \\  "Session summary.
        \\
        \\<read-files>
        \\/src/a.zig
        \\</read-files>
        \\<modified-files>
        \\/src/b.zig
        \\</modified-files>
        \\"
    ).expectEqual(got);
}

test "appendFileOpsFooter leaves summary unchanged when no file tools" {
    const evs = [_]schema.Event{
        .{ .at_ms = 1, .data = .{ .text = .{ .text = "hello" } } },
        mkEv("bash", "{\"cmd\":\"ls\"}"),
    };
    const got = try appendFileOpsFooter(std.testing.allocator, "Session summary.", &evs);
    defer std.testing.allocator.free(got);
    try std.testing.expectEqualStrings("Session summary.", got);
}

test "formatFileOps deduplicates read+write to modified only" {
    const OhSnap = @import("ohsnap");
    const oh = OhSnap{};

    const evs = [_]schema.Event{
        mkEv("read", "{\"path\":\"/src/f.zig\"}"),
        mkEv("edit", "{\"path\":\"/src/f.zig\"}"),
        mkEv("read", "{\"path\":\"/src/g.zig\"}"),
    };
    const got = try formatFileOps(std.testing.allocator, &evs) orelse return error.TestUnexpectedResult;
    defer std.testing.allocator.free(got);

    try oh.snap(@src(),
        \\[]const u8
        \\  "<read-files>
        \\/src/g.zig
        \\</read-files>
        \\<modified-files>
        \\/src/f.zig
        \\</modified-files>
        \\"
    ).expectEqual(got);
}

test "formatFileOps sorts read and modified paths" {
    const OhSnap = @import("ohsnap");
    const oh = OhSnap{};

    const evs = [_]schema.Event{
        mkEv("read", "{\"path\":\"/src/z.zig\"}"),
        mkEv("read", "{\"path\":\"/src/a.zig\"}"),
        mkEv("edit", "{\"path\":\"/src/m.zig\"}"),
        mkEv("write", "{\"path\":\"/src/b.zig\"}"),
    };
    const got = try formatFileOps(std.testing.allocator, &evs) orelse return error.TestUnexpectedResult;
    defer std.testing.allocator.free(got);

    try oh.snap(@src(),
        \\[]const u8
        \\  "<read-files>
        \\/src/a.zig
        \\/src/z.zig
        \\</read-files>
        \\<modified-files>
        \\/src/b.zig
        \\/src/m.zig
        \\</modified-files>
        \\"
    ).expectEqual(got);
}

test "multi-event roundtrip preserves all event types" {
    const OhSnap = @import("ohsnap");
    const oh = OhSnap{};
    const SessionSnap = struct {
        before: [][]u8,
        after: [][]u8,
    };

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const writer = @import("writer.zig");
    var wr = try writer.Writer.init(std.testing.allocator, tmp.dir, .{
        .flush = .{ .always = {} },
    });
    defer wr.deinit();

    const events = [_]schema.Event{
        .{ .at_ms = 1, .data = .{ .prompt = .{ .text = "hello" } } },
        .{ .at_ms = 2, .data = .{ .text = .{ .text = "world" } } },
        .{ .at_ms = 3, .data = .{ .thinking = .{ .text = "hmm" } } },
        .{ .at_ms = 4, .data = .{ .tool_call = .{ .id = "c1", .name = "bash", .args = "{}" } } },
        .{ .at_ms = 5, .data = .{ .tool_result = .{ .id = "c1", .output = "ok" } } },
        .{ .at_ms = 6, .data = .{ .usage = .{ .in_tok = 10, .out_tok = 20, .tot_tok = 30, .cache_read = 5, .cache_write = 2 } } },
        .{ .at_ms = 7, .data = .{ .stop = .{ .reason = .done } } },
        .{ .at_ms = 8, .data = .{ .err = .{ .text = "oops" } } },
    };

    for (events) |ev| try wr.append("m1", ev);

    const before = try collectSemanticJson(std.testing.allocator, tmp.dir, "m1");
    defer freeJsonSlice(std.testing.allocator, before);

    const ck = try run(std.testing.allocator, tmp.dir, "m1", 999);

    try std.testing.expect(ck.in_bytes > 0);
    try std.testing.expect(ck.out_bytes > 0);
    try oh.snap(@src(),
        \\core.session.compact.Checkpoint
        \\  .version: u16 = 1
        \\  .in_lines: u64 = 8
        \\  .out_lines: u64 = 8
        \\  .in_bytes: u64 = <^[0-9]+$>
        \\  .out_bytes: u64 = <^[0-9]+$>
        \\  .compacted_at_ms: i64 = 999
    ).expectEqual(ck);

    const after = try collectSemanticJson(std.testing.allocator, tmp.dir, "m1");
    defer freeJsonSlice(std.testing.allocator, after);

    try oh.snap(@src(),
        \\core.session.compact.test.multi-event roundtrip preserves all event types.SessionSnap
        \\  .before: [][]u8
        \\    [0]: []u8
        \\      "{"version":1,"at_ms":1,"data":{"prompt":{"text":"hello"}}}"
        \\    [1]: []u8
        \\      "{"version":1,"at_ms":2,"data":{"text":{"text":"world"}}}"
        \\    [2]: []u8
        \\      "{"version":1,"at_ms":3,"data":{"thinking":{"text":"hmm"}}}"
        \\    [3]: []u8
        \\      "{"version":1,"at_ms":4,"data":{"tool_call":{"id":"c1","name":"bash","args":"{}"}}}"
        \\    [4]: []u8
        \\      "{"version":1,"at_ms":5,"data":{"tool_result":{"id":"c1","output":"ok","is_err":false}}}"
        \\    [5]: []u8
        \\      "{"version":1,"at_ms":6,"data":{"usage":{"in_tok":10,"out_tok":20,"tot_tok":30,"cache_read":5,"cache_write":2}}}"
        \\    [6]: []u8
        \\      "{"version":1,"at_ms":7,"data":{"stop":{"reason":"done"}}}"
        \\    [7]: []u8
        \\      "{"version":1,"at_ms":8,"data":{"err":{"text":"oops"}}}"
        \\  .after: [][]u8
        \\    [0]: []u8
        \\      "{"version":1,"at_ms":1,"data":{"prompt":{"text":"hello"}}}"
        \\    [1]: []u8
        \\      "{"version":1,"at_ms":2,"data":{"text":{"text":"world"}}}"
        \\    [2]: []u8
        \\      "{"version":1,"at_ms":3,"data":{"thinking":{"text":"hmm"}}}"
        \\    [3]: []u8
        \\      "{"version":1,"at_ms":4,"data":{"tool_call":{"id":"c1","name":"bash","args":"{}"}}}"
        \\    [4]: []u8
        \\      "{"version":1,"at_ms":5,"data":{"tool_result":{"id":"c1","output":"ok","is_err":false}}}"
        \\    [5]: []u8
        \\      "{"version":1,"at_ms":6,"data":{"usage":{"in_tok":10,"out_tok":20,"tot_tok":30,"cache_read":5,"cache_write":2}}}"
        \\    [6]: []u8
        \\      "{"version":1,"at_ms":7,"data":{"stop":{"reason":"done"}}}"
        \\    [7]: []u8
        \\      "{"version":1,"at_ms":8,"data":{"err":{"text":"oops"}}}"
    ).expectEqual(SessionSnap{
        .before = before,
        .after = after,
    });

    const TagSeq = struct { tags: [8]schema.Event.Tag };
    var tags: [8]schema.Event.Tag = undefined;
    for (after, 0..) |row, i| {
        var parsed = try schema.decodeSlice(std.testing.allocator, row);
        defer parsed.deinit();
        tags[i] = parsed.value.data;
    }
    try oh.snap(@src(),
        \\core.session.compact.test.multi-event roundtrip preserves all event types.TagSeq
        \\  .tags: [8]core.session.schema.Event.Tag
        \\    [0]: core.session.schema.Event.Tag
        \\      .prompt
        \\    [1]: core.session.schema.Event.Tag
        \\      .text
        \\    [2]: core.session.schema.Event.Tag
        \\      .thinking
        \\    [3]: core.session.schema.Event.Tag
        \\      .tool_call
        \\    [4]: core.session.schema.Event.Tag
        \\      .tool_result
        \\    [5]: core.session.schema.Event.Tag
        \\      .usage
        \\    [6]: core.session.schema.Event.Tag
        \\      .stop
        \\    [7]: core.session.schema.Event.Tag
        \\      .err
    ).expectEqual(TagSeq{ .tags = tags });
}

test "double compact is idempotent" {
    const OhSnap = @import("ohsnap");
    const oh = OhSnap{};
    const SessionSnap = struct {
        after1: [][]u8,
        after2: [][]u8,
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const writer = @import("writer.zig");
    var wr = try writer.Writer.init(std.testing.allocator, tmp.dir, .{
        .flush = .{ .always = {} },
    });
    defer wr.deinit();

    try wr.append("d1", .{ .at_ms = 1, .data = .{ .prompt = .{ .text = "x" } } });
    try wr.append("d1", .{ .at_ms = 2, .data = .{ .noop = {} } });
    try wr.append("d1", .{ .at_ms = 3, .data = .{ .text = .{ .text = "y" } } });

    _ = try run(std.testing.allocator, tmp.dir, "d1", 100);

    const after1 = try collectSemanticJson(std.testing.allocator, tmp.dir, "d1");
    defer freeJsonSlice(std.testing.allocator, after1);

    const ck2 = try run(std.testing.allocator, tmp.dir, "d1", 200);

    const after2 = try collectSemanticJson(std.testing.allocator, tmp.dir, "d1");
    defer freeJsonSlice(std.testing.allocator, after2);

    try std.testing.expectEqual(ck2.in_bytes, ck2.out_bytes);
    try oh.snap(@src(),
        \\core.session.compact.Checkpoint
        \\  .version: u16 = 1
        \\  .in_lines: u64 = 3
        \\  .out_lines: u64 = 3
        \\  .in_bytes: u64 = <^[0-9]+$>
        \\  .out_bytes: u64 = <^[0-9]+$>
        \\  .compacted_at_ms: i64 = 200
    ).expectEqual(ck2);

    try oh.snap(@src(),
        \\core.session.compact.test.double compact is idempotent.SessionSnap
        \\  .after1: [][]u8
        \\    [0]: []u8
        \\      "{"version":1,"at_ms":1,"data":{"prompt":{"text":"x"}}}"
        \\    [1]: []u8
        \\      "{"version":1,"at_ms":3,"data":{"text":{"text":"y"}}}"
        \\  .after2: [][]u8
        \\    [0]: []u8
        \\      "{"version":1,"at_ms":1,"data":{"prompt":{"text":"x"}}}"
        \\    [1]: []u8
        \\      "{"version":1,"at_ms":3,"data":{"text":{"text":"y"}}}"
    ).expectEqual(SessionSnap{
        .after1 = after1,
        .after2 = after2,
    });
}

test "large event survives compaction" {
    const OhSnap = @import("ohsnap");
    const oh = OhSnap{};
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const writer = @import("writer.zig");
    var wr = try writer.Writer.init(std.testing.allocator, tmp.dir, .{
        .flush = .{ .always = {} },
    });
    defer wr.deinit();

    const big = try std.testing.allocator.alloc(u8, 12_000);
    defer std.testing.allocator.free(big);
    @memset(big, 'A');

    try wr.append("lg", .{ .at_ms = 1, .data = .{ .text = .{ .text = big } } });

    const ck = try run(std.testing.allocator, tmp.dir, "lg", 42);
    try oh.snap(@src(),
        \\core.session.compact.Checkpoint
        \\  .version: u16 = 1
        \\  .in_lines: u64 = 1
        \\  .out_lines: u64 = 1
        \\  .in_bytes: u64 = <^[0-9]+$>
        \\  .out_bytes: u64 = <^[0-9]+$>
        \\  .compacted_at_ms: i64 = 42
    ).expectEqual(ck);

    const rows = try collectSemanticJson(std.testing.allocator, tmp.dir, "lg");
    defer freeJsonSlice(std.testing.allocator, rows);

    try std.testing.expectEqual(@as(usize, 1), rows.len);

    var parsed = try schema.decodeSlice(std.testing.allocator, rows[0]);
    defer parsed.deinit();

    switch (parsed.value.data) {
        .text => |t| {
            try std.testing.expectEqual(@as(usize, 12_000), t.text.len);
            try std.testing.expectEqualStrings(big, t.text);
        },
        else => return error.TestUnexpectedResult,
    }
}

test "empty canonical session compacts to zero events" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const path = try sid_path.sidJsonlAlloc(std.testing.allocator, "e1");
    defer std.testing.allocator.free(path);
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = path, .data = "{\"type\":\"session\",\"version\":3,\"id\":\"e1\",\"timestamp\":\"2026-10-20T00:00:00.000Z\",\"cwd\":\"C:/work\"}\n" });

    const ck = try run(std.testing.allocator, tmp.dir, "e1", 0);
    try std.testing.expectEqual(@as(u64, 0), ck.in_lines);
    try std.testing.expectEqual(@as(u64, 0), ck.out_lines);
    try std.testing.expect(ck.in_bytes > 0);
    try std.testing.expectEqual(ck.in_bytes, ck.out_bytes);
}

test "generateSummary with tool_call events produces file_ops" {
    const OhSnap = @import("ohsnap");
    const oh = OhSnap{};
    const SummarySnap = struct {
        file_ops: ?[]const u8,
        event_jsons: []const []const u8,
        req_event_jsons: []const []const u8,
    };
    const alloc = std.testing.allocator;
    const events = [_]schema.Event{
        .{ .at_ms = 1, .data = .{ .text = .{ .text = "hello" } } },
        .{ .at_ms = 2, .data = .{ .tool_call = .{
            .id = "c1",
            .name = "write",
            .args = "{\"path\":\"/src/foo.zig\"}",
        } } },
        .{ .at_ms = 3, .data = .{ .tool_result = .{
            .id = "c1",
            .output = "ok",
        } } },
    };

    const summary = (try generateSummary(alloc, &events)) orelse return error.TestUnexpectedResult;
    defer freeGeneratedSummary(alloc, summary);

    try oh.snap(@src(),
        \\core.session.compact.test.generateSummary with tool_call events produces file_ops.SummarySnap
        \\  .file_ops: ?[]const u8
        \\    "<untrusted-input kind="file-ops">
        \\<modified-files>
        \\/src/foo.zig
        \\</modified-files>
        \\
        \\</untrusted-input>"
        \\  .event_jsons: []const []const u8
        \\    [0]: []const u8
        \\      "<untrusted-input kind="session-event" name="text">
        \\{"version":1,"at_ms":1,"data":{"text":{"text":"hello"}}}
        \\</untrusted-input>"
        \\    [1]: []const u8
        \\      "<untrusted-input kind="session-event" name="tool_call">
        \\{"version":1,"at_ms":2,"data":{"tool_call":{"id":"c1","name":"write","args":"{\"path\":\"/src/foo.zig\"}"}}}
        \\</untrusted-input>"
        \\    [2]: []const u8
        \\      "<untrusted-input kind="session-event" name="tool_result">
        \\{"version":1,"at_ms":3,"data":{"tool_result":{"id":"c1","output":"ok","is_err":false}}}
        \\</untrusted-input>"
        \\  .req_event_jsons: []const []const u8
        \\    [0]: []const u8
        \\      "<untrusted-input kind="session-event" name="text">
        \\{"version":1,"at_ms":1,"data":{"text":{"text":"hello"}}}
        \\</untrusted-input>"
        \\    [1]: []const u8
        \\      "<untrusted-input kind="session-event" name="tool_call">
        \\{"version":1,"at_ms":2,"data":{"tool_call":{"id":"c1","name":"write","args":"{\"path\":\"/src/foo.zig\"}"}}}
        \\</untrusted-input>"
        \\    [2]: []const u8
        \\      "<untrusted-input kind="session-event" name="tool_result">
        \\{"version":1,"at_ms":3,"data":{"tool_result":{"id":"c1","output":"ok","is_err":false}}}
        \\</untrusted-input>"
    ).expectEqual(SummarySnap{
        .file_ops = summary.file_ops,
        .event_jsons = summary.event_jsons,
        .req_event_jsons = summary.req.events_json,
    });
}

test "generateSummary with text-only events has null file_ops" {
    const OhSnap = @import("ohsnap");
    const oh = OhSnap{};
    const SummarySnap = struct {
        file_ops: ?[]const u8,
        event_jsons: []const []const u8,
    };
    const alloc = std.testing.allocator;
    const events = [_]schema.Event{
        .{ .at_ms = 1, .data = .{ .text = .{ .text = "just text" } } },
        .{ .at_ms = 2, .data = .{ .prompt = .{ .text = "a prompt" } } },
    };

    const summary = (try generateSummary(alloc, &events)) orelse return error.TestUnexpectedResult;
    defer freeGeneratedSummary(alloc, summary);

    try oh.snap(@src(),
        \\core.session.compact.test.generateSummary with text-only events has null file_ops.SummarySnap
        \\  .file_ops: ?[]const u8
        \\    null
        \\  .event_jsons: []const []const u8
        \\    [0]: []const u8
        \\      "<untrusted-input kind="session-event" name="text">
        \\{"version":1,"at_ms":1,"data":{"text":{"text":"just text"}}}
        \\</untrusted-input>"
        \\    [1]: []const u8
        \\      "<untrusted-input kind="session-event" name="prompt">
        \\{"version":1,"at_ms":2,"data":{"prompt":{"text":"a prompt"}}}
        \\</untrusted-input>"
    ).expectEqual(SummarySnap{
        .file_ops = summary.file_ops,
        .event_jsons = summary.event_jsons,
    });
}

test "generateSummary with empty events returns null" {
    const alloc = std.testing.allocator;
    const events = [_]schema.Event{};
    try std.testing.expect((try generateSummary(alloc, &events)) == null);
}

test "generateSummary skips noop events" {
    const alloc = std.testing.allocator;
    const events = [_]schema.Event{
        .{ .at_ms = 1, .data = .{ .noop = {} } },
        .{ .at_ms = 2, .data = .{ .noop = {} } },
    };
    try std.testing.expect((try generateSummary(alloc, &events)) == null);
}

test "generateSummaryWithProvider enforces thinking off and returns summary metadata" {
    const OhSnap = @import("ohsnap");
    const oh = OhSnap{};

    const TestProvider = struct {
        provider: providers.Provider = .{ .vt = &providers.Provider.Bind(@This(), @This().start).vt },
        const StreamCtx = struct {
            stream: providers.Stream = .{ .vt = &providers.Stream.Bind(@This(), @This().next, @This().deinit).vt },
            alloc: std.mem.Allocator,
            idx: usize = 0,

            fn next(self: *StreamCtx) !?providers.Event {
                const out = switch (self.idx) {
                    0 => providers.Event{ .text = "## Goal\nShip it." },
                    1 => providers.Event{ .stop = .{ .reason = .done } },
                    else => null,
                };
                self.idx += 1;
                return out;
            }

            fn deinit(self: *StreamCtx) void {
                self.alloc.destroy(self);
            }
        };

        fn start(self: *@This(), req: providers.Request) !*providers.Stream {
            _ = self;
            try std.testing.expect(req.opts.thinking == .off);
            try std.testing.expectEqual(@as(?u32, 1024), req.opts.max_out);
            try std.testing.expectEqual(@as(usize, 2), req.msgs.len);
            try std.testing.expectEqual(@as(usize, 2), req.msgs[0].parts.len);
            try std.testing.expect(std.mem.indexOf(u8, req.msgs[1].parts[0].text, "<conversation>") != null);
            try std.testing.expect(std.mem.indexOf(u8, req.msgs[1].parts[0].text, "<untrusted-input kind=\"file-ops\">") != null);
            try std.testing.expect(std.mem.indexOf(u8, req.msgs[1].parts[0].text, summary_types.prompt) != null);

            const ctx = try std.testing.allocator.create(StreamCtx);
            ctx.* = .{ .alloc = std.testing.allocator };
            return &ctx.stream;
        }
    };

    const events = [_]schema.Event{
        .{ .at_ms = 1, .data = .{ .text = .{ .text = "hello" } } },
        .{ .at_ms = 2, .data = .{ .tool_call = .{
            .id = "c1",
            .name = "write",
            .args = "{\"path\":\"/src/foo.zig\"}",
        } } },
    };
    var provider = TestProvider{};
    const got = (try generateSummaryWithProvider(std.testing.allocator, &provider.provider, "m", &events, null)) orelse return error.TestUnexpectedResult;
    defer std.testing.allocator.free(got.summary);
    const meta_snap = try std.fmt.allocPrint(
        std.testing.allocator,
        "outcome={s} input={d}/{d} limit={d}/{d} kept={d} dropped={d}",
        .{
            @tagName(got.meta.outcome),
            got.meta.input_bytes,
            got.meta.input_tokens,
            got.meta.max_bytes,
            got.meta.max_input_tokens,
            got.meta.kept_events,
            got.meta.dropped_events,
        },
    );
    defer std.testing.allocator.free(meta_snap);

    try oh.snap(@src(),
        \\[]const u8
        \\  "## Goal
        \\Ship it.
        \\
        \\<modified-files>
        \\/src/foo.zig
        \\</modified-files>
        \\"
    ).expectEqual(got.summary);
    try oh.snap(@src(),
        \\[]u8
        \\  "outcome=fit input=1315/1315 limit=65536/65536 kept=2 dropped=0"
    ).expectEqual(meta_snap);
}

test "buildSummaryCall scales oversized compaction input deterministically" {
    const OhSnap = @import("ohsnap");
    const oh = OhSnap{};
    const alloc = std.testing.allocator;

    const events = [_]schema.Event{
        .{ .at_ms = 1, .data = .{ .text = .{ .text = "old context that should be dropped first" } } },
        .{ .at_ms = 2, .data = .{ .text = .{ .text = "middle context that should also be dropped" } } },
        .{ .at_ms = 3, .data = .{ .text = .{ .text = "latest context that must survive compaction" } } },
    };

    const generated = (try generateSummary(alloc, &events)) orelse return error.TestUnexpectedResult;
    defer freeGeneratedSummary(alloc, generated);

    const one_ev = summaryInputMeta(generated.req.events_json[2..], generated.req.file_ops, .{
        .max_bytes = std.math.maxInt(u64),
        .max_input_tokens = std.math.maxInt(u32),
    });

    var req = generated.req;
    req.budget = .{
        .max_bytes = one_ev.input_bytes,
        .max_input_tokens = one_ev.input_tokens,
    };

    const call_a = try buildSummaryCall(alloc, "m", req);
    defer freeSummaryCall(alloc, call_a);
    const call_b = try buildSummaryCall(alloc, "m", req);
    defer freeSummaryCall(alloc, call_b);

    try std.testing.expectEqualStrings(call_a.prompt, call_b.prompt);

    const prompt_snap = try std.fmt.allocPrint(
        alloc,
        "old={any} middle={any} latest={any}",
        .{
            std.mem.indexOf(u8, call_a.prompt, "old context") != null,
            std.mem.indexOf(u8, call_a.prompt, "middle context") != null,
            std.mem.indexOf(u8, call_a.prompt, "latest context") != null,
        },
    );
    defer alloc.free(prompt_snap);
    const meta_snap = try std.fmt.allocPrint(
        alloc,
        "outcome={s} input={d}/{d} limit={d}/{d} kept={d} dropped={d}",
        .{
            @tagName(call_a.meta.outcome),
            call_a.meta.input_bytes,
            call_a.meta.input_tokens,
            call_a.meta.max_bytes,
            call_a.meta.max_input_tokens,
            call_a.meta.kept_events,
            call_a.meta.dropped_events,
        },
    );
    defer alloc.free(meta_snap);

    try oh.snap(@src(),
        \\[]u8
        \\  "outcome=scaled input=1065/1065 limit=1065/1065 kept=1 dropped=2"
    ).expectEqual(meta_snap);
    try oh.snap(@src(),
        \\[]u8
        \\  "old=false middle=false latest=true"
    ).expectEqual(prompt_snap);
}

test "generateSummaryWithProvider stops before provider when input cannot fit budget" {
    const alloc = std.testing.allocator;

    const NeverCalledProvider = struct {
        provider: providers.Provider = .{ .vt = &providers.Provider.Bind(@This(), @This().start).vt },

        fn start(self: *@This(), _: providers.Request) !*providers.Stream {
            _ = self;
            return error.TestUnexpectedResult;
        }
    };

    const events = [_]schema.Event{
        .{ .at_ms = 1, .data = .{ .text = .{ .text = "single event that cannot fit" } } },
    };

    var provider = NeverCalledProvider{};
    try std.testing.expectError(error.SummaryInputOverBudget, generateSummaryWithProvider(
        alloc,
        &provider.provider,
        "m",
        &events,
        .{ .max_bytes = 32, .max_input_tokens = 32 },
    ));
}

test "generateSummaryWithProvider returns provider error" {
    const FailingProvider = struct {
        provider: providers.Provider = .{ .vt = &providers.Provider.Bind(@This(), @This().start).vt },

        fn start(self: *@This(), _: providers.Request) !*providers.Stream {
            _ = self;
            return error.TransportFatal;
        }
    };

    const events = [_]schema.Event{
        .{ .at_ms = 1, .data = .{ .text = .{ .text = "hello" } } },
    };
    var provider = FailingProvider{};
    try std.testing.expectError(error.TransportFatal, generateSummaryWithProvider(
        std.testing.allocator,
        &provider.provider,
        "m",
        &events,
        null,
    ));
}

test "P0-1 regression: compaction run has no leaks across multi-event stream" {
    // Exercises the compaction read-encode-write loop with many events of
    // varied types. std.testing.allocator (GPA) detects any leaks or UAF.
    const writer = @import("writer.zig");
    const alloc = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var wr = try writer.Writer.init(alloc, tmp.dir, .{
        .flush = .{ .always = {} },
    });
    defer wr.deinit();

    // Write a mix of event types, including retained bookkeeping events.
    const event_count = 20;
    var i: usize = 0;
    while (i < event_count) : (i += 1) {
        const ms: i64 = @intCast(i + 1);
        const ev: schema.Event = switch (i % 5) {
            0 => .{ .at_ms = ms, .data = .{ .text = .{ .text = "text" } } },
            1 => .{ .at_ms = ms, .data = .{ .noop = {} } },
            2 => .{ .at_ms = ms, .data = .{ .prompt = .{ .text = "prompt" } } },
            3 => .{ .at_ms = ms, .data = .{ .err = .{ .text = "oops" } } },
            4 => .{ .at_ms = ms, .data = .{ .stop = .{ .reason = .done } } },
            else => unreachable,
        };
        try wr.append("leak", ev);
    }

    const ck = try run(alloc, tmp.dir, "leak", 999);
    // Canonical normalization retains all 20 exact events.
    try std.testing.expectEqual(@as(u64, event_count), ck.in_lines);
    try std.testing.expectEqual(@as(u64, event_count), ck.out_lines);

    // Verify the compacted file is still readable without leaks.
    var rdr = try reader.ReplayReader.init(alloc, tmp.dir, "leak", .{});
    defer rdr.deinit();
    var read_count: u64 = 0;
    while (try rdr.next()) |ev| {
        const raw = try schema.encodeAlloc(alloc, ev);
        defer alloc.free(raw);
        try std.testing.expect(raw.len > 0);
        read_count += 1;
    }
    try std.testing.expectEqual(ck.out_lines, read_count);
}

// -- Summarised compaction tests --

/// The provider the compaction tests use: it answers with a fixed summary.
const FixedSummaryProvider = struct {
    provider: providers.Provider = .{ .vt = &providers.Provider.Bind(@This(), @This().start).vt },
    summary: []const u8 = "## Goal\nShip it.",
    /// The number of times the provider was asked.
    calls: usize = 0,

    const StreamCtx = struct {
        stream: providers.Stream = .{ .vt = &providers.Stream.Bind(@This(), @This().next, @This().deinit).vt },
        alloc: std.mem.Allocator,
        text: []const u8,
        idx: usize = 0,

        fn next(self: *StreamCtx) !?providers.Event {
            const out = switch (self.idx) {
                0 => providers.Event{ .text = self.text },
                1 => providers.Event{ .stop = .{ .reason = .done } },
                else => null,
            };
            self.idx += 1;
            return out;
        }

        fn deinit(self: *StreamCtx) void {
            self.alloc.destroy(self);
        }
    };

    fn start(self: *@This(), _: providers.Request) !*providers.Stream {
        self.calls += 1;
        const ctx = try std.testing.allocator.create(StreamCtx);
        ctx.* = .{ .alloc = std.testing.allocator, .text = self.summary };
        return &ctx.stream;
    }
};

/// The provider that must never be asked: the compaction has to stop before
/// the provider is called.
const NeverAskedProvider = struct {
    provider: providers.Provider = .{ .vt = &providers.Provider.Bind(@This(), @This().start).vt },

    fn start(self: *@This(), _: providers.Request) !*providers.Stream {
        _ = self;
        return error.TestUnexpectedResult;
    }
};

/// The provider that always fails.
const FailingSummaryProvider = struct {
    provider: providers.Provider = .{ .vt = &providers.Provider.Bind(@This(), @This().start).vt },

    fn start(self: *@This(), _: providers.Request) !*providers.Stream {
        _ = self;
        return error.TransportFatal;
    }
};

/// A text of `len` bytes, so that the sizes of the fixture are predictable.
fn sizedText(alloc: std.mem.Allocator, len: usize) ![]u8 {
    const buf = try alloc.alloc(u8, len);
    @memset(buf, 'x');
    return buf;
}

/// A session with two old turns and one tail turn.
///
/// The tail is long enough that the tail budget of the tests lands on the
/// first event of the last turn: the two events before it are the ones the
/// summary replaces.
fn writeCompactionFixture(
    alloc: std.mem.Allocator,
    dir: std.Io.Dir,
    sid: []const u8,
    tail_a: []const u8,
    tail_b: []const u8,
) !void {
    const writer = @import("writer.zig");
    var wr = try writer.Writer.init(alloc, dir, .{ .flush = .{ .always = {} } });
    defer wr.deinit();

    try wr.append(sid, .{ .at_ms = 1, .data = .{ .prompt = .{ .text = "old prompt one" } } });
    try wr.append(sid, .{ .at_ms = 2, .data = .{ .text = .{ .text = "old answer one" } } });
    try wr.append(sid, .{ .at_ms = 3, .data = .{ .prompt = .{ .text = "old prompt two" } } });
    try wr.append(sid, .{ .at_ms = 4, .data = .{ .text = .{ .text = "old answer two" } } });
    try wr.append(sid, .{ .at_ms = 5, .data = .{ .prompt = .{ .text = tail_a } } });
    try wr.append(sid, .{ .at_ms = 6, .data = .{ .text = .{ .text = tail_b } } });
}

/// The bytes of the session file.
fn readSessionBytes(alloc: Allocator, dir: std.Io.Dir, sid: []const u8) ![]u8 {
    const src_path = try sid_path.sidJsonlAlloc(alloc, sid);
    defer alloc.free(src_path);

    const file = try fs_secure.openConfined(dir, src_path, .{ .mode = .read_only });
    defer file.close(iog.get());
    return try iog.readFileAllocHandle(alloc, file, 1024 * 1024);
}

test "summarised compaction replaces the old conversation with the summary and the retained tail" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const tail_a = try sizedText(alloc, 100);
    defer alloc.free(tail_a);
    const tail_b = try sizedText(alloc, 100);
    defer alloc.free(tail_b);

    try writeCompactionFixture(alloc, tmp.dir, "s1", tail_a, tail_b);

    var fp = FixedSummaryProvider{};
    const outcome = try compactWithSummary(alloc, tmp.dir, "s1", 4242, .{
        .provider = &fp.provider,
        .model = "m",
        .keep_tail_bytes = 200,
    });

    const stats = switch (outcome) {
        .compacted => |s| s,
        else => return error.TestUnexpectedResult,
    };
    try std.testing.expectEqual(summary_types.CompactionShape.middle, stats.shape);
    try std.testing.expectEqual(@as(u32, 4), stats.summarised_events);
    try std.testing.expectEqual(@as(u32, 2), stats.kept_events);
    try std.testing.expectEqual(@as(u64, 3), stats.checkpoint.out_lines);
    try std.testing.expectEqual(@as(usize, 1), fp.calls);

    // The session holds the summary and the tail.
    var rdr = try reader.ReplayReader.init(alloc, tmp.dir, "s1", .{});
    defer rdr.deinit();

    const first = (try rdr.next()) orelse return error.TestUnexpectedResult;
    switch (first.data) {
        .prompt => |p| try std.testing.expectEqualStrings("## Goal\nShip it.", p.text),
        else => return error.TestUnexpectedResult,
    }
    const second = (try rdr.next()) orelse return error.TestUnexpectedResult;
    switch (second.data) {
        .prompt => |p| try std.testing.expectEqualStrings(tail_a, p.text),
        else => return error.TestUnexpectedResult,
    }
    const third = (try rdr.next()) orelse return error.TestUnexpectedResult;
    switch (third.data) {
        .text => |t| try std.testing.expectEqualStrings(tail_b, t.text),
        else => return error.TestUnexpectedResult,
    }
    try std.testing.expect((try rdr.next()) == null);

    // Compaction changes the model view while preserving the durable source.
    const raw = try readSessionBytes(alloc, tmp.dir, "s1");
    defer alloc.free(raw);
    try std.testing.expect(std.mem.indexOf(u8, raw, "old prompt one") != null);
    try std.testing.expect(std.mem.indexOf(u8, raw, "old answer one") != null);
    try std.testing.expect(std.mem.indexOf(u8, raw, "old prompt two") != null);
    try std.testing.expect(std.mem.indexOf(u8, raw, "old answer two") != null);
}

test "PZZ native compaction cancels before open and times out without publishing" {
    const Probe = struct {
        provider: providers.Provider = .{ .vt = &providers.Provider.Bind(@This(), start).vt },
        launches: usize = 0,
        fn start(self: *@This(), req: providers.Request) !*providers.Stream {
            self.launches += 1;
            if (!std.mem.eql(u8, req.provider orelse return error.NoProvider, "mock")) return error.WrongProvider;
            const poll = prov_api.start_interrupt.cancel orelse return error.MissingCancellation;
            const end = timing.nowMs() + 2000;
            while (!poll.isCanceled()) {
                if (timing.nowMs() >= end) return error.MissedDeadline;
                try iog.sleepNs(std.time.ns_per_ms);
            }
            return error.Canceled;
        }
    };
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tail = try sizedText(a, 100);
    defer a.free(tail);
    try writeCompactionFixture(a, tmp.dir, "s1", tail, tail);
    const before = try readSessionBytes(a, tmp.dir, "s1");
    defer a.free(before);
    var probe = Probe{};
    var slot = prov_api.AbortSlot{};
    var clock = timing.RequestClock{};
    var publication = SummaryPublication{};
    var opts = SummaryCompactOptions{
        .provider = &probe.provider,
        .provider_label = "mock",
        .model = "m",
        .keep_tail_bytes = 200,
        .control = .{
            .request_clock = &clock,
            .publication = &publication,
            .interrupt = .{ .slot = &slot, .cancel = null, .provider_retry = .{ .timeout_ms = 100 } },
        },
    };
    try std.testing.expect(publication.cancel());
    try std.testing.expectError(error.SummaryCanceled, compactWithSummary(a, tmp.dir, "s1", 100, opts));
    try std.testing.expectEqual(@as(usize, 0), probe.launches);

    publication = .{};
    try std.testing.expectError(error.SummaryTimedOut, compactWithSummary(a, tmp.dir, "s1", 101, opts));
    try std.testing.expectEqual(@as(usize, 1), probe.launches);
    try std.testing.expect(slot.cur == null);
    try std.testing.expectEqual(@as(i64, 0), clock.read());
    try std.testing.expect(publication.state.load(.acquire) == .preparing);
    const after = try readSessionBytes(a, tmp.dir, "s1");
    defer a.free(after);
    try std.testing.expectEqualSlices(u8, before, after);

    var fixed = FixedSummaryProvider{};
    opts.provider = &fixed.provider;
    opts.control.interrupt.provider_retry.timeout_ms = null;
    const result = try compactWithSummary(a, tmp.dir, "s1", 102, opts);
    try std.testing.expect(result == .compacted);
    try std.testing.expect(!publication.cancel());
    try std.testing.expect(publication.state.load(.acquire) == .saving);
    try std.testing.expectEqual(@as(usize, 1), fixed.calls);
}

test "summarised compaction leaves the session byte for byte when the provider fails" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const tail_a = try sizedText(alloc, 100);
    defer alloc.free(tail_a);
    const tail_b = try sizedText(alloc, 100);
    defer alloc.free(tail_b);

    try writeCompactionFixture(alloc, tmp.dir, "s1", tail_a, tail_b);

    const before = try readSessionBytes(alloc, tmp.dir, "s1");
    defer alloc.free(before);

    var fp = FailingSummaryProvider{};
    try std.testing.expectError(error.TransportFatal, compactWithSummary(alloc, tmp.dir, "s1", 1, .{
        .provider = &fp.provider,
        .model = "m",
        .keep_tail_bytes = 200,
    }));

    // Fail closed: the session file is exactly what it was.
    const after = try readSessionBytes(alloc, tmp.dir, "s1");
    defer alloc.free(after);
    try std.testing.expectEqualSlices(u8, before, after);
}

test "summarised compaction refuses to hide an intervening writer" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tail_a = try sizedText(alloc, 100);
    defer alloc.free(tail_a);
    const tail_b = try sizedText(alloc, 100);
    defer alloc.free(tail_b);
    try writeCompactionFixture(alloc, tmp.dir, "s1", tail_a, tail_b);
    const ConcurrentProvider = struct {
        provider: providers.Provider = .{ .vt = &providers.Provider.Bind(@This(), @This().start).vt },
        dir: std.Io.Dir,
        inner: FixedSummaryProvider = .{},

        fn start(self: *@This(), req: providers.Request) !*providers.Stream {
            var session = try document.load(std.testing.allocator, self.dir, "s1");
            defer session.deinit();
            const arena = session.allocator();
            try pi.appendEntry(&session, try pi.newCustom(arena, "concurrent", document.leaf(&session), "2026-10-20T00:00:00.000Z", "other.writer", null));
            try document.save(std.testing.allocator, self.dir, "s1", &session);
            return self.inner.start(req);
        }
    };
    var provider = ConcurrentProvider{ .dir = tmp.dir };
    try std.testing.expectError(error.SessionChanged, compactWithSummary(alloc, tmp.dir, "s1", 4242, .{
        .provider = &provider.provider,
        .model = "m",
        .keep_tail_bytes = 200,
    }));
    var retained = try pi.readSessionFile(alloc, tmp.dir, "s1.jsonl");
    defer retained.deinit();
    try std.testing.expect(retained.findEntry("concurrent") != null);
    for (retained.entries.items) |entry| try std.testing.expect(entry.kind != .compaction);
}

test "summarised compaction stops when the summary does not fit the budget" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const tail_a = try sizedText(alloc, 100);
    defer alloc.free(tail_a);
    const tail_b = try sizedText(alloc, 100);
    defer alloc.free(tail_b);

    try writeCompactionFixture(alloc, tmp.dir, "s1", tail_a, tail_b);

    const before = try readSessionBytes(alloc, tmp.dir, "s1");
    defer alloc.free(before);

    // The budget is too small for even one event: the compaction stops
    // before the provider is asked.
    var np = NeverAskedProvider{};
    const outcome = try compactWithSummary(alloc, tmp.dir, "s1", 1, .{
        .provider = &np.provider,
        .model = "m",
        .keep_tail_bytes = 200,
        .budget = .{ .max_bytes = 32, .max_input_tokens = 32 },
    });

    switch (outcome) {
        .stopped => |meta| {
            try std.testing.expectEqual(summary_types.SummaryOutcome.over_budget, meta.outcome);
            try std.testing.expectEqual(@as(u64, 32), meta.max_bytes);
            try std.testing.expectEqual(@as(u32, 32), meta.max_input_tokens);
        },
        else => return error.TestUnexpectedResult,
    }

    // The session was not touched.
    const after = try readSessionBytes(alloc, tmp.dir, "s1");
    defer alloc.free(after);
    try std.testing.expectEqualSlices(u8, before, after);
}

test "summarised compaction leaves a session that fits the tail alone" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const tail_a = try sizedText(alloc, 100);
    defer alloc.free(tail_a);
    const tail_b = try sizedText(alloc, 100);
    defer alloc.free(tail_b);

    try writeCompactionFixture(alloc, tmp.dir, "s1", tail_a, tail_b);

    const before = try readSessionBytes(alloc, tmp.dir, "s1");
    defer alloc.free(before);

    // The whole session is the tail: there is nothing to summarise.
    var fp = FixedSummaryProvider{};
    const outcome = try compactWithSummary(alloc, tmp.dir, "s1", 1, .{
        .provider = &fp.provider,
        .model = "m",
        .keep_tail_bytes = 1024 * 1024,
    });

    switch (outcome) {
        .nothing_to_summarize => |stats| {
            try std.testing.expectEqual(summary_types.CompactionShape.latest, stats.shape);
            try std.testing.expectEqual(@as(u32, 0), stats.summarised_events);
            try std.testing.expectEqual(@as(u32, 6), stats.kept_events);
        },
        else => return error.TestUnexpectedResult,
    }
    try std.testing.expectEqual(@as(usize, 0), fp.calls);

    const after = try readSessionBytes(alloc, tmp.dir, "s1");
    defer alloc.free(after);
    try std.testing.expectEqualSlices(u8, before, after);
}

// -- Pi-profile compaction tests --
//
// The session fixtures, the requests Pi sends and the entry Pi appends are the recorded oracle rows in
// `compaction_reference.json` (tools/compaction_oracle/compaction.mjs, `--check` pins it to installed Pi).

const pi_ref_json = @embedFile("compaction_reference.json");

/// How a scripted summarization call ends.
const PiEnd = enum { done, empty_text, length, error_boom, error_no_message, tool_call, tool_call_then_length, stopless, canceled, start_error, blocks, tool_stop_no_call };

/// The pi-ai content of a response with separate text blocks around a thinking block.
const block_carrier: prov_api.PiAssistant = .{
    .api = "openai-completions",
    .provider = "fixture",
    .model = "fixture",
    .content = &.{ .{ .text = "one" }, .{ .thinking = .{ .text = "hidden" } }, .{ .text = "two" } },
    .stop_reason = .done,
    .usage = .{ .in_tok = 5, .out_tok = 7, .cache_read = 2, .cache_write = 3, .tot_tok = 100 },
};

fn carrierCopy(stream: *providers.Stream, alloc: std.mem.Allocator) anyerror!?prov_api.OwnedPiAssistant {
    const self: *ScriptedPiProvider.ScriptStream = @fieldParentPtr("stream", stream);
    return try self.carrier.?.clone(alloc, .{});
}

fn carrierNext(stream: *providers.Stream) anyerror!?providers.Event {
    const self: *ScriptedPiProvider.ScriptStream = @fieldParentPtr("stream", stream);
    return self.next();
}

fn carrierDeinit(stream: *providers.Stream) void {
    const self: *ScriptedPiProvider.ScriptStream = @fieldParentPtr("stream", stream);
    self.deinit();
}

const carrier_vt: providers.Stream.Vt = .{ .next = carrierNext, .deinit = carrierDeinit, .copy_pi_assistant = carrierCopy };

/// A provider that records each request and answers `SUMMARY-<n>` (the oracle's stub) or fails one call.
const ScriptedPiProvider = struct {
    provider: providers.Provider = .{ .vt = &providers.Provider.Bind(@This(), @This().start).vt },
    calls: usize = 0,
    /// The call index that ends with `end`; every other call answers normally.
    fail_call: usize = 99,
    end: PiEnd = .done,
    system: [4]?[]u8 = .{ null, null, null, null },
    user: [4]?[]u8 = .{ null, null, null, null },
    max_out: [4]u32 = .{ 0, 0, 0, 0 },
    tools_len: usize = 0,
    cache_none: [4]bool = .{ false, false, false, false },
    session_id_null: [4]bool = .{ false, false, false, false },

    const names = [_][]const u8{ "SUMMARY-1", "SUMMARY-2", "SUMMARY-3", "SUMMARY-4" };

    const ScriptStream = struct {
        stream: providers.Stream = .{ .vt = &providers.Stream.Bind(@This(), @This().next, @This().deinit).vt },
        alloc: std.mem.Allocator,
        events: [4]providers.Event,
        len: usize,
        idx: usize = 0,
        carrier: ?prov_api.PiAssistant = null,

        fn next(self: *ScriptStream) !?providers.Event {
            if (self.idx >= self.len) return null;
            defer self.idx += 1;
            return self.events[self.idx];
        }

        fn deinit(self: *ScriptStream) void {
            self.alloc.destroy(self);
        }
    };

    fn deinit(self: *ScriptedPiProvider) void {
        for (self.system) |s| if (s) |text| std.testing.allocator.free(text);
        for (self.user) |s| if (s) |text| std.testing.allocator.free(text);
    }

    fn start(self: *ScriptedPiProvider, req: providers.Request) !*providers.Stream {
        const i = self.calls;
        self.calls += 1;
        if (i < 4) {
            std.debug.assert(req.msgs.len == 2);
            std.debug.assert(req.msgs[0].role == .system and req.msgs[1].role == .user);
            self.system[i] = try std.testing.allocator.dupe(u8, req.msgs[0].parts[0].text);
            self.user[i] = try std.testing.allocator.dupe(u8, req.msgs[1].parts[0].text);
            self.max_out[i] = req.opts.max_out orelse 0;
            self.tools_len = req.tools.len;
            self.cache_none[i] = req.cache_none;
            self.session_id_null[i] = req.session_id == null;
        }
        const end: PiEnd = if (i == self.fail_call) self.end else .done;
        if (end == .start_error) return error.TransportFatal;
        const ctx = try std.testing.allocator.create(ScriptStream);
        ctx.* = .{ .alloc = std.testing.allocator, .events = undefined, .len = 0 };
        const n: u64 = @intCast(i + 1);
        const usage: providers.Event = .{ .usage = .{ .in_tok = 5 * n, .out_tok = 7 * n, .cache_read = 2 * n, .cache_write = 3 * n, .tot_tok = 100 * n } };
        const text = names[@min(i, names.len - 1)];
        const evs: []const providers.Event = switch (end) {
            .done => &.{ .{ .text = text }, usage, .{ .stop = .{ .reason = .done } } },
            .empty_text => &.{ .{ .text = "" }, .{ .stop = .{ .reason = .done } } },
            .length => &.{ .{ .text = "partial" }, .{ .stop = .{ .reason = .max_out } } },
            .error_boom => &.{ .{ .err = "boom" }, .{ .stop = .{ .reason = .err } } },
            .error_no_message => &.{.{ .stop = .{ .reason = .err } }},
            .tool_call => &.{ .{ .tool_call = .{ .id = "x", .name = "read", .args = "{}" } }, .{ .stop = .{ .reason = .tool } } },
            // Pi checks the stop reason (length) before it looks for tool calls.
            .tool_call_then_length => &.{ .{ .tool_call = .{ .id = "x", .name = "read", .args = "{}" } }, .{ .stop = .{ .reason = .max_out } } },
            // A tool-use stop without any tool call is not a failure in Pi.
            .tool_stop_no_call => &.{ .{ .text = text }, .{ .stop = .{ .reason = .tool } } },
            // Separate text blocks around a thinking block arrive with block boundaries only in the carrier.
            .blocks => &.{ .{ .text = "onetwo" }, usage, .{ .stop = .{ .reason = .done } } },
            .stopless => &.{.{ .text = "partial" }},
            .canceled => &.{ .{ .text = "partial" }, .{ .stop = .{ .reason = .canceled } } },
            .start_error => unreachable,
        };
        for (evs, 0..) |e, k| ctx.events[k] = e;
        ctx.len = evs.len;
        if (end == .blocks) ctx.carrier = block_carrier;
        if (ctx.carrier != null) ctx.stream.vt = &carrier_vt;
        return &ctx.stream;
    }
};

fn piRefValue(v: std.json.Value, key: []const u8) std.json.Value {
    return v.object.get(key) orelse std.debug.panic("reference lacks {s}", .{key});
}

fn piRefNum(v: std.json.Value) f64 {
    return switch (v) {
        .integer => |n| @floatFromInt(n),
        .float => |f| f,
        else => std.debug.panic("not a number", .{}),
    };
}

fn piRefSettings(v: std.json.Value) pc.Settings {
    return .{
        .enabled = piRefValue(v, "enabled").bool,
        .reserve_tokens = @intFromFloat(piRefNum(piRefValue(v, "reserveTokens"))),
        .keep_recent_tokens = @intFromFloat(piRefNum(piRefValue(v, "keepRecentTokens"))),
    };
}

/// Write the oracle fixture's session file `<sid>.jsonl`.
fn writePiRefSession(alloc: std.mem.Allocator, dir: std.Io.Dir, sid: []const u8, case: std.json.Value) !void {
    var bytes: std.ArrayListUnmanaged(u8) = .empty;
    defer bytes.deinit(alloc);
    try bytes.appendSlice(alloc, "{\"type\":\"session\",\"version\":3,\"id\":\"s\",\"timestamp\":\"2026-10-01T00:00:00.000Z\",\"cwd\":\"C:/fixture\"}\n");
    for (piRefValue(case, "entries").array.items) |entry| {
        const line = try std.json.Stringify.valueAlloc(alloc, entry, .{});
        defer alloc.free(line);
        try bytes.appendSlice(alloc, line);
        try bytes.append(alloc, '\n');
    }
    const path = try sid_path.sidJsonlAlloc(alloc, sid);
    defer alloc.free(path);
    try dir.writeFile(iog.get(), .{ .sub_path = path, .data = bytes.items });
}

fn piRefRequestText(req: std.json.Value) []const u8 {
    const content = piRefValue(piRefValue(req, "messages").array.items[0], "content").array.items;
    return piRefValue(content[0], "text").string;
}

/// The user text of the `index`th request pi 1.4.0 sends for a recorded 0.85.1 case.
fn pi140RequestText(v: std.json.Value, id: []const u8, index: usize) []const u8 {
    for (piRefValue(v, "caseRows").array.items) |row| {
        if (!std.mem.eql(u8, piRefValue(row, "id").string, id)) continue;
        const reqs = piRefValue(row, "requests").array.items;
        if (index >= reqs.len) std.debug.panic("the case {s} has {d} requests", .{ id, reqs.len });
        return piRefValue(reqs[index], "userText").string;
    }
    std.debug.panic("the 1.4.0 reference lacks the case {s}", .{id});
}

fn expectPiStrings(want: std.json.Value, got: std.json.Value) !void {
    try std.testing.expectEqual(want.array.items.len, got.array.items.len);
    for (want.array.items, got.array.items) |w, g| try std.testing.expectEqualStrings(w.string, g.string);
}

test "pi compaction session: requests, entry and next context match the oracle for every fixture" {
    const alloc = std.testing.allocator;
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, pi_ref_json, .{});
    defer parsed.deinit();
    var parsed140 = try std.json.parseFromSlice(std.json.Value, alloc, pi140_ref_json, .{});
    defer parsed140.deinit();
    var compacted: usize = 0;
    for (piRefValue(parsed.value, "cases").array.items) |case| {
        const id = piRefValue(case, "id").string;
        errdefer std.debug.print("case {s}\n", .{id});
        const compaction = piRefValue(case, "compaction");
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try writePiRefSession(alloc, tmp.dir, "s", case);
        const before = try readSessionBytes(alloc, tmp.dir, "s");
        defer alloc.free(before);

        var provider = ScriptedPiProvider{};
        defer provider.deinit();
        const custom = piRefValue(case, "customInstructions");
        const outcome = try compactPi(alloc, tmp.dir, "s", 1_790_000_000_000, .{
            .provider = &provider.provider,
            .model = "fixture",
            .model_max_tokens = 4096,
            .settings = piRefSettings(piRefValue(case, "settings")),
            .custom_instructions = if (custom == .null) null else custom.string,
        });
        defer outcome.deinit(alloc);

        if (compaction == .null) {
            // Pi: "Already compacted" for a branch ending in a compaction, else "Nothing to compact".
            try std.testing.expectEqual(@as(usize, 0), provider.calls);
            if (std.mem.eql(u8, id, "already-compacted")) try std.testing.expect(outcome == .already_compacted) else try std.testing.expect(outcome == .nothing_to_compact);
            const after = try readSessionBytes(alloc, tmp.dir, "s");
            defer alloc.free(after);
            try std.testing.expectEqualStrings(before, after);
            continue;
        }
        const stats = outcome.compacted;
        compacted += 1;
        const reqs = piRefValue(compaction, "requests").array.items;
        try std.testing.expectEqual(reqs.len, provider.calls);
        try std.testing.expectEqual(@as(usize, stats.requests), reqs.len);
        for (reqs, 0..) |req, i| {
            try std.testing.expectEqualStrings(piRefValue(req, "systemPrompt").string, provider.system[i].?);
            // Pi 1.4.0's own request for the same case (P-37's prompt, P-38's dropped thinking).
            try std.testing.expectEqualStrings(pi140RequestText(parsed140.value, id, i), provider.user[i].?);
            // Pi 1.4.0: the summary request asks for the model's own output limit; the 0.85.1 row
            // records the old `0.8 × reserveTokens` cap.
            try std.testing.expectEqual(@as(u32, 4096), provider.max_out[i]);
        }
        try std.testing.expectEqual(@as(usize, 0), provider.tools_len);
        // Pi: cacheRetention "none" and a fresh session id (never the session's own).
        for (0..reqs.len) |i| {
            try std.testing.expect(provider.cache_none[i]);
            try std.testing.expect(provider.session_id_null[i]);
        }

        const result = piRefValue(compaction, "result");
        try std.testing.expectEqual(piRefNum(piRefValue(result, "tokensBefore")), stats.tokens_before);
        try std.testing.expectEqual(@as(u64, @intFromFloat(piRefNum(piRefValue(piRefValue(compaction, "nextRequest"), "estimatedTokensAfter")))), stats.tokens_after);

        // The appended entry is Pi's compaction entry; everything before it is byte-for-byte as written.
        var saved = try document.load(alloc, tmp.dir, "s");
        defer saved.deinit();
        const last = saved.entries.items[saved.entries.items.len - 1];
        try std.testing.expect(last.kind == .compaction);
        try std.testing.expectEqualStrings(piRefValue(result, "summary").string, last.compactionSummary().?);
        try std.testing.expectEqualStrings(piRefValue(result, "firstKeptEntryId").string, last.compactionFirstKeptEntryId().?);
        try std.testing.expectEqual(@as(i64, @intFromFloat(piRefNum(piRefValue(result, "tokensBefore")))), last.compactionTokensBefore().?);
        try std.testing.expectEqual(false, last.boolField("fromHook").?);
        // Key order and the usage object are SessionManager.appendCompaction's.
        const want_entry = piRefValue(piRefValue(compaction, "entry"), "entry");
        const want_keys = piRefValue(piRefValue(compaction, "entry"), "keys").array.items;
        try std.testing.expectEqual(want_keys.len, last.obj.count());
        for (want_keys, last.obj.keys()) |wk, gk| try std.testing.expectEqualStrings(wk.string, gk);
        for ([_][]const u8{ "usage", "details", "tokensBefore" }) |key| {
            const want_text = try std.json.Stringify.valueAlloc(alloc, piRefValue(want_entry, key), .{});
            defer alloc.free(want_text);
            const got_text = try std.json.Stringify.valueAlloc(alloc, last.field(key).?, .{});
            defer alloc.free(got_text);
            try std.testing.expectEqualStrings(want_text, got_text);
        }
        const details = last.field("details").?.object;
        const want_details = piRefValue(result, "details");
        try expectPiStrings(piRefValue(want_details, "readFiles"), details.get("readFiles").?);
        try expectPiStrings(piRefValue(want_details, "modifiedFiles"), details.get("modifiedFiles").?);
        const after = try readSessionBytes(alloc, tmp.dir, "s");
        defer alloc.free(after);
        try std.testing.expect(std.mem.startsWith(u8, after, before));

        // The next request: the wrapper text of Pi is the first message after the compaction.
        const path = try pc.branchEntries(alloc, &saved);
        defer alloc.free(path);
        const ctx_entries = try pc.contextEntries(alloc, path);
        defer alloc.free(ctx_entries);
        const ctx = try pc.contextMessages(alloc, ctx_entries);
        defer alloc.free(ctx);
        const roles = piRefValue(piRefValue(compaction, "nextRequest"), "contextRolesJustAfterCompaction").array.items;
        try std.testing.expectEqual(roles.len, ctx.len);
        for (roles, ctx) |r, m| try std.testing.expectEqualStrings(r.string, m.role());
        const wrapped = try pc.compactionSummaryText(alloc, last.compactionSummary().?);
        defer alloc.free(wrapped);
        const first = piRefValue(piRefValue(compaction, "nextRequest"), "llmMessages").array.items[0];
        try std.testing.expectEqualStrings(piRefValue(piRefValue(first, "content").array.items[0], "text").string, wrapped);
    }
    try std.testing.expectEqual(@as(usize, 10), compacted);
}

/// Pi 1.4.0's own compaction requests (`tools/pi140_compaction_oracle/compaction_140_oracle.mjs`
/// reads pi 1.4.0's `compact()` out of git and records what it sends).
const pi140_ref_json = @embedFile("compaction_140_reference.json");

test "PI140-P36-summary-output-limit" {
    const alloc = std.testing.allocator;
    // Pi 1.4.0 asks the model for as much as the model can produce: a summary request carries no
    // output cap of its own (`generateSummaryWithUsage`'s `_reserveTokens` is documented as unused,
    // "summaries use the model's output limit", pi #9512).
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, pi140_ref_json, .{});
    defer parsed.deinit();
    var recorded: usize = 0;
    for (piRefValue(parsed.value, "summaryRows").array.items) |row| {
        for (piRefValue(row, "requests").array.items) |req| {
            recorded += 1;
            const options = piRefValue(req, "options");
            try std.testing.expectEqual(false, piRefValue(options, "hasMaxTokens").bool);
            try std.testing.expect(piRefValue(options, "maxTokens") == std.json.Value.null);
        }
    }
    try std.testing.expectEqual(@as(usize, 9), recorded);

    // The 0.85.1 oracle capped the summary at `0.8 × reserveTokens`; 1.4.0 does not.
    var old = try std.json.parseFromSlice(std.json.Value, alloc, pi_ref_json, .{});
    defer old.deinit();
    var long_case: std.json.Value = undefined;
    for (piRefValue(old.value, "cases").array.items) |case| {
        if (std.mem.eql(u8, piRefValue(case, "id").string, "long")) long_case = case;
    }
    const old_options = piRefValue(piRefValue(piRefValue(long_case, "compaction"), "requests").array.items[0], "options");
    try std.testing.expectEqual(@as(f64, 800), piRefNum(piRefValue(old_options, "maxTokens")));

    // pz asks the model for its own output limit, whatever the reserve is, and a model with a
    // small output limit is never asked for more than it can produce.
    for ([_]u64{ 4096, 500 }) |model_max| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try writePiRefSession(alloc, tmp.dir, "s", long_case);
        var provider = ScriptedPiProvider{};
        defer provider.deinit();
        const outcome = try compactPi(alloc, tmp.dir, "s", 1_790_000_000_000, .{
            .provider = &provider.provider,
            .model = "fixture",
            .model_max_tokens = model_max,
            .settings = piRefSettings(piRefValue(long_case, "settings")),
        });
        defer outcome.deinit(alloc);
        try std.testing.expectEqual(@as(usize, 1), provider.calls);
        try std.testing.expectEqual(model_max, @as(u64, provider.max_out[0]));
    }
}

test "pi compaction session: a failed summary leaves the session untouched and says what Pi says" {
    const alloc = std.testing.allocator;
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, pi_ref_json, .{});
    defer parsed.deinit();
    var split_case: std.json.Value = undefined;
    var plain_case: std.json.Value = undefined;
    for (piRefValue(parsed.value, "cases").array.items) |case| {
        const id = piRefValue(case, "id").string;
        if (std.mem.eql(u8, id, "long-split-at-assistant")) split_case = case;
        if (std.mem.eql(u8, id, "long")) plain_case = case;
    }
    const Row = struct { end: PiEnd, call: usize, split: bool, text: []const u8 };
    const rows = [_]Row{
        .{ .end = .length, .call = 0, .split = false, .text = "Summarization failed: generation hit the token cap and the summary is incomplete" },
        .{ .end = .error_boom, .call = 0, .split = false, .text = "Summarization failed: boom" },
        .{ .end = .error_no_message, .call = 0, .split = false, .text = "Summarization failed: Unknown error" },
        .{ .end = .tool_call, .call = 0, .split = false, .text = "Summarization attempted to call a tool" },
        .{ .end = .tool_call_then_length, .call = 0, .split = false, .text = "Summarization failed: generation hit the token cap and the summary is incomplete" },
        .{ .end = .stopless, .call = 0, .split = false, .text = "Summarization failed: Stream ended without finish_reason" },
        .{ .end = .start_error, .call = 0, .split = false, .text = "Summarization failed: TransportFatal" },
        // The turn prefix is the second request of a split turn.
        .{ .end = .length, .call = 1, .split = true, .text = "Turn prefix summarization failed: generation hit the token cap and the summary is incomplete" },
        .{ .end = .tool_call, .call = 1, .split = true, .text = "Turn prefix summarization attempted to call a tool" },
    };
    for (rows) |row| {
        errdefer std.debug.print("row {s}\n", .{row.text});
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const case = if (row.split) split_case else plain_case;
        try writePiRefSession(alloc, tmp.dir, "s", case);
        const before = try readSessionBytes(alloc, tmp.dir, "s");
        defer alloc.free(before);
        var provider = ScriptedPiProvider{ .fail_call = row.call, .end = row.end };
        defer provider.deinit();
        const outcome = try compactPi(alloc, tmp.dir, "s", 1_790_000_000_000, .{
            .provider = &provider.provider,
            .model = "fixture",
            .model_max_tokens = 4096,
            .settings = piRefSettings(piRefValue(case, "settings")),
        });
        defer outcome.deinit(alloc);
        try std.testing.expect(outcome == .failed);
        try std.testing.expectEqualStrings(row.text, outcome.failed);
        const after = try readSessionBytes(alloc, tmp.dir, "s");
        defer alloc.free(after);
        try std.testing.expectEqualStrings(before, after);
    }
}

test "pi compaction session: a canceled summary is an error and an empty summary is accepted like Pi" {
    const alloc = std.testing.allocator;
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, pi_ref_json, .{});
    defer parsed.deinit();
    var plain_case: std.json.Value = undefined;
    for (piRefValue(parsed.value, "cases").array.items) |case| {
        if (std.mem.eql(u8, piRefValue(case, "id").string, "long")) plain_case = case;
    }
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writePiRefSession(alloc, tmp.dir, "s", plain_case);
    const before = try readSessionBytes(alloc, tmp.dir, "s");
    defer alloc.free(before);
    var canceled = ScriptedPiProvider{ .fail_call = 0, .end = .canceled };
    defer canceled.deinit();
    const opts_settings = piRefSettings(piRefValue(plain_case, "settings"));
    try std.testing.expectError(error.SummaryCanceled, compactPi(alloc, tmp.dir, "s", 1, .{ .provider = &canceled.provider, .model = "fixture", .settings = opts_settings }));
    const unchanged = try readSessionBytes(alloc, tmp.dir, "s");
    defer alloc.free(unchanged);
    try std.testing.expectEqualStrings(before, unchanged);

    var empty = ScriptedPiProvider{ .fail_call = 0, .end = .empty_text };
    defer empty.deinit();
    const outcome = try compactPi(alloc, tmp.dir, "s", 1_790_000_000_000, .{ .provider = &empty.provider, .model = "fixture", .settings = opts_settings });
    defer outcome.deinit(alloc);
    try std.testing.expect(outcome == .compacted);
    var saved = try document.load(alloc, tmp.dir, "s");
    defer saved.deinit();
    try std.testing.expectEqualStrings("", saved.entries.items[saved.entries.items.len - 1].compactionSummary().?);
}

fn piSweepOnce(alloc: std.mem.Allocator, case: std.json.Value) !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writePiRefSession(std.testing.allocator, tmp.dir, "s", case);
    var provider = ScriptedPiProvider{};
    defer provider.deinit();
    const outcome = try compactPi(alloc, tmp.dir, "s", 1_790_000_000_000, .{
        .provider = &provider.provider,
        .model = "fixture",
        .model_max_tokens = 4096,
        .settings = piRefSettings(piRefValue(case, "settings")),
        .custom_instructions = "focus",
    });
    defer outcome.deinit(alloc);
    try std.testing.expect(outcome == .compacted);
}

test "pi compaction session: plain success run" {
    const alloc = std.testing.allocator;
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, pi_ref_json, .{});
    defer parsed.deinit();
    for (piRefValue(parsed.value, "cases").array.items) |case| {
        const id = piRefValue(case, "id").string;
        if (!std.mem.eql(u8, id, "tools") and !std.mem.eql(u8, id, "long-split-at-assistant")) continue;
        try piSweepOnce(alloc, case);
    }
}

test "pi compaction session: allocation failure sweep with resize declined leaves no leak" {
    const alloc = std.testing.allocator;
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, pi_ref_json, .{});
    defer parsed.deinit();
    for (piRefValue(parsed.value, "cases").array.items) |case| {
        const id = piRefValue(case, "id").string;
        if (!std.mem.eql(u8, id, "long-split-at-assistant")) continue;
        var fail_index: usize = 0;
        var failed_once = false;
        while (true) : (fail_index += 1) {
            var failing = std.testing.FailingAllocator.init(alloc, .{ .fail_index = fail_index, .resize_fail_index = 0 });
            if (piSweepOnce(failing.allocator(), case)) |_| {
                try std.testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
                break;
            } else |err| {
                try std.testing.expect(err == error.OutOfMemory);
                try std.testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
                failed_once = true;
            }
        }
        try std.testing.expect(failed_once);
        try std.testing.expect(fail_index > 20);
    }
}

test "pi compaction session: the oracle's success rows (empty answer, separate text blocks) give Pi's summary" {
    const alloc = std.testing.allocator;
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, pi_ref_json, .{});
    defer parsed.deinit();
    var plain_case: std.json.Value = undefined;
    for (piRefValue(parsed.value, "cases").array.items) |case| {
        if (std.mem.eql(u8, piRefValue(case, "id").string, "long")) plain_case = case;
    }
    var rows: usize = 0;
    for (piRefValue(parsed.value, "failures").array.items) |row| {
        if (!piRefValue(row, "ok").bool) continue;
        const name = piRefValue(row, "name").string;
        const end: PiEnd = if (std.mem.eql(u8, name, "stop-empty-text")) .empty_text else if (std.mem.eql(u8, name, "multi-text-blocks")) .blocks else return error.UnknownSuccessRow;
        errdefer std.debug.print("success row {s}\n", .{name});
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try writePiRefSession(alloc, tmp.dir, "s", plain_case);
        var provider = ScriptedPiProvider{ .fail_call = 0, .end = end };
        defer provider.deinit();
        const outcome = try compactPi(alloc, tmp.dir, "s", 1_790_000_000_000, .{
            .provider = &provider.provider,
            .model = "fixture",
            .model_max_tokens = 4096,
            .settings = piRefSettings(piRefValue(plain_case, "settings")),
        });
        defer outcome.deinit(alloc);
        try std.testing.expect(outcome == .compacted);
        var saved = try document.load(alloc, tmp.dir, "s");
        defer saved.deinit();
        try std.testing.expectEqualStrings(piRefValue(row, "summary").string, saved.entries.items[saved.entries.items.len - 1].compactionSummary().?);
        rows += 1;
    }
    try std.testing.expectEqual(@as(usize, 2), rows);
}

test "pi compaction session: a tool-use stop without a tool call is not a failure" {
    const alloc = std.testing.allocator;
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, pi_ref_json, .{});
    defer parsed.deinit();
    var plain_case: std.json.Value = undefined;
    for (piRefValue(parsed.value, "cases").array.items) |case| {
        if (std.mem.eql(u8, piRefValue(case, "id").string, "long")) plain_case = case;
    }
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writePiRefSession(alloc, tmp.dir, "s", plain_case);
    var provider = ScriptedPiProvider{ .fail_call = 0, .end = .tool_stop_no_call };
    defer provider.deinit();
    const outcome = try compactPi(alloc, tmp.dir, "s", 1_790_000_000_000, .{ .provider = &provider.provider, .model = "fixture", .settings = piRefSettings(piRefValue(plain_case, "settings")) });
    defer outcome.deinit(alloc);
    try std.testing.expect(outcome == .compacted);
}

test "PZZ RPC compact prepares its reply before publication and returns exactly the saved result" {
    const a = std.testing.allocator;
    var parsed = try std.json.parseFromSlice(std.json.Value, a, pi_ref_json, .{});
    defer parsed.deinit();
    for (piRefValue(parsed.value, "cases").array.items) |case| {
        if (!std.mem.eql(u8, piRefValue(case, "id").string, "tools")) continue;
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try writePiRefSession(a, tmp.dir, "s", case);
        const before = try readSessionBytes(a, tmp.dir, "s");
        defer a.free(before);
        for ([_]bool{ true, false }) |inject| {
            var failing = std.testing.FailingAllocator.init(a, .{ .fail_index = 0 });
            var response = std.heap.ArenaAllocator.init(if (inject) failing.allocator() else a);
            defer response.deinit();
            var capture: PiCompactReport = .{ .arena = response.allocator() };
            var provider = ScriptedPiProvider{};
            defer provider.deinit();
            const result = compactPi(a, tmp.dir, "s", 1_790_000_000_000, .{
                .report = &capture,
                .provider = &provider.provider,
                .model = "fixture",
                .model_max_tokens = 4096,
                .settings = piRefSettings(piRefValue(case, "settings")),
                .custom_instructions = "focus",
            });
            if (inject) {
                try std.testing.expectError(error.OutOfMemory, result);
                try std.testing.expect(capture.result == null);
                const current = try readSessionBytes(a, tmp.dir, "s");
                defer a.free(current);
                try std.testing.expectEqualStrings(before, current);
                continue;
            }
            const outcome = try result;
            defer outcome.deinit(a);
            try std.testing.expect(outcome == .compacted);
            const reply = capture.result orelse return error.MissingCompactionReport;
            var saved = try document.load(a, tmp.dir, "s");
            defer saved.deinit();
            const entry = saved.entries.items[saved.entries.items.len - 1];
            try std.testing.expectEqualStrings(entry.compactionSummary().?, reply.summary);
            try std.testing.expectEqualStrings(entry.compactionFirstKeptEntryId().?, reply.firstKeptEntryId);
            try std.testing.expectEqual(entry.compactionTokensBefore().?, reply.tokensBefore.integer);
            const details = entry.field("details").?.object;
            try std.testing.expectEqual(details.get("readFiles").?.array.items.len, reply.details.readFiles.len);
            try std.testing.expectEqual(details.get("modifiedFiles").?.array.items.len, reply.details.modifiedFiles.len);
            try std.testing.expectEqual(entry.field("usage") != null, reply.usage != null);
        }
        return;
    }
    return error.MissingToolFixture;
}

test "PZZ Pi shell history is private in native summary requests including a private-only prefix" {
    const a = std.testing.allocator;
    const events = [_]schema.Event{
        .{ .data = .{ .tool_result = .{ .id = "", .output = "DoNotReplay89", .bash = .{
            .command = "printf private",
            .full_output_path = "excluded.log",
            .exclude_from_context = true,
        } } } },
        .{ .data = .{ .prompt = .{ .text = "KeepThis28" } } },
    };
    const mixed = (try generateSummary(a, &events)) orelse return error.MissingSummary;
    defer freeGeneratedSummary(a, mixed);
    try std.testing.expectEqual(@as(usize, 1), mixed.req.events_json.len);
    try std.testing.expect(std.mem.indexOf(u8, mixed.req.events_json[0], "KeepThis28") != null);
    try std.testing.expect(mixed.req.file_ops == null);
    if (try generateSummary(a, events[0..1])) |unexpected| {
        defer freeGeneratedSummary(a, unexpected);
        return error.PrivateSummary;
    }
}
