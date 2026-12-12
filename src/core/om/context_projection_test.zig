//! Row P17: the owner's `pi-blackhole` 0.5.3 package, native — the
//! `context` hook: the append-chain projection and the retained tool output
//! projection (`src/hooks/compaction-context.ts`).
const std = @import("std");
const pi = @import("../session/pi_format.zig");
const pc = @import("../session/pi_compaction.zig");
const pi_interop = @import("../session/pi_interop.zig");
const projection = @import("context_projection.zig");

/// A session Pi wrote with the package: a version-2 append compaction with
/// one segment and a trailing note.
const append_session =
    \\{"type":"session","version":3,"id":"s1","timestamp":"2026-11-03T09:00:00.000Z","cwd":"/work"}
    \\{"type":"message","id":"e0","parentId":null,"timestamp":"2026-11-03T10:00:00.000Z","message":{"role":"user","content":[{"type":"text","text":"first ask"}]}}
    \\{"type":"message","id":"e1","parentId":"e0","timestamp":"2026-11-03T10:01:00.000Z","message":{"role":"assistant","content":[{"type":"text","text":"first answer"}]}}
    \\{"type":"compaction","id":"c1","parentId":"e1","timestamp":"2026-11-03T10:10:00.000Z","summary":"the fallback summary","firstKeptEntryId":"e1","details":{"compactor":"blackhole","version":2,"summaryMode":"append","chainStart":true,"segment":{"sequence":1,"summary":"[Blackhole Append Segment 1]\nCoverage: e0..e1; firstKept=e1; sourceMessages=2\nRead segments in sequence. Later segments override earlier conflicting state.\n\nthe segment summary","coverage":{"firstCoveredEntryId":"e0","lastCoveredEntryId":"e1","firstKeptEntryId":"e1","sourceMessageCount":2},"tokensBefore":1200},"trailingSummary":"the trailing note","sections":["Session Goal"],"sourceMessageCount":2,"previousSummaryUsed":false}}
;

/// A session with a tool result the compaction dropped.
const tool_output_session =
    \\{"type":"session","version":3,"id":"s1","timestamp":"2026-11-03T09:00:00.000Z","cwd":"/work"}
    \\{"type":"message","id":"e0","parentId":null,"timestamp":"2026-11-03T10:00:00.000Z","message":{"role":"user","content":[{"type":"text","text":"run it"}]}}
    \\{"type":"message","id":"e1","parentId":"e0","timestamp":"2026-11-03T10:01:00.000Z","message":{"role":"toolResult","toolCallId":"t1","toolName":"bash","content":[{"type":"text","text":"the output"}]}}
;

test "P17 the version-2 append details are read the package's way" {
    const alloc = std.testing.allocator;
    var session = try pi.parseSession(alloc, append_session ++ "\n");
    defer session.deinit();
    const entries = session.entries.items;
    // `src/details.ts:67-129`: the fail-closed validator.
    const details = entries[entries.len - 1].field("details").?;
    try std.testing.expect(projection.isAppendDetails(details));
    // The version-1 details pz writes are not an append chain.
    try std.testing.expect(!projection.isAppendDetails(null));
    try std.testing.expect(!projection.isAppendDetails(.{ .object = .{} }));
}

test "P17 the append chain's segment carries the package's marker" {
    const alloc = std.testing.allocator;
    var session = try pi.parseSession(alloc, append_session ++ "\n");
    defer session.deinit();
    const entries = session.entries.items;
    // `src/core/compaction-chain.ts:300-345` (`collectActiveSegments`).
    const chain = try projection.collectActiveSegments(alloc, entries);
    const segments = switch (chain) {
        .ok => |list| list,
        .failed => return error.TestUnexpectedResult,
    };
    defer alloc.free(segments);
    try std.testing.expectEqual(@as(usize, 1), segments.len);
    try std.testing.expectEqual(@as(u32, 1), segments[0].sequence);
    // `src/core/compaction-chain.ts:428-443` (`renderSegmentCoverageMarker`).
    const marker = try projection.renderSegmentCoverageMarker(alloc, segments[0].sequence, segments[0].coverage);
    defer alloc.free(marker);
    try std.testing.expectEqualStrings(
        "[Blackhole Append Segment 1]\n" ++
            "Coverage: e0..e1; firstKept=e1; sourceMessages=2\n" ++
            "Read segments in sequence. Later segments override earlier conflicting state.",
        marker,
    );
}

test "PZZ retention frees an incomplete append chain before falling back" {
    const a = std.testing.allocator;
    const tail = try std.mem.replaceOwned(u8, a, append_session ++ "\n", "\"chainStart\":true", "\"chainStart\":false");
    defer a.free(tail);
    const bytes = try std.mem.replaceOwned(u8, a, tail, "\"sequence\":1", "\"sequence\":2");
    defer a.free(bytes);
    var session = try pi.parseSession(a, bytes);
    defer session.deinit();
    const chain = try projection.collectActiveSegments(a, session.entries.items);
    try std.testing.expectEqual(projection.ChainReason.missing_chain_start, chain.failed);
}

test "PZZ retention rejects counts outside the native range without rolling over" {
    const a = std.testing.allocator;
    const non_start = try std.mem.replaceOwned(u8, a, append_session ++ "\n", "\"chainStart\":true", "\"chainStart\":false");
    defer a.free(non_start);
    inline for (.{
        .{ "\"sequence\":1", "\"sequence\":4294967296" },
        .{ "\"sourceMessageCount\":2", "\"sourceMessageCount\":4294967296" },
        .{ "\"sequence\":1", "\"sequence\":1e100" },
    }) |change| {
        const base = if (std.mem.eql(u8, change[0], "\"sequence\":1")) non_start else append_session ++ "\n";
        const bytes = try std.mem.replaceOwned(u8, a, base, change[0], change[1]);
        defer a.free(bytes);
        var session = try pi.parseSession(a, bytes);
        defer session.deinit();
        const entries = session.entries.items;
        const details = entries[entries.len - 1].field("details").?;
        const overflowing_integer = std.mem.endsWith(u8, change[1], "4294967296");
        try std.testing.expectEqual(overflowing_integer, projection.isAppendDetails(details));
        const chain = try projection.collectActiveSegments(a, entries);
        try std.testing.expectEqual(projection.ChainReason.latest_not_append, chain.failed);
        const result = try projection.branchProjection(a, entries);
        defer if (result) |p| a.free(p.segments);
        try std.testing.expect(result == null);
    }
}

test "PZZ retention renders legacy coverage with and without a rebase" {
    const a = std.testing.allocator;
    var coverage: projection.Coverage = .{
        .first_covered_entry_id = "a",
        .last_covered_entry_id = "b",
        .first_kept_entry_id = "c",
        .source_message_count = 2,
        .includes_legacy_summary = true,
    };
    const plain = try projection.renderSegmentCoverageMarker(a, 1, coverage);
    defer a.free(plain);
    try std.testing.expect(std.mem.indexOf(u8, plain, "legacySummary=true\n") != null);
    coverage.rebased_from_compaction_id = "p1";
    const rebased = try projection.renderSegmentCoverageMarker(a, 1, coverage);
    defer a.free(rebased);
    try std.testing.expect(std.mem.indexOf(u8, rebased, "legacySummary=true; rebasedFrom=p1\n") != null);
}

test "P17 the context carries the segments and the trailing note" {
    const alloc = std.testing.allocator;
    var session = try pi.parseSession(alloc, append_session ++ "\n");
    defer session.deinit();
    const entries = session.entries.items;
    const messages = try pc.contextMessages(alloc, entries);
    defer alloc.free(messages);
    // The compaction entry contributes the one fallback summary.
    try std.testing.expectEqual(@as(usize, 3), messages.len);
    switch (messages[2]) {
        .compaction_summary => |text| try std.testing.expectEqualStrings("the fallback summary", text),
        else => return error.TestUnexpectedResult,
    }
    // `src/core/compaction-chain.ts:560-606` (`projectAppendOnlyContext`):
    // the fallback summary becomes the segment and the trailing note.
    const projected = try projection.projectAppendOnlyContext(alloc, messages, entries);
    defer alloc.free(projected);
    try std.testing.expectEqual(@as(usize, 4), projected.len);
    switch (projected[2]) {
        .compaction_summary => |text| try std.testing.expect(std.mem.indexOf(u8, text, "[Blackhole Append Segment 1]") != null),
        else => return error.TestUnexpectedResult,
    }
    switch (projected[3]) {
        .custom => |content| switch (content) {
            .string => |text| try std.testing.expectEqualStrings("the trailing note", text),
            else => return error.TestUnexpectedResult,
        },
        else => return error.TestUnexpectedResult,
    }
    // The messages around the summary stay.
    switch (projected[0]) {
        .user => {},
        else => return error.TestUnexpectedResult,
    }
}

test "P17 a session without an append chain is left alone" {
    const alloc = std.testing.allocator;
    var session = try pi.parseSession(alloc,
        \\{"type":"session","version":3,"id":"s1","timestamp":"2026-11-03T09:00:00.000Z","cwd":"/work"}
        \\{"type":"message","id":"e0","parentId":null,"timestamp":"2026-11-03T10:00:00.000Z","message":{"role":"user","content":[{"type":"text","text":"first ask"}]}}
        ++ "\n",
    );
    defer session.deinit();
    const entries = session.entries.items;
    const chain = try projection.collectActiveSegments(alloc, entries);
    switch (chain) {
        .failed => |reason| try std.testing.expect(reason == .no_compaction),
        .ok => return error.TestUnexpectedResult,
    }
    const messages = try pc.contextMessages(alloc, entries);
    defer alloc.free(messages);
    const projected = try projection.projectAppendOnlyContext(alloc, messages, entries);
    defer alloc.free(projected);
    try std.testing.expectEqual(@as(usize, 1), projected.len);
}

test "P17 the replayed session carries the segments instead of the summary" {
    const alloc = std.testing.allocator;
    var session = try pi.parseSession(alloc, append_session ++ "\n");
    defer session.deinit();
    // The package's `context` hook reaches the run through the session replay:
    // the model sees the append segments, not the one fallback summary.
    const events = try pi_interop.importEvents(alloc, &session);
    defer pi_interop.freeEvents(alloc, events);
    var prompts: usize = 0;
    var segments: usize = 0;
    var trailing = false;
    for (events) |event| {
        switch (event.data) {
            .prompt => |prompt| {
                prompts += 1;
                if (std.mem.indexOf(u8, prompt.text, "[Blackhole Append Segment 1]") != null) segments += 1;
                if (std.mem.eql(u8, prompt.text, "the trailing note")) trailing = true;
                // The fallback summary is not in the context any more.
                try std.testing.expect(std.mem.indexOf(u8, prompt.text, "the fallback summary") == null);
            },
            else => {},
        }
    }
    try std.testing.expectEqual(@as(usize, 1), segments);
    try std.testing.expect(trailing);
    try std.testing.expect(prompts >= 2);
}

test "P17 the retained tool output projection replaces the output" {
    const alloc = std.testing.allocator;
    var session = try pi.parseSession(alloc, tool_output_session ++ "\n");
    defer session.deinit();
    // `src/core/tool-output-budget.ts:33-34` (`omissionMarker`) and
    // `:159-183` (`applyRetainedToolOutputProjection`).
    const marker = try projection.omissionMarker(alloc, null);
    defer alloc.free(marker);
    const omissions = [_]projection.RetainedProjection.Omission{.{
        .entry_id = "e1",
        .marker = marker,
    }};
    const persisted: projection.RetainedProjection = .{ .omissions = &omissions };
    // The entry that carried the dropped output gets the marker.
    try std.testing.expectEqualStrings(marker, projection.omissionFor(persisted, "e1").?);
    try std.testing.expect(projection.omissionFor(persisted, "e0") == null);
    // The marker that names the recall index.
    const indexed = try projection.omissionMarker(alloc, 7);
    defer alloc.free(indexed);
    try std.testing.expectEqualStrings("[Tool output text omitted from active context; recall #7.]", indexed);
}

const persisted_omissions =
    \\{"retainedToolOutputProjection":{"version":1,"retainedTokens":0,"omittedTokens":22,"pendingCount":1,"omissions":[{"entryId":"e1","marker":"[first]"},{"entryId":"e1","marker":"[recall #2]"},{"entryId":"e2","marker":"[recall #3]"}]}}
;

test "PZZ retention applies persisted tool markers independently of append mode" {
    const alloc = std.testing.allocator;
    const fixture = tool_output_session ++ "\n" ++
        \\{"type":"message","id":"e2","parentId":"e1","timestamp":"2026-11-03T10:02:00.000Z","message":{"role":"bashExecution","command":"echo","output":"omitted bash output","exitCode":0,"cancelled":false}}
        \\{"type":"compaction","id":"c1","parentId":"e2","timestamp":"2026-11-03T10:10:00.000Z","summary":"summary","firstKeptEntryId":"e1","details":
    ++ persisted_omissions ++ "}\n";
    var session = try pi.parseSession(alloc, fixture);
    defer session.deinit();
    const events = try pi_interop.importEvents(alloc, &session);
    defer pi_interop.freeEvents(alloc, events);
    const expected = [_][]const u8{ "[recall #2]", "[recall #3]" };
    var found: usize = 0;
    for (events) |event| switch (event.data) {
        .tool_result => |result| {
            try std.testing.expect(found < expected.len);
            try std.testing.expectEqualStrings(expected[found], result.output);
            found += 1;
        },
        else => {},
    };
    try std.testing.expectEqual(expected.len, found);
}

test "PZZ retention cannot silently restore omitted tool output on allocation failure" {
    const alloc = std.testing.allocator;
    const details = try std.json.parseFromSlice(std.json.Value, alloc, persisted_omissions, .{});
    defer details.deinit();
    var failing = std.testing.FailingAllocator.init(alloc, .{ .fail_index = 0 });
    const result: error{OutOfMemory}!?projection.RetainedProjection = projection.retainedProjectionOf(failing.allocator(), details.value);
    try std.testing.expectError(error.OutOfMemory, result);
}

test "PZZ retention rejects malformed persisted budget metadata" {
    const alloc = std.testing.allocator;
    inline for (.{
        "{}",
        "{\"version\":1,\"omissions\":[]}",
        "{\"version\":1,\"retainedTokens\":-1,\"omittedTokens\":0,\"pendingCount\":0,\"omissions\":[]}",
        "{\"version\":1,\"retainedTokens\":0,\"omittedTokens\":0,\"pendingCount\":0.5,\"omissions\":[]}",
    }) |bad| {
        const parsed = try std.json.parseFromSlice(std.json.Value, alloc, bad, .{});
        defer parsed.deinit();
        try std.testing.expect(!projection.isRetainedProjection(parsed.value));
    }
}
