//! Pi RPC get_state reports the active model context and the session title.
const std = @import("std");
const iog = @import("iog");
const core = @import("../core.zig");
const session_view = @import("session_view.zig");
const pi = core.session.pi_format;
const Allocator = std.mem.Allocator;

pub const Summary = struct {
    id: ?[]u8 = null,
    name: ?[]u8 = null,
    message_count: usize = 0,

    pub fn deinit(self: *Summary, alloc: Allocator) void {
        if (self.id) |id| alloc.free(id);
        if (self.name) |name| alloc.free(name);
        self.* = .{};
    }

    fn setName(self: *Summary, alloc: Allocator, raw: []const u8) !void {
        const name = core.jstext.trim(raw);
        const copy: ?[]u8 = if (name.len == 0) null else try alloc.dupe(u8, name);
        if (self.name) |old| alloc.free(old);
        self.name = copy;
    }
};

pub fn load(
    alloc: Allocator,
    store: *core.session.SessionStore,
    dir_path: ?[]const u8,
    sid: []const u8,
    no_session: bool,
) !Summary {
    if (no_session) return replay(alloc, store, sid);
    const path = dir_path orelse return .{};
    var dir = iog.cwd().openDir(iog.get(), path, .{}) catch |err| switch (err) {
        error.FileNotFound => return .{},
        else => return err,
    };
    defer dir.close(iog.get());

    // The display reader can elide large tool outputs without changing the
    // entry graph. Native event replay would lose Pi message boundaries.
    var doc = core.session.display.load(alloc, dir, sid, .{}, null) catch |err| switch (err) {
        error.FileNotFound, error.EmptySessionFile => return .{},
        else => return err,
    };
    defer doc.deinit();
    const context = try pi.buildContextEntries(alloc, &doc, null);
    defer alloc.free(context);
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const projected = try pi.applyContextEdits(arena.allocator(), context);
    var summary: Summary = .{};
    for (projected) |*entry| summary.message_count += messageCount(entry);

    // Renames apply to the entire document, even on a now-inactive branch.
    errdefer summary.deinit(alloc);
    if (doc.header.id.len != 0) summary.id = try alloc.dupe(u8, doc.header.id);
    try summary.setName(alloc, session_view.sessionName(&doc));
    return summary;
}

// Pi's sessionEntryToContextMessages, after projection has removed omitted
// entries and any older compaction inside the newest retained range.
fn messageCount(entry: *const pi.Entry) usize {
    return switch (entry.kind) {
        .message, .custom_message => 1,
        .branch_summary => if (entry.branchSummaryText()) |text| @intFromBool(text.len != 0) else 0,
        .compaction => if ((entry.field("systemMessage") orelse .null) == .object) 2 else 1,
        else => 0,
    };
}

fn replay(alloc: Allocator, store: *core.session.SessionStore, sid: []const u8) !Summary {
    const reader = store.replay(sid) catch |err| switch (err) {
        error.FileNotFound => return .{},
        else => return err,
    };
    defer reader.deinit();
    var summary: Summary = .{};
    errdefer summary.deinit(alloc);
    var responding = false;
    while (try reader.next()) |event| {
        if (event.name) |name| try summary.setName(alloc, name);
        if (event.custom) |records| {
            for (records) |record| summary.message_count += @intFromBool(record.message);
        }
        switch (event.data) {
            .prompt, .system => {
                summary.message_count += 1;
                responding = false;
            },
            // Native turns can log results before the assistant's stop.
            // Pi turns log them after it. Each result is its own message.
            .tool_result => summary.message_count += 1,
            .text, .thinking, .tool_call, .usage, .err, .stop => {
                if (!responding) summary.message_count += 1;
                responding = event.data != .stop;
            },
            .noop, .context_edit, .usage_entry => {
                // A terminal snapshot can be the entire assistant response.
                if (event.pi_assistant != null and !responding) summary.message_count += 1;
            },
        }
        if (event.pi_assistant != null) responding = false;
    }
    return summary;
}

fn savedSummary(bytes: ?[]const u8) !Summary {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    if (bytes) |data| try iog.writeFile(tmp.dir, "sample.jsonl", data);
    const dir = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(dir);
    var memory = core.session.MemoryStore{ .alloc = alloc };
    defer memory.session_store.deinit();
    return load(alloc, &memory.session_store, dir, "sample", false);
}

test "PZZ RPC summary trims Pi whitespace and clears an all-space title" {
    const a = std.testing.allocator;
    var summary = Summary{};
    defer summary.deinit(a);
    try summary.setName(a, "\u{2003}My topic\u{FEFF}");
    try std.testing.expectEqualStrings("My topic", summary.name.?);
    try summary.setName(a, "\u{a0}");
    try std.testing.expect(summary.name == null);
}

test "PZZ RPC summary keeps the document ID when the file has been renamed" {
    var summary = try savedSummary(
        \\{"type":"session","version":3,"id":"original-key"}
        \\
    );
    defer summary.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("original-key", summary.id orelse return error.MissingSessionId);
}

test "PZZ RPC summary counts selected messages but uses the document's latest name" {
    var summary = try savedSummary(
        \\{"type":"session","version":3,"id":"sample"}
        \\{"type":"session_info","id":"original","parentId":null,"name":"Old"}
        \\{"type":"message","id":"user","parentId":"original","message":{"role":"user","content":"hello"}}
        \\{"type":"message","id":"other","parentId":"user","message":{"role":"assistant","content":[]}}
        \\{"type":"session_info","id":"rename","parentId":"other","name":"  New  "}
        \\{"type":"message","id":"active","parentId":"user","message":{"role":"assistant","content":[]}}
        \\{"type":"message","id":"tool","parentId":"active","message":{"role":"toolResult","content":[]}}
        \\{"type":"custom","id":"metadata","parentId":"tool","customType":"state","data":{}}
        \\
    );
    defer summary.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 3), summary.message_count);
    try std.testing.expectEqualStrings("New", summary.name.?);
}

test "PZZ RPC summary counts only the newest checkpoint and the retained non-system messages" {
    var summary = try savedSummary(
        \\{"type":"session","version":3,"id":"sample"}
        \\{"type":"message","id":"old","parentId":null,"message":{"role":"user","content":"old"}}
        \\{"type":"compaction","id":"first","parentId":"old","summary":"first"}
        \\{"type":"message","id":"sys","parentId":"first","message":{"role":"system","content":"prompt"}}
        \\{"type":"message","id":"keep","parentId":"sys","message":{"role":"user","content":"keep"}}
        \\{"type":"compaction","id":"last","parentId":"keep","firstKeptEntryId":"first","summary":"last","systemMessage":{"role":"system","content":"prompt"}}
        \\{"type":"message","id":"after","parentId":"last","message":{"role":"assistant","content":[]}}
        \\
    );
    defer summary.deinit(std.testing.allocator);
    // Checkpoint system message and summary, retained user and new assistant.
    try std.testing.expectEqual(@as(usize, 4), summary.message_count);
}

test "PZZ RPC summary honors context edits, branch summaries, hidden custom messages and name clears" {
    var summary = try savedSummary(
        \\{"type":"session","version":3,"id":"sample"}
        \\{"type":"session_info","id":"name","parentId":null,"name":"Old"}
        \\{"type":"branch_summary","id":"branch","parentId":"name","summary":"earlier branch"}
        \\{"type":"branch_summary","id":"empty","parentId":"branch","summary":""}
        \\{"type":"custom_message","id":"hidden","parentId":"empty","customType":"notice","content":"notice","display":false}
        \\{"type":"message","id":"user","parentId":"hidden","message":{"role":"user","content":"removed"}}
        \\{"type":"context_edit","id":"edit","parentId":"user","targetId":"user","replacement":null}
        \\{"type":"session_info","id":"clear","parentId":"edit","name":""}
        \\
    );
    defer summary.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 2), summary.message_count);
    try std.testing.expect(summary.name == null);
}

test "PZZ RPC summary treats new and empty files as empty and propagates corrupt history" {
    for ([_]?[]const u8{ null, "", "{\"type\":\"session\",\"version\":3,\"id\":\"sample\"}\n" }) |bytes| {
        var summary = try savedSummary(bytes);
        defer summary.deinit(std.testing.allocator);
        try std.testing.expectEqual(@as(usize, 0), summary.message_count);
        try std.testing.expect(summary.name == null);
    }
    try std.testing.expectError(error.TornSessionLine, savedSummary("{"));
}

test "PZZ RPC summary counts private prompts separately and groups streamed assistant deltas" {
    const alloc = std.testing.allocator;
    var memory = core.session.MemoryStore{ .alloc = alloc };
    const store = &memory.session_store;
    defer store.deinit();
    var empty = try load(alloc, store, null, "private", true);
    defer empty.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 0), empty.message_count);

    const events = [_]core.session.Event{
        .{ .name = "  Private  " },
        .{ .data = .{ .prompt = .{ .text = "one" } } },
        .{ .data = .{ .prompt = .{ .text = "two" } } },
        .{ .data = .{ .thinking = .{ .text = "thinking" } } },
        .{ .data = .{ .text = .{ .text = "part" } } },
        .{ .data = .{ .text = .{ .text = " two" } } },
        .{ .data = .{ .tool_call = .{ .id = "a", .name = "echo", .args = "{}" } } },
        .{ .data = .{ .tool_call = .{ .id = "b", .name = "echo", .args = "{}" } } },
        .{ .data = .{ .usage = .{ .out_tok = 5 } } },
        .{ .data = .{ .stop = .{ .reason = .tool } } },
        .{ .data = .{ .tool_result = .{ .id = "a", .output = "A" } } },
        .{ .data = .{ .tool_result = .{ .id = "b", .output = "B" } } },
        .{ .data = .{ .text = .{ .text = "done" } } },
        .{ .data = .{ .stop = .{ .reason = .done } } },
    };
    for (events) |event| try store.append("private", event);
    var summary = try load(alloc, store, null, "private", true);
    defer summary.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 6), summary.message_count);
    try std.testing.expectEqualStrings("Private", summary.name.?);
}

test "PZZ RPC summary counts private native tools before stop and terminal snapshots without deltas" {
    const alloc = std.testing.allocator;
    var memory = core.session.MemoryStore{ .alloc = alloc };
    const store = &memory.session_store;
    defer store.deinit();
    const events = [_]core.session.Event{
        .{ .data = .{ .system = .{ .content = "prompt" } } },
        .{ .custom = &.{
            .{ .custom_type = "notice", .message = true, .data_json = "\"notice\"" },
            .{ .custom_type = "state", .data_json = "{}" },
        } },
        .{ .data = .{ .tool_call = .{ .id = "c", .name = "echo", .args = "{}" } } },
        .{ .data = .{ .tool_result = .{ .id = "c", .output = "C" } } },
        .{ .data = .{ .stop = .{ .reason = .tool } } },
        .{ .pi_assistant = &.{ .api = "api", .provider = "provider", .model = "model", .content = &.{}, .stop_reason = .done } },
    };
    for (events) |event| try store.append("private", event);
    var summary = try load(alloc, store, null, "private", true);
    defer summary.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 5), summary.message_count);
}

test "PZZ RPC summary frees private names on a failed rename and supports clearing the name" {
    const alloc = std.testing.allocator;
    var memory = core.session.MemoryStore{ .alloc = alloc };
    const store = &memory.session_store;
    defer store.deinit();
    try store.append("private", .{ .name = "first" });
    try store.append("private", .{ .name = "second" });
    var failing = std.testing.FailingAllocator.init(alloc, .{ .fail_index = 1 });
    try std.testing.expectError(error.OutOfMemory, load(failing.allocator(), store, null, "private", true));

    try store.append("private", .{ .name = " " });
    var summary = try load(alloc, store, null, "private", true);
    defer summary.deinit(alloc);
    try std.testing.expect(summary.name == null);
    try std.testing.expectEqual(@as(usize, 0), summary.message_count);
}
