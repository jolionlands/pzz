//! The summarization request body against the oracle: Pi's own `compact()` options (cacheRetention "none",
//! a fresh session id) reach pi-ai's real `openai-completions` `buildParams`, whose payload is recorded in
//! `compaction_reference.json` (`wireRows`). pz must write the same body, and with the cache option off
//! (the default) the same body Pi writes for a cached request.
const std = @import("std");
const providers = @import("../providers/api.zig");
const models_json = @import("../providers/models_json.zig");
const pi_wire = @import("../providers/pi_wire.zig");
const oc = @import("../providers/openai_compat.zig");
const pc = @import("pi_compaction.zig");
const pi = @import("pi_format.zig");
const oh = @import("ohsnap"){};

const ref_json = @embedFile("compaction_reference.json");
const Value = std.json.Value;
const a = std.testing.allocator;

fn get(v: Value, key: []const u8) Value {
    return v.object.get(key) orelse std.debug.panic("reference lacks {s}", .{key});
}

fn jsonEq(x: Value, y: Value) bool {
    switch (x) {
        .null => return y == .null,
        .bool => |b| return y == .bool and y.bool == b,
        .string => |s| return y == .string and std.mem.eql(u8, s, y.string),
        .integer, .float, .number_string => {
            const fx = num(x) orelse return false;
            const fy = num(y) orelse return false;
            return fx == fy;
        },
        .array => |arr| {
            if (y != .array or y.array.items.len != arr.items.len) return false;
            for (arr.items, y.array.items) |p, q| if (!jsonEq(p, q)) return false;
            return true;
        },
        .object => |o| {
            if (y != .object or y.object.count() != o.count()) return false;
            var it = o.iterator();
            while (it.next()) |e| {
                const other = y.object.get(e.key_ptr.*) orelse return false;
                if (!jsonEq(e.value_ptr.*, other)) return false;
            }
            return true;
        },
    }
}

fn num(v: Value) ?f64 {
    return switch (v) {
        .integer => |n| @floatFromInt(n),
        .float => |f| f,
        else => null,
    };
}

/// `jsonEq` without one key: the reply-length field changed in pi 1.4.0.
fn jsonEqExcept(x: Value, y: Value, skip: []const u8) bool {
    if (x != .object or y != .object) return jsonEq(x, y);
    if (x.object.count() != y.object.count()) return false;
    var it = x.object.iterator();
    while (it.next()) |e| {
        if (std.mem.eql(u8, e.key_ptr.*, skip)) continue;
        const other = y.object.get(e.key_ptr.*) orelse return false;
        if (!jsonEq(e.value_ptr.*, other)) return false;
    }
    return true;
}

fn modelsJson(alloc: std.mem.Allocator, model: Value) ![]u8 {
    return std.fmt.allocPrint(alloc,
        \\{{"providers":{{"{s}":{{"baseUrl":"{s}","api":"openai-completions","models":[{{"id":"{s}","name":"{s}","reasoning":false,"input":["text"],"contextWindow":10000,"maxTokens":4096,"cost":{{"input":0,"output":0,"cacheRead":0,"cacheWrite":0}}}}]}}}}}}
    , .{ get(model, "provider").string, get(model, "baseUrl").string, get(model, "id").string, get(model, "id").string });
}

fn bodyOf(alloc: std.mem.Allocator, model: Value, req: providers.Request) ![]u8 {
    const text = try modelsJson(alloc, model);
    defer alloc.free(text);
    var cfg = try models_json.parse(a, text);
    defer cfg.deinit();
    const provider_name = get(model, "provider").string;
    const id = get(model, "id").string;
    var target = (try models_json.resolveModelTarget(a, cfg.get(provider_name).?, id)).?;
    defer target.deinit(a);
    const spec = pi_wire.specFromTarget(provider_name, id, target);
    var client = try oc.Client.init(a, .{ .dialect = .chat_completions, .base_url = target.base_url, .pi = spec });
    defer client.deinit();
    return client.chatBody(alloc, req);
}

fn sessionOf(alloc: std.mem.Allocator, entries: []const Value) !pi.Session {
    var bytes: std.ArrayListUnmanaged(u8) = .empty;
    defer bytes.deinit(alloc);
    try bytes.appendSlice(alloc, "{\"type\":\"session\",\"version\":3,\"id\":\"s\",\"timestamp\":\"\",\"cwd\":\"synthetic\"}\n");
    for (entries) |entry| {
        const line = try std.json.Stringify.valueAlloc(alloc, entry, .{});
        defer alloc.free(line);
        try bytes.appendSlice(alloc, line);
        try bytes.append(alloc, '\n');
    }
    return pi.parseSession(alloc, bytes.items);
}

test "pi compaction wire: the summarization request body is Pi's (no cache key, no cache markers)" {
    var parsed = try std.json.parseFromSlice(Value, a, ref_json, .{});
    defer parsed.deinit();
    var long: Value = undefined;
    for (get(parsed.value, "cases").array.items) |c| {
        if (std.mem.eql(u8, get(c, "id").string, "long")) long = c;
    }
    var session = try sessionOf(a, get(long, "entries").array.items);
    defer session.deinit();
    const path = try pc.branchEntries(a, &session);
    defer a.free(path);
    const settings: pc.Settings = .{
        .reserve_tokens = @intCast(get(get(long, "settings"), "reserveTokens").integer),
        .keep_recent_tokens = @intCast(get(get(long, "settings"), "keepRecentTokens").integer),
    };
    var prep = (try pc.prepare(a, path, settings)).?;
    defer prep.deinit(a);
    const plan = try pc.plan(a, &prep, null);
    defer plan.deinit(a);

    var rows: usize = 0;
    for (get(parsed.value, "wireRows").array.items) |row| {
        errdefer std.debug.print("wire row {s}\n", .{get(row, "name").string});
        const parts = [2]providers.Part{ .{ .text = pc.summarization_system_prompt }, .{ .text = plan.history.? } };
        const msgs = [2]providers.Msg{ .{ .role = .system, .parts = parts[0..1] }, .{ .role = .user, .parts = parts[1..2] } };
        const max_out = pc.summaryMaxTokens(4096);
        // The cache option is what compactPi sets; a session id must not leak into the body either way.
        const req: providers.Request = .{
            .model = get(get(row, "model"), "id").string,
            .msgs = &msgs,
            .opts = .{ .max_out = max_out, .thinking = .off },
            .session_id = "real-session-id",
            .cache_none = true,
        };
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        const body = try bodyOf(arena.allocator(), get(row, "model"), req);
        var got = try std.json.parseFromSlice(Value, a, body, .{});
        defer got.deinit();
        // Pi 1.4.0: the summary request asks for the model's own output limit; the 0.85.1 row
        // records the old `0.8 × reserveTokens` cap.
        try std.testing.expectEqual(@as(i64, 800), get(get(row, "summarization"), "max_completion_tokens").integer);
        try std.testing.expectEqual(@as(i64, 4096), get(got.value, "max_completion_tokens").integer);
        try std.testing.expect(jsonEqExcept(get(row, "summarization"), got.value, "max_completion_tokens"));
        try std.testing.expect(std.mem.indexOf(u8, body, "prompt_cache_key") == null);
        try std.testing.expect(std.mem.indexOf(u8, body, "cache_control") == null);
        rows += 1;
    }
    try std.testing.expectEqual(@as(usize, 2), rows);
}

test "pi compaction wire: without the option the body keeps Pi's cache key and markers (control)" {
    var parsed = try std.json.parseFromSlice(Value, a, ref_json, .{});
    defer parsed.deinit();
    var saw_key = false;
    var saw_marker = false;
    for (get(parsed.value, "wireRows").array.items) |row| {
        errdefer std.debug.print("wire row {s}\n", .{get(row, "name").string});
        const parts = [2]providers.Part{ .{ .text = pc.summarization_system_prompt }, .{ .text = "hi" } };
        const msgs = [2]providers.Msg{ .{ .role = .system, .parts = parts[0..1] }, .{ .role = .user, .parts = parts[1..2] } };
        const req: providers.Request = .{
            .model = get(get(row, "model"), "id").string,
            .msgs = &msgs,
            .opts = .{ .max_out = 800, .thinking = .off },
            .session_id = "sess-123",
        };
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        const body = try bodyOf(arena.allocator(), get(row, "model"), req);
        var got = try std.json.parseFromSlice(Value, a, body, .{});
        defer got.deinit();
        try std.testing.expect(jsonEq(get(row, "controlWithCache"), got.value));
        if (std.mem.indexOf(u8, body, "prompt_cache_key") != null) saw_key = true;
        if (std.mem.indexOf(u8, body, "cache_control") != null) saw_marker = true;
    }
    try std.testing.expect(saw_key);
    try std.testing.expect(saw_marker);
}

const Boundary = struct {
    stored_entries: usize,
    branch_entries: usize,
    kept_current_user: bool,
    kept_metadata: bool,
    split_turn: bool,
    history_request: bool,
    prefix_request: bool,
    wire_max_tokens: i64,
};

const boundary_fixture =
    \\{"type":"session","version":3,"id":"s","timestamp":"2026-10-28T00:00:00.000Z","cwd":"synthetic"}
    \\{"type":"message","id":"u0","parentId":null,"timestamp":"2026-10-28T00:00:00.001Z","message":{"role":"user","content":[{"type":"text","text":"Remember cobalt."}],"timestamp":1}}
    \\{"type":"message","id":"a0","parentId":"u0","timestamp":"2026-10-28T00:00:00.002Z","message":{"role":"assistant","api":"openai-completions","provider":"capture","model":"cap-model","content":[{"type":"text","text":"seed answer"}],"usage":{"input":11,"output":7,"totalTokens":18},"stopReason":"stop","timestamp":2}}
    \\{"type":"custom","id":"n0","parentId":"a0","timestamp":"2026-10-28T00:00:00.002Z","customType":"pz.events","data":{"version":1,"entryIds":["u0","a0"],"events":[],"openAssistantId":null,"piAssistantId":"a0"}}
    \\{"type":"message","id":"u1","parentId":"n0","timestamp":"2026-10-28T00:00:00.003Z","message":{"role":"user","content":[{"type":"text","text":"Continue."}],"timestamp":3}}
    \\{"type":"message","id":"e1","parentId":"u1","timestamp":"2026-10-28T00:00:00.004Z","message":{"role":"assistant","api":"openai-completions","provider":"capture","model":"cap-model","content":[],"usage":{"input":0,"output":0,"totalTokens":0},"stopReason":"error","errorMessage":"context_length_exceeded","timestamp":4}}
    \\
;

fn boundaryOf(custom_type: []const u8) !Boundary {
    const fixture = try std.mem.replaceOwned(u8, a, boundary_fixture, "pz.events", custom_type);
    defer a.free(fixture);
    var session = try pi.parseSession(a, fixture);
    defer session.deinit();
    const before = try pi.writeSessionAlloc(a, &session);
    defer a.free(before);
    const path = try pc.branchEntries(a, &session);
    defer a.free(path);
    const settings: pc.Settings = .{ .reserve_tokens = 1000, .keep_recent_tokens = 1 };
    var prep = (try pc.prepare(a, path, settings)).?;
    defer prep.deinit(a);
    const plan = try pc.plan(a, &prep, null);
    defer plan.deinit(a);
    const summary_text = plan.history orelse plan.turn_prefix.?;
    const parts = [2]providers.Part{ .{ .text = pc.summarization_system_prompt }, .{ .text = summary_text } };
    const msgs = [2]providers.Msg{ .{ .role = .system, .parts = parts[0..1] }, .{ .role = .user, .parts = parts[1..2] } };
    const req: providers.Request = .{ .model = "cap-model", .msgs = &msgs, .cache_none = true, .opts = .{
        .max_out = pc.summaryMaxTokens(4096),
        .thinking = .off,
    } };
    var model = try std.json.parseFromSlice(Value, a, "{\"provider\":\"capture\",\"baseUrl\":\"http://127.0.0.1:1/v1\",\"id\":\"cap-model\"}", .{});
    defer model.deinit();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const body = try bodyOf(arena.allocator(), model.value, req);
    var parsed = try std.json.parseFromSlice(Value, a, body, .{});
    defer parsed.deinit();
    const after = try pi.writeSessionAlloc(a, &session);
    defer a.free(after);
    try std.testing.expectEqualStrings(before, after);
    // The borrowed branch view must not remove the native audit record on disk.
    try std.testing.expectEqualStrings(custom_type, session.entries.items[2].customType().?);
    return .{
        .stored_entries = session.entries.items.len,
        .branch_entries = path.len,
        .kept_current_user = std.mem.eql(u8, prep.first_kept_entry_id, "u1"),
        .kept_metadata = std.mem.eql(u8, prep.first_kept_entry_id, "n0"),
        .split_turn = prep.is_split_turn,
        .history_request = plan.history != null,
        .prefix_request = plan.turn_prefix != null,
        .wire_max_tokens = get(parsed.value, "max_completion_tokens").integer,
    };
}

test "pi compaction wire: native audit metadata does not split a complete turn" {
    try oh.snap(@src(),
        \\core.session.pi_compaction_wire_test.Boundary
        \\  .stored_entries: usize = 5
        \\  .branch_entries: usize = 5
        \\  .kept_current_user: bool = true
        \\  .kept_metadata: bool = false
        \\  .split_turn: bool = false
        \\  .history_request: bool = true
        \\  .prefix_request: bool = false
        \\  .wire_max_tokens: i64 = 4096
    ).expectEqual(try boundaryOf("pz.events"));
}

test "pi compaction wire: ordinary Pi metadata keeps its scanback and split behavior" {
    try oh.snap(@src(),
        \\core.session.pi_compaction_wire_test.Boundary
        \\  .stored_entries: usize = 5
        \\  .branch_entries: usize = 5
        \\  .kept_current_user: bool = false
        \\  .kept_metadata: bool = true
        \\  .split_turn: bool = true
        \\  .history_request: bool = false
        \\  .prefix_request: bool = true
        \\  .wire_max_tokens: i64 = 4096
    ).expectEqual(try boundaryOf("fixture:metadata"));
}

const Scanback = struct {
    kept_ordinary_metadata: bool,
    split_turn: bool,
    history_request: bool,
    prefix_request: bool,
    branch_entries: usize,
};

test "pi compaction wire: private records around ordinary metadata preserve its scanback" {
    const inserted =
        \\{"type":"custom","id":"m0","parentId":"n0","timestamp":"2026-10-28T00:00:00.002Z","customType":"fixture:metadata","data":{}}
        \\{"type":"custom","id":"n1","parentId":"m0","timestamp":"2026-10-28T00:00:00.002Z","customType":"pz.events","data":{"version":1,"entryIds":[],"events":[],"openAssistantId":null}}
        \\
    ;
    const marker = "{\"type\":\"message\",\"id\":\"u1\"";
    const with_metadata = try std.mem.replaceOwned(u8, a, boundary_fixture, marker, inserted ++ marker);
    defer a.free(with_metadata);
    const fixture = try std.mem.replaceOwned(u8, a, with_metadata, "\"id\":\"u1\",\"parentId\":\"n0\"", "\"id\":\"u1\",\"parentId\":\"n1\"");
    defer a.free(fixture);
    var session = try pi.parseSession(a, fixture);
    defer session.deinit();
    const before = try pi.writeSessionAlloc(a, &session);
    defer a.free(before);
    const path = try pc.branchEntries(a, &session);
    defer a.free(path);
    var prep = (try pc.prepare(a, path, .{ .reserve_tokens = 1000, .keep_recent_tokens = 1 })).?;
    defer prep.deinit(a);
    const plan = try pc.plan(a, &prep, null);
    defer plan.deinit(a);
    const after = try pi.writeSessionAlloc(a, &session);
    defer a.free(after);
    try std.testing.expectEqualStrings(before, after);
    try oh.snap(@src(),
        \\core.session.pi_compaction_wire_test.Scanback
        \\  .kept_ordinary_metadata: bool = true
        \\  .split_turn: bool = true
        \\  .history_request: bool = false
        \\  .prefix_request: bool = true
        \\  .branch_entries: usize = 7
    ).expectEqual(Scanback{
        .kept_ordinary_metadata = std.mem.eql(u8, prep.first_kept_entry_id, "m0"),
        .split_turn = prep.is_split_turn,
        .history_request = plan.history != null,
        .prefix_request = plan.turn_prefix != null,
        .branch_entries = path.len,
    });
}

const NoCompaction = struct {
    branch_entries: usize,
    stored_entries: usize,
    prepared: bool,
    why_nothing_to_compact: bool,
};

test "pi compaction wire: an audit-only branch has nothing to compact" {
    var session = try pi.parseSession(a,
        \\{"type":"session","version":3,"id":"s","timestamp":"2026-10-28T00:00:00.000Z","cwd":"synthetic"}
        \\{"type":"custom","id":"n0","parentId":null,"timestamp":"2026-10-28T00:00:00.001Z","customType":"pz.events","data":{"version":1,"entryIds":[],"events":[],"openAssistantId":null}}
        \\
    );
    defer session.deinit();
    const path = try pc.branchEntries(a, &session);
    defer a.free(path);
    var prep = try pc.prepare(a, path, .{});
    defer if (prep) |*value| value.deinit(a);
    try oh.snap(@src(),
        \\core.session.pi_compaction_wire_test.NoCompaction
        \\  .branch_entries: usize = 1
        \\  .stored_entries: usize = 1
        \\  .prepared: bool = false
        \\  .why_nothing_to_compact: bool = true
    ).expectEqual(NoCompaction{
        .branch_entries = path.len,
        .stored_entries = session.entries.items.len,
        .prepared = prep != null,
        .why_nothing_to_compact = pc.whyNotPrepared(path) == .nothing_to_compact,
    });
}

test "pi compaction wire: a header-only session has no branch to compact" {
    var session = try pi.parseSession(a,
        \\{"type":"session","version":3,"id":"s","timestamp":"2026-10-28T00:00:00.000Z","cwd":"synthetic"}
        \\
    );
    defer session.deinit();
    const path = try pc.branchEntries(a, &session);
    defer a.free(path);
    var prep = try pc.prepare(a, path, .{});
    defer if (prep) |*value| value.deinit(a);
    try oh.snap(@src(),
        \\core.session.pi_compaction_wire_test.NoCompaction
        \\  .branch_entries: usize = 0
        \\  .stored_entries: usize = 0
        \\  .prepared: bool = false
        \\  .why_nothing_to_compact: bool = true
    ).expectEqual(NoCompaction{
        .branch_entries = path.len,
        .stored_entries = session.entries.items.len,
        .prepared = prep != null,
        .why_nothing_to_compact = pc.whyNotPrepared(path) == .nothing_to_compact,
    });
}

const PrivateAnchor = struct {
    branch_has_private_anchor: bool,
    boundary_start: usize,
    context_has_kept_user: bool,
    next_prepared: bool,
    next_history_has_kept_user: bool,
    stored_entries: usize,
};

test "pi compaction wire: existing private compaction anchors preserve context and the next boundary" {
    // The old application's real overflow capture persisted this private-anchor
    // shape. Pi can also create it when compacting a shared PZ session file.
    const raw = boundary_fixture ++
        \\{"type":"compaction","id":"c1","parentId":"e1","timestamp":"2026-10-28T00:00:00.005Z","summary":"existing summary","firstKeptEntryId":"n0","tokensBefore":28,"details":{"readFiles":[],"modifiedFiles":[]},"fromHook":false}
        \\{"type":"message","id":"u2","parentId":"c1","timestamp":"2026-10-28T00:00:00.006Z","message":{"role":"user","content":[{"type":"text","text":"Probe again."}],"timestamp":6}}
        \\
    ;
    var session = try pi.parseSession(a, raw);
    defer session.deinit();
    const before = try pi.writeSessionAlloc(a, &session);
    defer a.free(before);
    const path = try pc.branchEntries(a, &session);
    defer a.free(path);
    const bounds = pc.boundary(path);
    const context = try pc.contextEntries(a, path);
    defer a.free(context);
    const messages = try pc.contextMessages(a, context);
    defer a.free(messages);
    const conversation = try pc.serializeConversation(a, messages);
    defer a.free(conversation);
    var prep = try pc.prepare(a, path, .{ .reserve_tokens = 1000, .keep_recent_tokens = 1 });
    defer if (prep) |*value| value.deinit(a);
    var next_keeps_user = false;
    if (prep) |*value| {
        const plan = try pc.plan(a, value, null);
        defer plan.deinit(a);
        next_keeps_user = if (plan.history) |history| std.mem.indexOf(u8, history, "[User]: Continue.") != null else false;
    }
    var has_anchor = false;
    for (path) |entry| {
        if (entry.id()) |id| {
            if (std.mem.eql(u8, id, "n0")) has_anchor = true;
        }
    }
    const after = try pi.writeSessionAlloc(a, &session);
    defer a.free(after);
    try std.testing.expectEqualStrings(before, after);
    try oh.snap(@src(),
        \\core.session.pi_compaction_wire_test.PrivateAnchor
        \\  .branch_has_private_anchor: bool = true
        \\  .boundary_start: usize = 2
        \\  .context_has_kept_user: bool = true
        \\  .next_prepared: bool = true
        \\  .next_history_has_kept_user: bool = true
        \\  .stored_entries: usize = 7
    ).expectEqual(PrivateAnchor{
        .branch_has_private_anchor = has_anchor,
        .boundary_start = bounds.start,
        .context_has_kept_user = std.mem.indexOf(u8, conversation, "[User]: Continue.") != null,
        .next_prepared = prep != null,
        .next_history_has_kept_user = next_keeps_user,
        .stored_entries = session.entries.items.len,
    });
}
