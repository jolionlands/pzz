//! Port of Pi 1.4.0 `pi-ai/dist/utils/transcript.js`.
//! Every function that returns a slice allocates with `a`; pass an arena.
//! Tools are compared by name, desc and schema (Pi: name, description, parameters,
//! constrainedSampling, which pz does not model).
const std = @import("std");
const api = @import("api.zig");
const text = @import("text.zig");

const Allocator = std.mem.Allocator;
const Msg = api.Msg;
const Tool = api.Tool;

/// Pi `TranscriptContext`: messages whose leading system message holds prompt and tools.
pub const Context = struct { msgs: []const Msg };

/// `createInitialSystemMessage`: null when both prompt and tools are empty.
pub fn createInitialSystemMessage(a: Allocator, system_prompt: ?[]const u8, tools: []const Tool) Allocator.Error!?Msg {
    const sp = system_prompt orelse "";
    if (sp.len == 0 and tools.len == 0) return null;
    const parts = try a.alloc(api.Part, 1);
    parts[0] = .{ .text = sp };
    return Msg{ .role = .system, .parts = parts, .tools_added = tools, .timestamp_ms = 0 };
}

/// `normalizeContext`: fold prompt and tools into a leading system message.
pub fn normalizeContext(a: Allocator, system_prompt: ?[]const u8, tools: []const Tool, msgs: []const Msg) Allocator.Error!Context {
    const first = (try createInitialSystemMessage(a, system_prompt, tools)) orelse return .{ .msgs = msgs };
    const out = try a.alloc(Msg, msgs.len + 1);
    out[0] = first;
    @memcpy(out[1..], msgs);
    return .{ .msgs = out };
}

pub fn getInitialSystemMessage(msgs: []const Msg) ?Msg {
    if (msgs.len > 0 and msgs[0].role == .system) return msgs[0];
    return null;
}

pub fn withoutInitialSystemMessage(msgs: []const Msg) []const Msg {
    return if (getInitialSystemMessage(msgs) != null) msgs[1..] else msgs;
}

/// `getCurrentTools`: replay removals then additions of every system message, in order.
pub fn getCurrentTools(a: Allocator, msgs: []const Msg) Allocator.Error![]const Tool {
    var out: std.ArrayList(Tool) = .empty;
    for (msgs) |m| {
        if (m.role != .system) continue;
        for (m.tools_removed) |r| {
            for (out.items, 0..) |t, i| if (std.mem.eql(u8, t.name, r.name)) {
                _ = out.orderedRemove(i);
                break;
            };
        }
        for (m.tools_added) |t| {
            var found = false;
            for (out.items) |*o| if (std.mem.eql(u8, o.name, t.name)) {
                o.* = t; // Map.set keeps the first insertion position
                found = true;
                break;
            };
            if (!found) try out.append(a, t);
        }
    }
    return out.toOwnedSlice(a);
}

/// `getCurrentSystemMessage`: replay all system messages into one.
pub fn getCurrentSystemMessage(a: Allocator, msgs: []const Msg) Allocator.Error!?Msg {
    var content: std.ArrayList(u8) = .empty;
    var sections: std.ArrayList(api.Section) = .empty;
    var timestamp: ?i64 = null;
    for (msgs) |m| {
        if (m.role != .system) continue;
        if (timestamp == null) timestamp = m.timestamp_ms;
        const t = try text.contentText(a, m.parts, "\n");
        if (t.len > 0) {
            if (content.items.len > 0) try content.appendSlice(a, "\n\n");
            try content.appendSlice(a, t);
        }
        for (m.sections) |s| {
            var idx: ?usize = null;
            for (sections.items, 0..) |e, i| if (std.mem.eql(u8, e.name, s.name)) {
                idx = i;
                break;
            };
            if (s.text == null) {
                if (idx) |i| _ = sections.orderedRemove(i);
            } else if (idx) |i| {
                sections.items[i] = s;
            } else try sections.append(a, s);
        }
    }
    const tools = try getCurrentTools(a, msgs);
    if (timestamp == null and tools.len == 0) return null;
    const parts = try a.alloc(api.Part, 1);
    parts[0] = .{ .text = try content.toOwnedSlice(a) };
    return Msg{
        .role = .system,
        .parts = parts,
        .sections = try sections.toOwnedSlice(a),
        .tools_added = tools,
        .timestamp_ms = timestamp orelse 0,
    };
}

/// `collapseSystemMessages`: replayed system message first, all others dropped.
pub fn collapseSystemMessages(a: Allocator, ctx: Context) Allocator.Error!Context {
    const head = try getCurrentSystemMessage(a, ctx.msgs);
    var out: std.ArrayList(Msg) = .empty;
    if (head) |h| try out.append(a, h);
    for (ctx.msgs) |m| if (m.role != .system) try out.append(a, m);
    return .{ .msgs = try out.toOwnedSlice(a) };
}

/// `resolveTranscript`.
pub fn resolveTranscript(a: Allocator, ctx: Context, supports_mid_convo_system: bool) Allocator.Error!Context {
    return if (supports_mid_convo_system) ctx else collapseSystemMessages(a, ctx);
}

fn toolEql(l: Tool, r: Tool) bool {
    return std.mem.eql(u8, l.name, r.name) and
        std.mem.eql(u8, l.desc, r.desc) and
        std.mem.eql(u8, l.schema, r.schema) and
        l.constrained_sampling == r.constrained_sampling;
}

fn findTool(list: []const Tool, name: []const u8) ?Tool {
    for (list) |t| if (std.mem.eql(u8, t.name, name)) return t;
    return null;
}

pub const ToolChanges = struct { tools_added: []const Tool, tools_removed: []const api.ToolRef };

/// `getToolStateChanges`: a changed definition is a removal plus an addition.
pub fn getToolStateChanges(a: Allocator, previous: []const Tool, current: []const Tool) Allocator.Error!ToolChanges {
    var added: std.ArrayList(Tool) = .empty;
    var removed: std.ArrayList(api.ToolRef) = .empty;
    for (current) |t| {
        const p = findTool(previous, t.name);
        if (p == null or !toolEql(p.?, t)) try added.append(a, t);
    }
    for (previous) |t| {
        const c = findTool(current, t.name);
        if (c == null or !toolEql(t, c.?)) try removed.append(a, .{ .name = t.name });
    }
    return .{ .tools_added = try added.toOwnedSlice(a), .tools_removed = try removed.toOwnedSlice(a) };
}

pub const ToolSupport = enum { none, changes, additions };

pub const ResolvedTools = struct { request_tools: []const Tool, folded_system_messages: usize };

/// Index of the last system message (among system messages only) with a removal or
/// same-name redeclaration, or null.
fn lastNonAdditive(a: Allocator, sys: []const Msg) Allocator.Error!?usize {
    var declared: std.StringHashMapUnmanaged(void) = .empty;
    var last: ?usize = null;
    for (sys, 0..) |m, i| {
        if (m.tools_removed.len > 0) last = i;
        for (m.tools_added) |t| {
            if (declared.contains(t.name)) last = i;
            try declared.put(a, t.name, {});
        }
    }
    return last;
}

/// `resolveTranscriptTools`: split tool declarations between the request's top-level
/// list and in-place changes.
pub fn resolveTranscriptTools(a: Allocator, msgs: []const Msg, support: ToolSupport) Allocator.Error!ResolvedTools {
    var sys: std.ArrayList(Msg) = .empty;
    for (msgs) |m| if (m.role == .system) try sys.append(a, m);
    switch (support) {
        .none => return .{ .request_tools = try getCurrentTools(a, sys.items), .folded_system_messages = sys.items.len },
        .changes => return .{ .request_tools = &.{}, .folded_system_messages = 0 },
        .additions => {
            const init: usize = if (getInitialSystemMessage(msgs) != null) 1 else 0;
            const na: usize = if (try lastNonAdditive(a, sys.items)) |i| i + 1 else 0;
            const folded = @max(init, na);
            return .{ .request_tools = try getCurrentTools(a, sys.items[0..folded]), .folded_system_messages = folded };
        },
    }
}

fn sysMsg(parts: []const api.Part, o: struct { sections: []const api.Section = &.{}, add: []const Tool = &.{}, rem: []const api.ToolRef = &.{}, ts: i64 = 0 }) Msg {
    return .{ .role = .system, .parts = parts, .sections = o.sections, .tools_added = o.add, .tools_removed = o.rem, .timestamp_ms = o.ts };
}

test "PI140-P16-system-message" {
    const pf = @import("../session/pi_format.zig");
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const m = sysMsg(&.{.{ .text = "c" }}, .{ .sections = &.{.{ .name = "s", .text = "t" }}, .add = &.{.{ .name = "a" }}, .rem = &.{.{ .name = "r" }} });
    try std.testing.expectEqual(@as(usize, 1), m.sections.len);
    try std.testing.expectEqual(@as(usize, 1), m.tools_added.len);
    try std.testing.expectEqual(@as(usize, 1), m.tools_removed.len);
    // A plain message behaves as today, and the native JSON shape is unchanged.
    const plain: Msg = .{ .role = .system, .parts = &.{.{ .text = "p" }} };
    try std.testing.expectEqual(@as(usize, 0), plain.sections.len);
    const js = try std.json.Stringify.valueAlloc(a, plain, .{});
    try std.testing.expect(std.mem.indexOf(u8, js, "sections") == null);

    // Session entry round trip keeps the fields.
    var sys: std.json.ObjectMap = try pf.newObjectMap(a);
    try sys.put(a, "role", .{ .string = "system" });
    var secs: std.json.ObjectMap = try pf.newObjectMap(a);
    try secs.put(a, "s", .{ .string = "t" });
    try secs.put(a, "d", .null);
    try sys.put(a, "sections", .{ .object = secs });
    var added: std.json.Array = .init(a);
    var tool: std.json.ObjectMap = try pf.newObjectMap(a);
    try tool.put(a, "name", .{ .string = "a" });
    try added.append(.{ .object = tool });
    try sys.put(a, "toolsAdded", .{ .array = added });
    const entry = try pf.newCompactionWithSystem(a, "k", null, "2026-08-16T00:04:14.000Z", "s", null, 1, sys);
    const got = entry.field("systemMessage").?.object;
    try std.testing.expectEqualStrings("t", got.get("sections").?.object.get("s").?.string);
    try std.testing.expect(got.get("sections").?.object.get("d").? == .null);
    try std.testing.expectEqualStrings("a", got.get("toolsAdded").?.array.items[0].object.get("name").?.string);
}

test "PI140-P17-transcript-helpers" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const m = sysMsg(&.{.{ .text = "base" }}, .{ .sections = &.{ .{ .name = "x", .text = "xx" }, .{ .name = "e", .text = "" }, .{ .name = "gone", .text = null } } });
    const joined = try text.getSystemMessageText(a, m);
    try std.testing.expectEqualStrings("base\n\nxx", joined);

    const upd = try text.renderSystemMessageUpdate(a, sysMsg(&.{}, .{ .sections = &.{ .{ .name = "x", .text = "new" }, .{ .name = "y", .text = null } } }));
    try std.testing.expectEqualStrings("Updated system prompt section \"x\":\n\nnew\n\nRemoved system prompt section \"y\".", upd);

    const ta = [_]Tool{.{ .name = "a" }};
    const tb = [_]Tool{.{ .name = "b" }};
    const user: Msg = .{ .role = .user, .parts = &.{.{ .text = "hi" }} };
    const ctx = try normalizeContext(a, "p0", &ta, &.{user});
    try std.testing.expectEqual(@as(usize, 2), ctx.msgs.len);
    try std.testing.expect(getInitialSystemMessage(ctx.msgs) != null);

    const later = sysMsg(&.{.{ .text = "late" }}, .{ .add = &tb, .rem = &.{.{ .name = "a" }}, .ts = 5 });
    const all = [_]Msg{ ctx.msgs[0], user, later, user };
    const kept = try resolveTranscript(a, .{ .msgs = &all }, true);
    try std.testing.expectEqual(@as(usize, 4), kept.msgs.len);
    const col = try resolveTranscript(a, .{ .msgs = &all }, false);
    try std.testing.expectEqual(@as(usize, 3), col.msgs.len);
    try std.testing.expectEqual(api.Role.system, col.msgs[0].role);
    try std.testing.expectEqualStrings("p0\n\nlate", col.msgs[0].parts[0].text);
    try std.testing.expectEqual(@as(usize, 1), col.msgs[0].tools_added.len);
    try std.testing.expectEqualStrings("b", col.msgs[0].tools_added[0].name);
    try std.testing.expectEqual(@as(usize, 0), withoutInitialSystemMessage(col.msgs).len - 2);

    const at0 = try getCurrentTools(a, all[0..2]);
    try std.testing.expectEqualStrings("a", at0[0].name);
    const r_none = try resolveTranscriptTools(a, &all, .none);
    try std.testing.expectEqual(@as(usize, 1), r_none.request_tools.len);
    try std.testing.expectEqualStrings("b", r_none.request_tools[0].name);
    try std.testing.expectEqual(@as(usize, 2), r_none.folded_system_messages);
    const r_ch = try resolveTranscriptTools(a, &all, .changes);
    try std.testing.expectEqual(@as(usize, 0), r_ch.folded_system_messages);
    const r_add = try resolveTranscriptTools(a, &all, .additions);
    try std.testing.expectEqual(@as(usize, 2), r_add.folded_system_messages);
    try std.testing.expectEqualStrings("b", r_add.request_tools[0].name);

    const ch = try getToolStateChanges(a, &.{ .{ .name = "a" }, .{ .name = "k", .desc = "1" } }, &.{ .{ .name = "k", .desc = "2" }, .{ .name = "n" } });
    try std.testing.expectEqual(@as(usize, 2), ch.tools_added.len);
    try std.testing.expectEqual(@as(usize, 2), ch.tools_removed.len);
}
