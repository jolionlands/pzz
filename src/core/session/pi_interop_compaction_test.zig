//! Pi-profile import of compaction and branch summaries against the recorded oracle
//! (`tools/compaction_oracle`): the summary reaches the model wrapped as Pi's convertToLlm wraps it.
//! Native imports (`pi_carriers == false`) keep the raw summary.
const std = @import("std");
const pc = @import("pi_compaction.zig");
const pi = @import("pi_format.zig");
const interop = @import("pi_interop.zig");
const schema = @import("schema.zig");

const ref_json = @embedFile("compaction_reference.json");
const Value = std.json.Value;
const a = std.testing.allocator;

fn get(v: Value, key: []const u8) Value {
    return v.object.get(key) orelse std.debug.panic("reference lacks {s}", .{key});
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

fn promptTexts(alloc: std.mem.Allocator, events: []const schema.Event) ![][]const u8 {
    var out: std.ArrayListUnmanaged([]const u8) = .empty;
    errdefer out.deinit(alloc);
    for (events) |e| if (e.data == .prompt) try out.append(alloc, e.data.prompt.text);
    return out.toOwnedSlice(alloc);
}

fn llmUserText(msg: Value) []const u8 {
    const c = get(msg, "content");
    if (c == .string) return c.string;
    const content = c.array.items;
    std.debug.assert(content.len == 1);
    return get(content[0], "text").string;
}

test "pi compaction import: the Pi profile builds the context Pi sends after a compaction" {
    var parsed = try std.json.parseFromSlice(Value, a, ref_json, .{});
    defer parsed.deinit();
    var checked: usize = 0;
    for (get(parsed.value, "cases").array.items) |case| {
        const compaction = get(case, "compaction");
        if (compaction == .null) continue;
        errdefer std.debug.print("case {s}\n", .{get(case, "id").string});
        var session = try sessionOf(a, get(case, "entries").array.items);
        defer session.deinit();
        const path = try pc.branchEntries(a, &session);
        defer a.free(path);
        var prep = (try pc.prepare(a, path, .{
            .reserve_tokens = @intCast(get(get(case, "settings"), "reserveTokens").integer),
            .keep_recent_tokens = @intCast(get(get(case, "settings"), "keepRecentTokens").integer),
        })).?;
        defer prep.deinit(a);
        const summary = get(get(compaction, "result"), "summary").string;
        const lists = try pc.computeFileLists(a, &prep.file_ops);
        defer lists.deinit(a);
        try pc.appendCompaction(&session, "cmp1", "2026-10-01T00:15:00.000Z", summary, prep.first_kept_entry_id, prep.tokens_before, lists, null);

        const events = try interop.importEventsOpts(a, &session, .{ .pi_carriers = true });
        defer interop.freeEvents(a, events);
        const prompts = try promptTexts(a, events);
        defer a.free(prompts);
        const llm = get(get(compaction, "nextRequest"), "llmMessages").array.items;
        // Placement: the wrapped summary is the first thing the model sees.
        try std.testing.expect(events.len > 0 and events[0].data == .prompt);
        try std.testing.expectEqualStrings(llmUserText(llm[0]), prompts[0]);
        const wrapped = try pc.compactionSummaryText(a, summary);
        defer a.free(wrapped);
        try std.testing.expectEqualStrings(wrapped, prompts[0]);

        // Native control: same session, native import keeps the raw summary and the same placement.
        const native = try interop.importEventsOpts(a, &session, .{ .pi_carriers = false });
        defer interop.freeEvents(a, native);
        const native_prompts = try promptTexts(a, native);
        defer a.free(native_prompts);
        try std.testing.expectEqualStrings(summary, native_prompts[0]);
        try std.testing.expectEqual(prompts.len, native_prompts.len);
        // Only a kept branch summary (mixed-entries) differs after the first prompt.
        const id = get(case, "id").string;
        if (!std.mem.eql(u8, id, "mixed-entries")) {
            for (prompts[1..], native_prompts[1..]) |p, n| try std.testing.expectEqualStrings(n, p);
        }

        // Kept entries then later entries follow, in Pi's order: every plain user message of the
        // reference (all but the appended "next question") is a prompt, with the same text.
        // Sessions with bash/custom/branch entries convert differently in the native event model.
        if (!std.mem.eql(u8, id, "mixed-entries")) {
            var users: usize = 0;
            for (llm) |m| if (std.mem.eql(u8, get(m, "role").string, "user")) {
                users += 1;
            };
            try std.testing.expectEqual(users - 1, prompts.len);
            var k: usize = 0;
            for (llm) |m| {
                if (!std.mem.eql(u8, get(m, "role").string, "user")) continue;
                if (k == prompts.len) break;
                try std.testing.expectEqualStrings(llmUserText(m), prompts[k]);
                k += 1;
            }
        }
        checked += 1;
    }
    try std.testing.expectEqual(@as(usize, 10), checked);
}

test "pi compaction import: branch summaries and summary messages are wrapped only in the Pi profile" {
    var parsed = try std.json.parseFromSlice(Value, a, ref_json, .{});
    defer parsed.deinit();
    var branch_text: []const u8 = "";
    var compaction_text: []const u8 = "";
    for (get(parsed.value, "convertRows").array.items) |row| {
        const id = get(row, "id").string;
        if (std.mem.eql(u8, id, "branch-summary")) branch_text = llmUserText(get(row, "llm").array.items[0]);
        if (std.mem.eql(u8, id, "compaction-summary")) compaction_text = llmUserText(get(row, "llm").array.items[0]);
    }
    const raw =
        \\{"type":"session","version":3,"id":"s","timestamp":"","cwd":"synthetic"}
        \\{"type":"branch_summary","id":"b1","parentId":null,"timestamp":"2026-10-01T00:00:00.000Z","fromId":"x","summary":"went elsewhere"}
        \\{"type":"message","id":"m1","parentId":"b1","timestamp":"2026-10-01T00:00:01.000Z","message":{"role":"branchSummary","summary":"went elsewhere","fromId":"e01","timestamp":1}}
        \\{"type":"message","id":"m2","parentId":"m1","timestamp":"2026-10-01T00:00:02.000Z","message":{"role":"compactionSummary","summary":"S","tokensBefore":10,"timestamp":1}}
        \\
    ;
    var session = try pi.parseSession(a, raw);
    defer session.deinit();
    const pi_events = try interop.importEventsOpts(a, &session, .{ .pi_carriers = true });
    defer interop.freeEvents(a, pi_events);
    const pi_prompts = try promptTexts(a, pi_events);
    defer a.free(pi_prompts);
    try std.testing.expectEqual(@as(usize, 3), pi_prompts.len);
    try std.testing.expectEqualStrings(branch_text, pi_prompts[0]);
    try std.testing.expectEqualStrings(branch_text, pi_prompts[1]);
    try std.testing.expectEqualStrings(compaction_text, pi_prompts[2]);

    const native = try interop.importEventsOpts(a, &session, .{ .pi_carriers = false });
    defer interop.freeEvents(a, native);
    const native_prompts = try promptTexts(a, native);
    defer a.free(native_prompts);
    try std.testing.expectEqual(@as(usize, 3), native_prompts.len);
    try std.testing.expectEqualStrings("went elsewhere", native_prompts[0]);
    try std.testing.expectEqualStrings("went elsewhere", native_prompts[1]);
    try std.testing.expectEqualStrings("S", native_prompts[2]);
}

test "pi compaction import: wrapping allocation failure sweep with resize declined leaves no leak" {
    const raw =
        \\{"type":"session","version":3,"id":"s","timestamp":"","cwd":"synthetic"}
        \\{"type":"branch_summary","id":"b1","parentId":null,"timestamp":"2026-10-01T00:00:00.000Z","fromId":"x","summary":"went elsewhere"}
        \\{"type":"compaction","id":"c1","parentId":"b1","timestamp":"2026-10-01T00:00:02.000Z","summary":"S","firstKeptEntryId":"b1","tokensBefore":10}
        \\
    ;
    var session = try pi.parseSession(a, raw);
    defer session.deinit();
    var fail_index: usize = 0;
    var failed_once = false;
    while (true) : (fail_index += 1) {
        var failing = std.testing.FailingAllocator.init(a, .{ .fail_index = fail_index, .resize_fail_index = 0 });
        if (interop.importEventsOpts(failing.allocator(), &session, .{ .pi_carriers = true })) |events| {
            interop.freeEvents(failing.allocator(), events);
            try std.testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
            break;
        } else |err| {
            try std.testing.expect(err == error.OutOfMemory);
            try std.testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
            failed_once = true;
        }
    }
    try std.testing.expect(failed_once);
}
