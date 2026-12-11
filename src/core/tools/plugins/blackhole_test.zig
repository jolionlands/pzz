//! Row P17: the owner's `pi-blackhole` 0.5.3 package, native. The `recall`
//! tool's texts and schema, the ledger it folds, and the paging of a session
//! the way the package pages one.
const std = @import("std");
const plugin = @import("../plugin.zig");
const bh = @import("blackhole.zig");
const pi = @import("../../session/pi_format.zig");

/// A Pi session file the package would read: one header line, then entries.
fn sessionJson(alloc: std.mem.Allocator, comptime body: []const u8) ![]u8 {
    const header = "{\"type\":\"session\",\"version\":3,\"id\":\"s1\",\"timestamp\":\"2026-11-03T09:00:00.000Z\",\"cwd\":\"/work\"}\n";
    return std.mem.concat(alloc, u8, &.{ header, body, "\n" });
}

fn loadSession(alloc: std.mem.Allocator, json: []const u8) !pi.Session {
    return pi.parseSession(alloc, json);
}

fn recallSession(json: []const u8) bh.Session {
    return .{ .bytes = json };
}

const seven_needles =
    \\{"type":"message","id":"e0","parentId":null,"timestamp":"2026-11-03T10:00:00.000Z","message":{"role":"user","content":[{"type":"text","text":"needle one"}]}}
    \\{"type":"message","id":"e1","parentId":null,"timestamp":"2026-11-03T10:01:00.000Z","message":{"role":"assistant","content":[{"type":"text","text":"needle two"}]}}
    \\{"type":"message","id":"e2","parentId":null,"timestamp":"2026-11-03T10:02:00.000Z","message":{"role":"user","content":[{"type":"text","text":"needle three"}]}}
    \\{"type":"message","id":"e3","parentId":null,"timestamp":"2026-11-03T10:03:00.000Z","message":{"role":"assistant","content":[{"type":"text","text":"needle four"}]}}
    \\{"type":"message","id":"e4","parentId":null,"timestamp":"2026-11-03T10:04:00.000Z","message":{"role":"user","content":[{"type":"text","text":"needle five"}]}}
    \\{"type":"message","id":"e5","parentId":null,"timestamp":"2026-11-03T10:05:00.000Z","message":{"role":"assistant","content":[{"type":"text","text":"needle six"}]}}
    \\{"type":"message","id":"e6","parentId":null,"timestamp":"2026-11-03T10:06:00.000Z","message":{"role":"user","content":[{"type":"text","text":"needle seven"}]}}
    \\{"type":"message","id":"e7","parentId":null,"timestamp":"2026-11-03T10:07:00.000Z","message":{"role":"assistant","content":[{"type":"text","text":"nothing to find here"}]}}
;

test "P17 the recall tool carries the package's name, label, description and prompts" {
    // `src/tools/recall.ts:415-416`: `name: "recall"`, `label: "Recall"`.
    try std.testing.expectEqualStrings("recall", bh.recall.name);
    try std.testing.expectEqualStrings("Recall", bh.recall.label);
    // `:417-421`: the description, three concatenated sentences.
    try std.testing.expectEqualStrings(
        "Search session history and earlier lines omitted, file write/edit content by text/regex. " ++
            "Expand entries (#N), drill-down file content (#N:path) or message text (#N:text) with paging, or aggregate touched files (mode:touched). " ++
            "Responses are capped at a character budget; #N:text / #N:path page the full stored payload.",
        bh.recall.description,
    );
    // `:422-423`: the prompt snippet.
    try std.testing.expectEqualStrings(
        "Search session history + file write/edit content by text/regex. #N expand, #N:path / #N:text drill-down with optional :offset:limit or :full, mode:file/touched.",
        bh.recall.prompt_snippet,
    );
    // `:424-427`: the two prompt guidelines.
    try std.testing.expectEqualStrings(
        "Use recall — literal text/regex search across session history and file write/edit content. #N expands an entry; #N:path with optional :offset:limit or :full drills down into file content; #N:text pages a message body; 12-char hex ids recover observation/reflection sources. mode:file for file-content-only, mode:touched for aggregated files-by-path. scope:'all' to search the full session. If no results, try fewer terms or a regex pattern.",
        bh.prompt_guideline_1,
    );
    try std.testing.expectEqualStrings(
        "Use recall — when a drill-down path matches multiple files, options are listed. Narrow with a more specific path substring. Only full-file writes are indexed for text search (edit diffs are not).",
        bh.prompt_guideline_2,
    );
}

test "P17 the recall schema is the package's TypeBox output" {
    // The properties are `src/tools/recall.ts:428-455`, in that order:
    // `query` (:429-434), `expand` (:435-440), `page` (:441-445), `scope`
    // (:446-450), `mode` (:451-455).
    const names = [_][]const u8{ "query", "expand", "page", "scope", "mode" };
    var cursor: usize = 0;
    for (names) |name| {
        var buf: [32]u8 = undefined;
        const needle = try std.fmt.bufPrint(&buf, "\"{s}\":", .{name});
        const found = std.mem.indexOfPos(u8, bh.schema_json, cursor, needle) orelse return error.TestUnexpectedResult;
        cursor = found + name.len;
    }
    // `:429-434`: the query description, verbatim.
    try std.testing.expect(std.mem.indexOf(u8, bh.schema_json, "{\"type\":\"string\",\"description\":\"Text/regex search; #N expands entry; #N:path drills file (#N:file auto-selects); #N:text pages a message body; #N:path:full all lines; #N:path:offset:limit range; 12-char hex for observations. Only full-file writes indexed.\"}") != null);
    // `:435-440`: `Type.Array(Type.Number())`.
    try std.testing.expect(std.mem.indexOf(u8, bh.schema_json, "\"expand\":{\"type\":\"array\",\"items\":{\"type\":\"number\"},\"description\":\"Entry indices to return full untruncated content for. Standalone or with query.\"}") != null);
    // `:441-445`: `Type.Number()` for the page.
    try std.testing.expect(std.mem.indexOf(u8, bh.schema_json, "\"page\":{\"type\":\"number\",\"description\":\"Page number (1-based) for paginated results. Default: 1.\"}") != null);
    // `:446-450` and `:451-455`: the two StringEnums.
    try std.testing.expect(std.mem.indexOf(u8, bh.schema_json, "\"scope\":{\"type\":\"string\",\"enum\":[\"lineage\",\"all\"],\"description\":\"Search scope. lineage = active lineage (default), all = entire session.\"}") != null);
    try std.testing.expect(std.mem.indexOf(u8, bh.schema_json, "\"mode\":{\"type\":\"string\",\"enum\":[\"hybrid\",\"file\",\"touched\"],\"description\":\"What content to search. hybrid (default) = all session content. file = file content only. touched = files-by-path summary with entry indices.\"}") != null);
    // TypeBox closes the object.
    try std.testing.expect(std.mem.endsWith(u8, bh.schema_json, "},\"additionalProperties\":false}"));
}

test "P17 the ledger folds observations, reflections and tombstones the package's way" {
    const alloc = std.testing.allocator;
    const json = try sessionJson(alloc,
        \\{"type":"custom","id":"m1","parentId":null,"timestamp":"2026-11-03T10:10:00.000Z","customType":"om.observations.recorded","data":{"observations":[{"id":"abcdef123456","content":"The needle is in the haystack.","timestamp":"2026-11-03 10:10","relevance":"high","sourceEntryIds":["e0"],"tokenCount":9}],"coversUpToId":"e0"}}
        \\{"type":"custom","id":"m2","parentId":null,"timestamp":"2026-11-03T10:11:00.000Z","customType":"om.reflections.recorded","data":{"reflections":[{"id":"bbccdd123456","content":"Needles live in haystacks.","supportingObservationIds":["abcdef123456"],"tokenCount":6}],"coversUpToId":"e0"}}
        \\{"type":"custom","id":"m3","parentId":null,"timestamp":"2026-11-03T10:12:00.000Z","customType":"om.observations.recorded","data":{"observations":[{"id":"abcdef123456","content":"A duplicate must lose.","timestamp":"2026-11-03 10:12","relevance":"low","sourceEntryIds":["e1"],"tokenCount":5}],"coversUpToId":"e1"}}
        \\{"type":"custom","id":"m4","parentId":null,"timestamp":"2026-11-03T10:13:00.000Z","customType":"om.observations.dropped","data":{"observationIds":["abcdef123456"],"coversUpToId":"e1"}}
        \\
    );
    defer alloc.free(json);
    var session = try loadSession(alloc, json);
    defer session.deinit();
    var folded = try bh.fold(alloc, session.entries.items);
    defer folded.deinit(alloc);
    // `src/om/ledger/fold.ts:96-121`: first valid record wins, drops are tombstones.
    try std.testing.expectEqual(@as(usize, 1), folded.observations.len);
    try std.testing.expectEqualStrings("The needle is in the haystack.", folded.observations[0].content);
    try std.testing.expectEqual(@as(usize, 1), folded.reflections.len);
    try std.testing.expectEqual(@as(usize, 1), folded.dropped_ids.len);
    try std.testing.expectEqual(@as(usize, 0), folded.active().len);
    // `src/om/ledger/render-summary.ts:28-30`: the two line formats.
    const obs_line = try bh.observationLine(alloc, folded.observations[0]);
    defer alloc.free(obs_line);
    try std.testing.expectEqualStrings("[abcdef123456] 2026-11-03 10:10 [high] The needle is in the haystack.", obs_line);
    const refl_line = try bh.reflectionLine(alloc, folded.reflections[0]);
    defer alloc.free(refl_line);
    try std.testing.expectEqualStrings("[bbccdd123456] Needles live in haystacks.", refl_line);
}

test "P17 the compaction summary is the package's own OM block" {
    const alloc = std.testing.allocator;
    const obs = [_]bh.Observation{.{
        .id = "abcdef123456",
        .content = "The needle is in the haystack.",
        .timestamp = "2026-11-03 10:10",
        .relevance = .high,
        .source_entry_ids = &.{"e0"},
        .token_count = 9,
    }};
    const refl = [_]bh.Reflection{.{
        .id = "bbccdd123456",
        .content = "Needles live in haystacks.",
        .supporting_observation_ids = &.{"abcdef123456"},
        .token_count = 6,
    }};
    const text = try bh.renderSummary(alloc, &refl, &obs);
    defer alloc.free(text);
    // `src/om/ledger/render-summary.ts:99-111` (`## Reflections`, `## Observations`)
    // and `:10-23` (the footer, verbatim).
    try std.testing.expectEqualStrings(
        "## Reflections\n[bbccdd123456] Needles live in haystacks.\n\n" ++
            "## Observations\n[abcdef123456] 2026-11-03 10:10 [high] The needle is in the haystack.\n\n" ++
            bh.om_footer_full,
        text,
    );
    // An empty projection still carries the recall footer (`:110-111`).
    const empty = try bh.renderSummary(alloc, &.{}, &.{});
    defer alloc.free(empty);
    try std.testing.expectEqualStrings(bh.om_footer_basic, empty);
}

test "P17 recall finds and pages the session the package's way" {
    const alloc = std.testing.allocator;
    const json = try sessionJson(alloc, seven_needles);
    defer alloc.free(json);
    const s = recallSession(json);
    const page1 = try bh.recallText(alloc, &s, .{ .query = "needle" });
    defer alloc.free(page1);
    try std.testing.expectEqualStrings(
        "Page 1/2 (7 matches) for \"needle\":\n\n" ++
            "#0 [user] needle one\n\n" ++
            "#1 [assistant] needle two\n\n" ++
            "#2 [user] needle three\n\n" ++
            "#3 [assistant] needle four\n\n" ++
            "#4 [user] needle five\n\n" ++
            "--- Use page:2 for more results ---",
        page1,
    );
    // `:242-250`: a page past the end names the range.
    const page9 = try bh.recallText(alloc, &s, .{ .query = "needle", .page = 9 });
    defer alloc.free(page9);
    try std.testing.expectEqualStrings(
        "Page 9 is outside the available range 1-2 (7 matches). Use a page between 1 and 2.",
        page9,
    );
    // `:262-268`: the last page has no footer.
    const page2 = try bh.recallText(alloc, &s, .{ .query = "needle", .page = 2 });
    defer alloc.free(page2);
    try std.testing.expectEqualStrings(
        "Page 2/2 (7 matches) for \"needle\":\n\n" ++
            "#5 [assistant] needle six\n\n" ++
            "#6 [user] needle seven",
        page2,
    );
    // `:236-240`: no match is the package's sentence.
    const none = try bh.recallText(alloc, &s, .{ .query = "zebra" });
    defer alloc.free(none);
    try std.testing.expectEqualStrings("No matches for \"zebra\" in session history.", none);
}

test "P17 the edit drill-down shows the diff the package shows" {
    const alloc = std.testing.allocator;
    const json = try sessionJson(alloc,
        \\{"type":"message","id":"e0","parentId":null,"timestamp":"2026-11-03T10:00:00.000Z","message":{"role":"assistant","content":[{"type":"toolCall","id":"t1","name":"edit","arguments":{"path":"src/app.ts","oldText":"const a = 1;","newText":"const a = 2;"}}]}}
        \\
    );
    defer alloc.free(json);
    const s = recallSession(json);
    // `src/core/drill-down.ts:96-140` (`formatToolCallContent`): an `edit` call
    // drills down into its diff, under the file and the tool.
    const diff = try bh.recallText(alloc, &s, .{ .query = "#0:file" });
    defer alloc.free(diff);
    try std.testing.expectEqualStrings(
        "File: src/app.ts\nTool: edit\n\n--- old ---\nconst a = 1;\n--- new ---\nconst a = 2;",
        diff,
    );
    // The same entry by path (`src/core/drill-down.ts:365-397`).
    const by_path = try bh.recallText(alloc, &s, .{ .query = "#0:app.ts" });
    defer alloc.free(by_path);
    try std.testing.expectEqualStrings(
        "File: src/app.ts\nTool: edit\n\n--- old ---\nconst a = 1;\n--- new ---\nconst a = 2;",
        by_path,
    );
}

test "P17 an edits array drills down into one block per edit" {
    const alloc = std.testing.allocator;
    const json = try sessionJson(alloc,
        \\{"type":"message","id":"e0","parentId":null,"timestamp":"2026-11-03T10:00:00.000Z","message":{"role":"assistant","content":[{"type":"toolCall","id":"t1","name":"edit","arguments":{"path":"src/app.ts","edits":[{"oldText":"one","newText":"two"},{"oldText":"three","newText":"four"}]}}]}}
        \\
    );
    defer alloc.free(json);
    const s = recallSession(json);
    // `src/core/drill-down.ts:104-110`: `--- edit N ---` / `--- becomes ---`.
    const diff = try bh.recallText(alloc, &s, .{ .query = "#0:file" });
    defer alloc.free(diff);
    try std.testing.expectEqualStrings(
        "File: src/app.ts\nTool: edit\n\n" ++
            "--- edit 1 ---\none\n--- becomes ---\ntwo\n\n" ++
            "--- edit 2 ---\nthree\n--- becomes ---\nfour",
        diff,
    );
}

test "P17 a write drill-down keeps the package's file, tool and body lines" {
    const alloc = std.testing.allocator;
    const json = try sessionJson(alloc,
        \\{"type":"message","id":"e0","parentId":null,"timestamp":"2026-11-03T10:00:00.000Z","message":{"role":"assistant","content":[{"type":"toolCall","id":"t1","name":"write","arguments":{"path":"src/app.ts","content":"hello\nworld"}}]}}
        \\
    );
    defer alloc.free(json);
    const s = recallSession(json);
    // `src/core/drill-down.ts:87-95` and `:135-140`: the header is the file,
    // then the tool, then the body.
    const body = try bh.recallText(alloc, &s, .{ .query = "#0:file" });
    defer alloc.free(body);
    try std.testing.expectEqualStrings("File: src/app.ts\nTool: write\n\nhello\nworld", body);
    // `:118-134`: the full form is the same body without the preview marker.
    const full = try bh.recallText(alloc, &s, .{ .query = "#0:file:full" });
    defer alloc.free(full);
    try std.testing.expectEqualStrings("File: src/app.ts\nTool: write\n\nhello\nworld", full);
}

test "P17 a search term with an operator is a pattern" {
    const alloc = std.testing.allocator;
    const json = try sessionJson(alloc,
        \\{"type":"message","id":"e0","parentId":null,"timestamp":"2026-11-03T10:00:00.000Z","message":{"role":"user","content":[{"type":"text","text":"please fix the login page"}]}}
        \\{"type":"message","id":"e1","parentId":null,"timestamp":"2026-11-03T10:01:00.000Z","message":{"role":"assistant","content":[{"type":"text","text":"the auth flow needs work"}]}}
        \\
    );
    defer alloc.free(json);
    const s = recallSession(json);
    // `src/core/search-entries.ts:98-99`: a term with an operator is a
    // pattern, so `login|auth` matches either side.
    const hits = try bh.recallText(alloc, &s, .{ .query = "login|auth" });
    defer alloc.free(hits);
    try std.testing.expectEqualStrings(
        "2 matches for \"login|auth\":\n\n" ++
            "#0 [user] please fix the login page\n\n" ++
            "#1 [assistant] the auth flow needs work",
        hits,
    );
}

test "P17 a plain term matches literally, dot and all" {
    const alloc = std.testing.allocator;
    const json = try sessionJson(alloc,
        \\{"type":"message","id":"e0","parentId":null,"timestamp":"2026-11-03T10:00:00.000Z","message":{"role":"user","content":[{"type":"text","text":"the observerXts file"}]}}
        \\
    );
    defer alloc.free(json);
    const s = recallSession(json);
    // `src/core/search-entries.ts:76-99`: a dot is not an operator, so
    // `observer.ts` is the literal text and never matches `observerXts`.
    const none = try bh.recallText(alloc, &s, .{ .query = "observer.ts" });
    defer alloc.free(none);
    try std.testing.expectEqualStrings("No matches for \"observer.ts\" in session history.", none);
}

test "P17 a pattern that does not compile falls back to the literal" {
    const alloc = std.testing.allocator;
    const json = try sessionJson(alloc,
        \\{"type":"message","id":"e0","parentId":null,"timestamp":"2026-11-03T10:00:00.000Z","message":{"role":"user","content":[{"type":"text","text":"call a(b) now"}]}}
        \\
    );
    defer alloc.free(json);
    const s = recallSession(json);
    // `src/core/search-entries.ts:67-72` (`safeRegex`): `a(` does not
    // compile, so the term is the literal text `a(`.
    const hits = try bh.recallText(alloc, &s, .{ .query = "a(" });
    defer alloc.free(hits);
    try std.testing.expectEqualStrings(
        "1 matches for \"a(\":\n\n#0 [user] call a(b) now",
        hits,
    );
}

test "P17 a search snippet is the lines around the match" {
    const alloc = std.testing.allocator;
    const json = try sessionJson(alloc,
        \\{"type":"message","id":"e0","parentId":null,"timestamp":"2026-11-03T10:00:00.000Z","message":{"role":"user","content":[{"type":"text","text":"zero\none\ntwo\nneedle here\nfour\nfive"}]}}
        \\
    );
    defer alloc.free(json);
    const s = recallSession(json);
    // `src/core/search-entries.ts:...` (`lineSnippet`): two lines of
    // context on each side, and the package's markers.
    const hits = try bh.recallText(alloc, &s, .{ .query = "needle" });
    defer alloc.free(hits);
    try std.testing.expectEqualStrings(
        "1 matches for \"needle\":\n\n" ++
            "#0 [user] ...(1 lines above)\none\ntwo\nneedle here\nfour\nfive",
        hits,
    );
}

test "P17 a search hit names the files whose content matched" {
    const alloc = std.testing.allocator;
    const json = try sessionJson(alloc,
        \\{"type":"message","id":"e0","parentId":null,"timestamp":"2026-11-03T10:02:00.000Z","message":{"role":"assistant","content":[{"type":"text","text":"writing the file"},{"type":"toolCall","id":"t1","name":"write","arguments":{"path":"src/observer.ts","content":"export const observer = 1;\nconst other = 2;"}}]}}
        \\
    );
    defer alloc.free(json);
    const s = recallSession(json);
    // `src/core/format-recall.ts:39-51` (`formatFileMatch`): the tool, the
    // path, the number of matching lines and the way to the file.
    const hits = try bh.recallText(alloc, &s, .{ .query = "observer" });
    defer alloc.free(hits);
    try std.testing.expectEqualStrings(
        "1 matches for \"observer\":\n\n" ++
            "#0 [assistant]\n" ++
            "  writing the file\nsrc/observer.ts\nexport const observer = 1;\nconst other = 2;\n" ++
            "  [write] src/observer.ts — 1 match    use #0:src/observer.ts\n" ++
            "    | export const observer = 1;",
        hits,
    );
}

test "P17 recall resolves a memory id to its observation and its sources" {
    const alloc = std.testing.allocator;
    const json = try sessionJson(alloc, seven_needles ++ "\n" ++
        \\{"type":"custom","id":"m1","parentId":null,"timestamp":"2026-11-03T10:10:00.000Z","customType":"om.observations.recorded","data":{"observations":[{"id":"abcdef123456","content":"The needle is in the haystack.","timestamp":"2026-11-03 10:10","relevance":"high","sourceEntryIds":["e0"],"tokenCount":9}],"coversUpToId":"e0"}}
        \\
    );
    defer alloc.free(json);
    const s = recallSession(json);
    // `src/tools/recall.ts:317-322` (bad id), `:323-332` (not found).
    const bad = try bh.recallText(alloc, &s, .{ .query = "ABCDEF123456" });
    defer alloc.free(bad);
    try std.testing.expectEqualStrings("Memory id must be 12 lowercase hex characters. Received: ABCDEF123456", bad);
    const missing = try bh.recallText(alloc, &s, .{ .query = "000000000000" });
    defer alloc.free(missing);
    try std.testing.expectEqualStrings("No observation or reflection with id 000000000000 was found on the current branch.", missing);
    // `:334-372`: the observation block, then the `Sources:` block with the
    // `(at index #N)` annotation (`src/om/reverse-recall.ts:142-154`) and the
    // recall rendering of the source entry (`src/om/serialize.ts:238-247`).
    const found = try bh.recallText(alloc, &s, .{ .query = "abcdef123456" });
    defer alloc.free(found);
    try std.testing.expectEqualStrings(
        "[abcdef123456] 2026-11-03 10:10 [high] The needle is in the haystack.\n\n" ++
            "Sources:\n\n(at index #0)\n\n[User @ 2026-11-03 10:00]: needle one",
        found,
    );
}

test "P17 the response budget drops trailing entries and names the omission" {
    const alloc = std.testing.allocator;
    // `src/core/recall-budget.ts:110-118`: trailing entries go first, then the
    // capping note names how many are gone and how to continue.
    var cap = try bh.capBlocks(alloc, "Header:", &.{ "aaaaaaaaaa", "bbbbbbbbbb", "cccccccccc" }, &.{}, 30, "Use page:2 for more results");
    defer cap.deinit(alloc);
    try std.testing.expect(cap.capped);
    // 7 + 10 + 12 = 29 ≤ 30, the third block would reach 41.
    try std.testing.expectEqual(@as(usize, 1), cap.omitted_entries);
    try std.testing.expectEqualStrings(
        "Header:\n\naaaaaaaaaa\n\nbbbbbbbbbb\n\n--- recall response capped at 30 characters; 1 of 3 entries omitted. Use page:2 for more results ---",
        cap.text,
    );
}

test "P17 the recall tool registers in the plugin table only for the package" {
    const index = plugin.indexOf("recall") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("pi-blackhole", bh.package_name);
    try std.testing.expect(plugin.matchesPackageTool(plugin.table[index], "pi-blackhole"));
    // `src/tools/recall.ts:414`: `pi.registerTool` — an extension tool, so plan
    // mode keeps it and it opens no connection.
    try std.testing.expect(!plugin.table[index].network);
}

test "PZZ recall distinguishes storage and parse failures without disclosing content" {
    const alloc = std.testing.allocator;
    const Fixture = struct {
        failure: anyerror,
        fn fail(ctx: ?*const anyopaque, _: std.mem.Allocator) anyerror!?[]u8 {
            const self: *const @This() = @ptrCast(@alignCast(ctx.?));
            return self.failure;
        }
    };
    const cases = [_]struct { anyerror, []const u8 }{
        .{ error.StorageDisabled, "disabled" },
        .{ error.FileNotFound, "missing" },
        .{ error.AccessDenied, "denied" },
        .{ error.StreamTooLong, "size limit" },
        .{ error.InputOutput, "Check storage" },
    };
    for (cases) |c| {
        const source = Fixture{ .failure = c[0] };
        const s = bh.Session{ .cwd = "/private", .loader = .{ .context = &source, .load_fn = Fixture.fail } };
        const text = try bh.recallText(alloc, &s, .{});
        defer alloc.free(text);
        try std.testing.expect(std.mem.indexOf(u8, text, c[1]) != null);
        try std.testing.expect(std.mem.indexOf(u8, text, "/private") == null);
    }
    const corrupt = recallSession("secret content\n");
    const invalid = try bh.recallText(alloc, &corrupt, .{});
    defer alloc.free(invalid);
    try std.testing.expect(std.mem.indexOf(u8, invalid, "invalid") != null);
    try std.testing.expect(std.mem.indexOf(u8, invalid, "secret") == null);
    const oom = Fixture{ .failure = error.OutOfMemory };
    const s = bh.Session{ .loader = .{ .context = &oom, .load_fn = Fixture.fail } };
    try std.testing.expectError(error.OutOfMemory, bh.recallText(alloc, &s, .{}));
    const bytes = try sessionJson(alloc, seven_needles);
    defer alloc.free(bytes);
    const valid = recallSession(bytes);
    const found = try bh.recallText(alloc, &valid, .{ .query = "needle" });
    defer alloc.free(found);
    try std.testing.expect(std.mem.indexOf(u8, found, "needle") != null);
}
