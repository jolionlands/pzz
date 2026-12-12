//! Pi RPC reads one idle snapshot. Raw entries include every branch, while
//! the agent's messages use the current context after compaction and edits.
const std = @import("std");
const iog = @import("iog");
const core = @import("../core.zig");
const wire = @import("../core/tools/pi_args.zig");
const pi = core.session.pi_format;
const doc = core.session.document;
const pc = @import("../core/session/pi_compaction.zig");
const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const eq = std.mem.eql;

pub fn load(a: Allocator, store: *core.session.SessionStore, dir_path: ?[]const u8, sid: []const u8, private: bool) !pi.Session {
    if (private) {
        const reader = store.replay(sid) catch |err| switch (err) {
            error.FileNotFound => return doc.init(a, sid),
            else => return err,
        };
        defer reader.deinit();
        var events: std.ArrayList(core.session.Event) = .empty;
        defer events.deinit(a);
        while (try reader.next()) |event| try events.append(a, event);
        // Memory has no file batches. Synthesizing a trailing pz.events
        // record would move its ID to the next user entry on the next read.
        const timestamp = pi.isoFromUnixMs(if (events.items.len == 0) 0 else events.items[0].at_ms);
        return core.session.pi_interop.exportSession(a, events.items, .{
            .session_id = core.session.path.sessionIdOf(sid),
            .cwd = "",
            .timestamp = &timestamp,
            .include_selection = true,
        });
    }
    const path = dir_path orelse return error.SessionDisabled;
    var dir = iog.cwd().openDir(iog.get(), path, .{}) catch |err| switch (err) {
        error.FileNotFound => return doc.init(a, sid),
        else => return err,
    };
    defer dir.close(iog.get());
    return doc.load(a, dir, sid) catch |err| switch (err) {
        error.FileNotFound, error.EmptySessionFile => doc.init(a, sid),
        else => return err,
    };
}

pub fn leafId(session: *const pi.Session) Value {
    return if (doc.leaf(session)) |id| .{ .string = id } else .null;
}

pub fn entriesSince(session: *const pi.Session, since: ?[]const u8) ![]const pi.Entry {
    const id = since orelse return session.entries.items;
    const index = session.by_id.get(id) orelse return error.UnknownEntry;
    return session.entries.items[index + 1 ..];
}

pub const Entries = struct {
    entries: []const pi.Entry,

    pub fn jsonStringify(self: Entries, js: *std.json.Stringify) std.Io.Writer.Error!void {
        try js.beginArray();
        for (self.entries) |entry| try wire.writeProjected(js, Value{ .object = entry.obj });
        try js.endArray();
    }
};

pub fn context(arena: Allocator, session: *const pi.Session) ![]const pi.Entry {
    const selected = try pi.buildContextEntries(arena, session, null);
    const active = try pi.applyContextEdits(arena, selected);
    // Normalize only the projection. Raw entries retain the original nulls.
    for (active) |*entry| {
        if (entry.kind != .message) continue;
        const replacement = pi.nullContentReplacement(entry) orelse continue;
        var message = try entry.messageObject().?.clone(arena);
        try message.put(arena, "content", replacement);
        entry.obj = try entry.obj.clone(arena);
        try entry.obj.put(arena, "message", .{ .object = message });
    }
    return active;
}

fn stringField(obj: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const v = obj.get(key) orelse return null;
    return if (v == .string) v.string else null;
}

pub fn text(arena: Allocator, entry: *const pi.Entry) ![]const u8 {
    const message = entry.messageObject() orelse return error.MalformedMessage;
    const content = message.get("content") orelse return "";
    if (content == .string) return content.string;
    if (content != .array) return "";
    var out: std.ArrayList(u8) = .empty;
    for (content.array.items) |block| {
        if (block != .object or !eq(u8, stringField(block.object, "type") orelse "", "text")) continue;
        try out.appendSlice(arena, stringField(block.object, "text") orelse continue);
    }
    return out.items;
}

const ForkMessage = struct { entryId: []const u8, text: []const u8 };

pub fn forkMessages(arena: Allocator, session: *const pi.Session) ![]const ForkMessage {
    var result: std.ArrayList(ForkMessage) = .empty;
    for (session.entries.items) |*entry| {
        if (entry.kind != .message or !eq(u8, entry.messageRole() orelse "", "user")) continue;
        const prompt = try text(arena, entry);
        if (prompt.len != 0) try result.append(arena, .{ .entryId = entry.id() orelse return error.MissingEntryId, .text = prompt });
    }
    return result.items;
}

pub fn lastAssistant(arena: Allocator, entries: []const pi.Entry) !?[]const u8 {
    var i = entries.len;
    while (i > 0) {
        i -= 1;
        const entry = &entries[i];
        if (entry.kind != .message or !eq(u8, entry.messageRole() orelse "", "assistant")) continue;
        const message = entry.messageObject() orelse return error.MalformedMessage;
        if (eq(u8, stringField(message, "stopReason") orelse "", "aborted")) {
            const content = message.get("content") orelse .null;
            if (content == .null or (content == .array and content.array.items.len == 0) or (content == .string and content.string.len == 0)) continue;
        }
        const result = core.jstext.trim(try text(arena, entry));
        return if (result.len == 0) null else result;
    }
    return null;
}

fn projected(arena: Allocator, entry: *const pi.Entry) !?Value {
    if (entry.kind == .message) {
        const message = entry.messageObject() orelse return error.MalformedMessage;
        return .{ .object = message };
    }
    const role: []const u8 = switch (entry.kind) {
        .custom_message => "custom",
        .branch_summary => if ((entry.branchSummaryText() orelse return null).len != 0) "branchSummary" else return null,
        .compaction => "compactionSummary",
        else => return null,
    };
    var obj = try pi.newObjectMap(arena);
    try obj.put(arena, "role", .{ .string = role });
    const stamp = if (entry.timestamp()) |ts| pi.isoToUnixMs(ts) else null;
    try obj.put(arena, "timestamp", if (stamp) |ms| .{ .integer = ms } else .null);
    if (entry.kind == .custom_message) {
        const content = entry.field("content") orelse .null;
        try obj.put(arena, "content", if (content == .null) .{ .array = std.json.Array.init(arena) } else content);
        for ([_][]const u8{ "customType", "display", "details" }) |key| {
            if (entry.field(key)) |value| try obj.put(arena, key, value);
        }
    } else {
        try obj.put(arena, "summary", entry.field("summary") orelse return error.MalformedMessage);
        const key: []const u8 = if (entry.kind == .compaction) "tokensBefore" else "fromId";
        if (entry.field(key)) |value| try obj.put(arena, key, value);
    }
    return .{ .object = obj };
}

pub fn messages(arena: Allocator, entries: []const pi.Entry) ![]const Value {
    var result: std.ArrayList(Value) = .empty;
    for (entries) |*entry| {
        if (entry.kind == .compaction) {
            const system = entry.field("systemMessage") orelse .null;
            if (system == .object) try result.append(arena, system);
        }
        if (try projected(arena, entry)) |value| try result.append(arena, value);
    }
    return result.items;
}

pub const Usage = struct {
    contextWindow: u32,
    tokens: Value = .null,
    percent: Value = .null,
};

pub fn contextUsage(arena: Allocator, session: *const pi.Session, window: ?u32) !?Usage {
    const size = window orelse return null;
    if (size == 0) return null;
    const entries = try context(arena, session);
    var anchor: ?[]const u8 = null;
    var tokens: f64 = 0;
    var trailing_system: f64 = 0;
    for (entries) |*entry| {
        const message = try pc.entryMessage(entry) orelse continue;
        if (pc.assistantUsage(message)) |usage| {
            anchor = entry.id();
            tokens = pc.calculateContextTokens(usage);
            trailing_system = 0;
        } else if (anchor != null) {
            if (entry.kind == .message and eq(u8, entry.messageRole() orelse "", "system")) {
                trailing_system += @floatFromInt(try pc.estimateSystemTokens(arena, entry.messageObject().?));
            } else tokens += @floatFromInt(try pc.estimateTokens(arena, message));
        }
    }

    // Usage reflects the conversation at the time of the request. A later
    // edit on this branch invalidates it, even when it edits an older prompt.
    var valid = false;
    var needs_usage = false;
    const branch = try pc.branchEntries(arena, session);
    for (branch) |*entry| {
        if (entry.kind == .compaction) needs_usage = true;
        if (entry.kind == .context_edit or entry.kind == .compaction) valid = false;
        if (anchor) |id| if (eq(u8, entry.id() orelse "", id)) {
            valid = true;
            needs_usage = false;
        };
    }
    if (needs_usage) return .{ .contextWindow = size };
    if (valid) {
        tokens += trailing_system;
    } else {
        tokens = if (try pc.currentSystemMessage(arena, session)) |system|
            @floatFromInt(try pc.estimateSystemTokens(arena, system))
        else
            0;
        for (entries) |*entry| {
            const message = try pc.entryMessage(entry) orelse continue;
            tokens += @floatFromInt(try pc.estimateTokens(arena, message));
        }
    }
    const percent = tokens / @as(f64, @floatFromInt(size)) * 100.0;
    if (!std.math.isFinite(percent)) return error.Overflow;
    return .{ .contextWindow = size, .tokens = .{ .float = tokens }, .percent = .{ .float = percent } };
}

/// Write the branch structure iteratively. Its depth can be the entire
/// transcript, even though each individual entry has bounded JSON depth.
pub const Tree = struct {
    entries: []const pi.Entry,
    nodes: []Node,
    roots: []const usize,
    stack: []Frame,

    const Node = struct {
        children: std.ArrayList(usize) = .empty,
        label: ?[]const u8 = null,
        label_time: ?[]const u8 = null,
        time: i64 = 0,
    };
    const Frame = struct { children: []const usize, next: usize = 0 };

    fn earlier(nodes: []const Node, left: usize, right: usize) bool {
        return nodes[left].time < nodes[right].time;
    }

    pub fn init(arena: Allocator, session: *const pi.Session) !Tree {
        const entries = session.entries.items;
        const nodes = try arena.alloc(Node, entries.len);
        @memset(nodes, .{});
        var roots: std.ArrayList(usize) = .empty;
        for (entries, 0..) |*entry, i| {
            if (entry.timestamp()) |s| nodes[i].time = pi.isoToUnixMs(s) orelse 0;
            if (entry.kind == .label) {
                if (entry.labelTargetId()) |id| if (session.by_id.get(id)) |target| {
                    const label = entry.labelText() orelse "";
                    nodes[target].label = if (label.len != 0) label else null;
                    nodes[target].label_time = if (label.len != 0) entry.timestamp() else null;
                };
            }
            const parent = if (entry.parentId()) |id| session.by_id.get(id) else null;
            if (parent != null and parent.? != i) {
                try nodes[parent.?].children.append(arena, i);
            } else try roots.append(arena, i);
        }
        for (nodes) |*node| if (node.children.items.len > 1) {
            std.mem.sort(usize, node.children.items, @as([]const Node, nodes), earlier);
        };
        return .{ .entries = entries, .nodes = nodes, .roots = roots.items, .stack = try arena.alloc(Frame, entries.len + 1) };
    }

    pub fn jsonStringify(self: Tree, js: *std.json.Stringify) std.Io.Writer.Error!void {
        try js.beginWriteRaw();
        const out = js.writer;
        self.stack[0] = .{ .children = self.roots };
        var depth: usize = 0;
        try out.writeByte('[');
        while (true) {
            const frame = &self.stack[depth];
            if (frame.next == frame.children.len) {
                try out.writeByte(']');
                if (depth == 0) break;
                try out.writeByte('}');
                depth -= 1;
                continue;
            }
            if (frame.next != 0) try out.writeByte(',');
            const index = frame.children[frame.next];
            frame.next += 1;
            const node = &self.nodes[index];
            try out.writeAll("{\"entry\":");
            var entry_writer: std.json.Stringify = .{ .writer = out };
            try wire.writeProjected(&entry_writer, Value{ .object = self.entries[index].obj });
            if (node.label) |label| {
                try out.writeAll(",\"label\":");
                try wire.writeJsonString(out, label);
            }
            if (node.label_time) |stamp| {
                try out.writeAll(",\"labelTimestamp\":");
                try wire.writeJsonString(out, stamp);
            }
            try out.writeAll(",\"children\":[");
            depth += 1;
            self.stack[depth] = .{ .children = node.children.items };
        }
        js.endWriteRaw();
    }
};

const testing = std.testing;
const sample =
    \\{"type":"session","version":3,"id":"sample"}
    \\{"type":"message","id":"base","parentId":null,"message":{"role":"user","content":"before"}}
    \\{"type":"message","id":"other","parentId":"base","timestamp":"2026-01-02T00:00:00.000Z","message":{"role":"assistant","content":[{"type":"text","text":"elsewhere"}],"usage":{"input":22,"cost":{"total":1.25}}}}
    \\{"type":"message","id":"active","parentId":"base","timestamp":"2026-01-01T00:00:00.000Z","message":{"role":"user","content":[{"type":"text","text":"part "},{"type":"image","data":"skip"},{"type":"text","text":"two"}]}}
    \\{"type":"compaction","id":"checkpoint","parentId":"active","firstKeptEntryId":"active","timestamp":"2026-01-01T00:00:01.000Z","summary":"prior","tokensBefore":18,"systemMessage":{"role":"system","content":"system"}}
    \\{"type":"message","id":"removed","parentId":"checkpoint","message":{"role":"user","content":"hidden"}}
    \\{"type":"context_edit","id":"edit","parentId":"removed","targetId":"removed","replacement":null}
    \\{"type":"branch_summary","id":"summary","parentId":"edit","summary":"what happened","fromId":"other"}
    \\{"type":"custom_message","id":"custom","parentId":"summary","customType":"notice","display":false,"details":{"x":3},"content":null}
    \\{"type":"message","id":"answer","parentId":"custom","message":{"role":"assistant","content":[{"type":"thinking","thinking":"omit"},{"type":"text","text":"  OK"},{"type":"text","text":"!  "}],"usage":{"input":7,"output":2,"totalTokens":9},"stopReason":"stop"}}
    \\{"type":"message","id":"abort","parentId":"answer","message":{"role":"assistant","content":null,"stopReason":"aborted"}}
    \\{"type":"label","id":"label","parentId":"abort","targetId":"active","label":"favorite","timestamp":"2026-01-03T00:00:00.000Z"}
    \\
;

test "PZZ RPC history separates selected messages, all fork candidates and incremental raw entries" {
    const a = testing.allocator;
    var session = try pi.parseSession(a, sample);
    defer session.deinit();
    var scratch = std.heap.ArenaAllocator.init(a);
    defer scratch.deinit();
    const arena = scratch.allocator();
    const active = try context(arena, &session);
    const encoded = try std.json.Stringify.valueAlloc(arena, try messages(arena, active), .{});
    const projected_messages = (try std.json.parseFromSliceLeaky(Value, arena, encoded, .{})).array.items;
    const roles = [_][]const u8{ "system", "compactionSummary", "user", "branchSummary", "custom", "assistant", "assistant" };
    try testing.expectEqual(roles.len, projected_messages.len);
    for (roles, projected_messages) |role, message| try testing.expectEqualStrings(role, message.object.get("role").?.string);
    try testing.expectEqual(@as(i64, 18), projected_messages[1].object.get("tokensBefore").?.integer);
    try testing.expectEqual(@as(i64, 1767225601000), projected_messages[1].object.get("timestamp").?.integer);
    try testing.expectEqualStrings("other", projected_messages[3].object.get("fromId").?.string);
    try testing.expectEqual(@as(i64, 3), projected_messages[4].object.get("details").?.object.get("x").?.integer);
    try testing.expectEqual(@as(usize, 0), projected_messages[4].object.get("content").?.array.items.len);
    try testing.expectEqual(@as(usize, 0), projected_messages[6].object.get("content").?.array.items.len);
    try testing.expectEqualStrings("OK!", (try lastAssistant(arena, active)).?);
    const forks = try forkMessages(arena, &session);
    try testing.expectEqual(@as(usize, 3), forks.len);
    try testing.expectEqualStrings("active", forks[1].entryId);
    try testing.expectEqualStrings("part two", forks[1].text);
    try testing.expectEqualStrings("hidden", forks[2].text);
    const tail = try entriesSince(&session, "answer");
    try testing.expectEqual(@as(usize, 2), tail.len);
    try testing.expectEqualStrings("abort", tail[0].id().?);
    try testing.expect(tail[0].messageObject().?.get("content").? == .null);
    try testing.expectEqualStrings("label", leafId(&session).string);
    try testing.expectEqual(@as(usize, 0), (try entriesSince(&session, "label")).len);
    try testing.expectError(error.UnknownEntry, entriesSince(&session, ""));
    const usage = (try contextUsage(arena, &session, 1000)).?;
    try testing.expect(usage.tokens == .float);
    try testing.expect(usage.tokens.float >= 9);
    try testing.expectApproxEqAbs(usage.tokens.float / 10.0, usage.percent.float, 0.001);
}

test "PZZ RPC history writes labeled children in chronological order under the original parents" {
    const a = testing.allocator;
    var session = try pi.parseSession(a, sample);
    defer session.deinit();
    var scratch = std.heap.ArenaAllocator.init(a);
    defer scratch.deinit();
    const arena = scratch.allocator();
    const tree = try Tree.init(arena, &session);
    const raw = try std.json.Stringify.valueAlloc(arena, tree, .{});
    const parsed = try std.json.parseFromSliceLeaky(Value, arena, raw, .{});
    try testing.expectEqual(@as(usize, 1), parsed.array.items.len);
    const root = parsed.array.items[0].object;
    try testing.expectEqualStrings("base", root.get("entry").?.object.get("id").?.string);
    const children = root.get("children").?.array.items;
    try testing.expectEqual(@as(usize, 2), children.len);
    try testing.expectEqualStrings("favorite", children[0].object.get("label").?.string);
    try testing.expectEqualStrings("2026-01-03T00:00:00.000Z", children[0].object.get("labelTimestamp").?.string);
    try testing.expectEqualStrings("active", children[0].object.get("entry").?.object.get("id").?.string);
    try testing.expectEqualStrings("other", children[1].object.get("entry").?.object.get("id").?.string);
    try testing.expectEqual(@as(usize, 0), children[1].object.get("children").?.array.items.len);
}

test "PZZ RPC history writes a deeply nested transcript without recursive tree serialization" {
    const a = testing.allocator;
    var session = try doc.init(a, "long");
    defer session.deinit();
    const arena = session.allocator();
    for (0..2048) |i| {
        const id = try pi.entryIdAlloc(arena, i);
        try pi.appendEntry(&session, try pi.newSessionInfo(arena, id, doc.leaf(&session), session.header.timestamp, "note"));
    }
    const tree = try Tree.init(arena, &session);
    const raw = try std.json.Stringify.valueAlloc(a, tree, .{});
    defer a.free(raw);
    try testing.expectEqual(@as(usize, 2048), std.mem.count(u8, raw, "\"entry\":"));
    try testing.expectEqual(@as(usize, 2048), std.mem.count(u8, raw, "]}"));
    try testing.expect(std.mem.endsWith(u8, raw, "]}]"));
}

test "PZZ RPC history reports unknown context after compaction and never substitutes a stale answer" {
    const a = testing.allocator;
    var session = try pi.parseSession(a,
        \\{"type":"session","version":3,"id":"sample"}
        \\{"type":"message","id":"done","parentId":null,"message":{"role":"assistant","content":[{"type":"text","text":"stale"}],"stopReason":"stop","usage":{"input":500,"totalTokens":500}}}
        \\{"type":"compaction","id":"checkpoint","parentId":"done","firstKeptEntryId":"done","summary":"note"}
        \\{"type":"message","id":"call","parentId":"checkpoint","message":{"role":"assistant","content":[{"type":"toolCall","id":"1","name":"read","arguments":{}}]}}
        \\
    );
    defer session.deinit();
    const arena = session.allocator();
    try testing.expect((try lastAssistant(arena, try context(arena, &session))) == null);
    try testing.expect((try contextUsage(arena, &session, 0)) == null);
    const usage = (try contextUsage(arena, &session, 5000)).?;
    try testing.expect(usage.tokens == .null and usage.percent == .null);
}

test "PZZ RPC history keeps private cursors stable across subsequent renames" {
    const a = testing.allocator;
    var store = core.session.MemoryStore{ .alloc = a };
    defer store.session_store.deinit();
    const sid = "private";
    try store.session_store.append(sid, .{ .at_ms = 42, .data = .{ .prompt = .{ .text = "which" } } });
    try store.session_store.append(sid, .{ .at_ms = 43, .data = .{ .text = .{ .text = "answer" } } });
    try store.session_store.append(sid, .{ .at_ms = 44, .data = .{ .stop = .{ .reason = .done } } });
    try store.session_store.append(sid, .{ .at_ms = 45, .name = "first", .data = .{ .noop = {} } });
    var before = try load(a, &store.session_store, null, sid, true);
    defer before.deinit();
    const cursor = doc.leaf(&before) orelse return error.MissingEntryId;
    try store.session_store.append(sid, .{ .at_ms = 46, .name = "second", .data = .{ .noop = {} } });
    var after = try load(a, &store.session_store, null, sid, true);
    defer after.deinit();
    const delta = try entriesSince(&after, cursor);
    try testing.expect(delta.len > 0);
    try testing.expectEqualStrings("second", delta[0].sessionName() orelse return error.LostRename);
    const arena = after.allocator();
    try testing.expectEqualStrings("answer", (try lastAssistant(arena, try context(arena, &after))).?);
}

test "PZZ RPC history invalidates usage after edits and includes the current system" {
    const a = testing.allocator;
    var session = try pi.parseSession(a,
        \\{"type":"session","version":3,"id":"sample"}
        \\{"type":"message","id":"u","parentId":null,"message":{"role":"user","content":"a long prompt"}}
        \\{"type":"message","id":"a","parentId":"u","message":{"role":"assistant","content":[{"type":"text","text":"ok"}],"usage":{"totalTokens":500},"stopReason":"stop"}}
        \\{"type":"context_edit","id":"e","parentId":"a","targetId":"u","replacement":null}
        \\
    );
    defer session.deinit();
    const usage = (try contextUsage(session.allocator(), &session, 1000)).?;
    try testing.expectEqual(@as(f64, 1), usage.tokens.float);
    var only_system = try pi.parseSession(a,
        \\{"type":"session","version":3,"id":"sys"}
        \\{"type":"message","id":"one","parentId":null,"message":{"role":"system","timestamp":1,"content":"1234","sections":{"title":"removed"},"toolsAdded":[{"name":"obsoleteTool","description":"skip"}]}}
        \\{"type":"message","id":"two","parentId":"one","message":{"role":"system","timestamp":2,"content":"abcd","sections":{"title":null,"note":"ok"},"toolsRemoved":[{"name":"obsoleteTool"}]}}
        \\
    );
    defer only_system.deinit();
    const result = (try contextUsage(only_system.allocator(), &only_system, 1000)).?;
    try testing.expectEqual(@as(f64, 3), result.tokens.float);
}

test "PZZ RPC history preserves escaped UTF-16 units in raw values and keys" {
    const a = testing.allocator;
    var session = try pi.parseSession(a,
        \\{"type":"session","version":3,"id":"sample"}
        \\{"type":"message","id":"u","parentId":null,"message":{"role":"user","content":"\ud800","\udc00":"x"}}
        \\
    );
    defer session.deinit();
    const arena = session.allocator();
    const raw = try std.json.Stringify.valueAlloc(arena, Entries{ .entries = session.entries.items }, .{});
    try testing.expect(std.unicode.utf8ValidateSlice(raw));
    try testing.expect(std.mem.indexOf(u8, raw, "\"content\":\"\\ud800\"") != null);
    try testing.expect(std.mem.indexOf(u8, raw, "\"\\udc00\":\"x\"") != null);
    const tree = try std.json.Stringify.valueAlloc(arena, try Tree.init(arena, &session), .{});
    try testing.expect(std.unicode.utf8ValidateSlice(tree));
    try testing.expect(std.mem.indexOf(u8, tree, "\"content\":\"\\ud800\"") != null);
    const forks = try wire.projectedAlloc(arena, try forkMessages(arena, &session), .{});
    try testing.expect(std.mem.indexOf(u8, forks, "\"text\":\"\\ud800\"") != null);
}
