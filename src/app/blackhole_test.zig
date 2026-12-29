//! Row P17: the owner's `pi-blackhole` 0.5.3 package, native — the four
//! commands, the compaction/session hooks, the pending buffers and the worker
//! model policy.
const std = @import("std");
const iog = @import("iog");
const bh = @import("blackhole.zig");
const pi = @import("../core/session/pi_format.zig");
const recall = @import("../core/tools/plugins/blackhole.zig");

// The P17 test modules that `src/tests.zig` does not import by name: this file
// is the lane's one registered entry point, so a module added to the lane is
// compiled and run from here.
comptime {
    // P17-D: the export ranking, replayed against the package's own TypeScript.
    _ = @import("../core/tools/plugins/blackhole_export_test.zig");
    // P17-D: the export corpus, replayed against the package's corpus builder.
    _ = @import("blackhole_corpus_test.zig");
    // P17-D: the settings model, replayed against the package's ConfigManager.
    _ = @import("blackhole_settings_test.zig");
    // P17-D: the changelog viewer and the frame of the pi-blackhole overlays.
    _ = @import("../modes/tui/blackhole_changelog_test.zig");
    // P17-D: the settings flow of the package, key by key.
    _ = @import("../modes/tui/blackhole_settings_ui_test.zig");
    // P17 loop: RED regression tests for observer/reflector/dropper (fake model).
    _ = @import("../test/p17_loop_test.zig");
    // P17 final review: worker thinking level and status token sums.
    _ = @import("../test/p17_review_final_test.zig");
    // P17 final review lesser findings (REDs).
    _ = @import("../test/p17_review_lesser_test.zig");
    // P17 final review lesser findings, part 2 (REDs).
    _ = @import("../test/p17_review_lesser2_test.zig");
}

const session_header = "{\"type\":\"session\",\"version\":3,\"id\":\"s1\",\"timestamp\":\"2026-11-03T09:00:00.000Z\",\"cwd\":\"/work\"}\n";

fn sessionJson(alloc: std.mem.Allocator, body: []const u8) ![]u8 {
    return std.mem.concat(alloc, u8, &.{ session_header, body, "\n" });
}

/// A session with two user turns, two assistant turns and one recorded
/// observation, all in the package's own shapes.
const turns_and_ledger =
    \\{"type":"message","id":"e0","parentId":null,"timestamp":"2026-11-03T10:00:00.000Z","message":{"role":"user","content":[{"type":"text","text":"please port the blackhole recall tool"}]}}
    \\{"type":"message","id":"e1","parentId":null,"timestamp":"2026-11-03T10:01:00.000Z","message":{"role":"assistant","content":[{"type":"text","text":"reading the package"}]}}
    \\{"type":"message","id":"e2","parentId":null,"timestamp":"2026-11-03T10:02:00.000Z","message":{"role":"user","content":[{"type":"text","text":"now write the ledger"}]}}
    \\{"type":"message","id":"e3","parentId":null,"timestamp":"2026-11-03T10:03:00.000Z","message":{"role":"assistant","content":[{"type":"text","text":"ledger written"}]}}
    \\{"type":"custom","id":"m1","parentId":null,"timestamp":"2026-11-03T10:10:00.000Z","customType":"om.observations.recorded","data":{"observations":[{"id":"abcdef123456","content":"The ledger lives in session custom entries.","timestamp":"2026-11-03 10:10","relevance":"high","sourceEntryIds":["e0"],"tokenCount":9}],"coversUpToId":"e0"}}
    \\{"type":"custom","id":"m2","parentId":null,"timestamp":"2026-11-03T10:11:00.000Z","customType":"om.reflections.recorded","data":{"reflections":[{"id":"bbccdd123456","content":"Ledgers fold first-valid-wins.","supportingObservationIds":["abcdef123456"],"tokenCount":6}],"coversUpToId":"e0"}}
    \\{"type":"custom","id":"m3","parentId":null,"timestamp":"2026-11-03T10:12:00.000Z","customType":"om.observations.dropped","data":{"observationIds":["abcdef123456"],"coversUpToId":"e1"}}
;

const seven_needles =
    \\{"type":"message","id":"e0","parentId":null,"timestamp":"2026-11-03T10:00:00.000Z","message":{"role":"user","content":[{"type":"text","text":"needle one"}]}}
    \\{"type":"message","id":"e1","parentId":null,"timestamp":"2026-11-03T10:01:00.000Z","message":{"role":"assistant","content":[{"type":"text","text":"needle two"}]}}
    \\{"type":"message","id":"e2","parentId":null,"timestamp":"2026-11-03T10:02:00.000Z","message":{"role":"user","content":[{"type":"text","text":"needle three"}]}}
    \\{"type":"message","id":"e3","parentId":null,"timestamp":"2026-11-03T10:03:00.000Z","message":{"role":"assistant","content":[{"type":"text","text":"needle four"}]}}
    \\{"type":"message","id":"e4","parentId":null,"timestamp":"2026-11-03T10:04:00.000Z","message":{"role":"user","content":[{"type":"text","text":"needle five"}]}}
    \\{"type":"message","id":"e5","parentId":null,"timestamp":"2026-11-03T10:05:00.000Z","message":{"role":"assistant","content":[{"type":"text","text":"needle six"}]}}
    \\{"type":"message","id":"e6","parentId":null,"timestamp":"2026-11-03T10:06:00.000Z","message":{"role":"user","content":[{"type":"text","text":"needle seven"}]}}
;

test "P17 the four commands carry the package's names and descriptions" {
    // `index.ts:61-64`: the registration order is `blackhole`, `blackhole-memory`,
    // `blackhole-recall`, `blackhole-export`.
    try std.testing.expectEqualStrings("blackhole", bh.command.blackhole);
    try std.testing.expectEqualStrings("blackhole-memory", bh.command.memory);
    try std.testing.expectEqualStrings("blackhole-recall", bh.command.recall);
    try std.testing.expectEqualStrings("blackhole-export", bh.command.export_cmd);
    // `src/commands/pi-vcc.ts:29-32`.
    try std.testing.expectEqualStrings(
        "Manual compact with structural summary. Subcommands: [settings] config overlay, " ++
            "[changelog] display changelog, [cleanup] remove orphaned files, [om-off]/[om-on] disable/enable observational memory.",
        bh.description(.blackhole),
    );
    // `src/commands/memory.ts:116-118`.
    try std.testing.expectEqualStrings(
        "Show memory pipeline status & token counters. /blackhole-memory [view] visible observations & reflections, [full] complete recorded memory (copies to clipboard).",
        bh.description(.memory),
    );
    // `src/commands/vcc-recall.ts:51-52`.
    try std.testing.expectEqualStrings(
        "Search session history. Defaults to active lineage. Usage: /blackhole-recall <query> [page:N] [scope:all] [mode:file|touched]",
        bh.description(.recall),
    );
    // `src/commands/blackhole-export.ts:19-20`.
    try std.testing.expectEqualStrings(
        "Export distilled project memory (observations/reflections from past sessions) to markdown. Usage: /blackhole-export [out:<path>]. If no out: is provided, writes to the project local cwd.",
        bh.description(.export_md),
    );
    try std.testing.expect(bh.parseCommand("blackhole") == .blackhole);
    try std.testing.expect(bh.parseCommand("blackhole-memory") == .memory);
    try std.testing.expect(bh.parseCommand("blackhole-recall") == .recall);
    try std.testing.expect(bh.parseCommand("blackhole-export") == .export_md);
    try std.testing.expect(bh.parseCommand("blackhole-exportt") == null);
    // The package's `om-off`/`om-on` notices (`src/commands/pi-vcc.ts:92-96`, `:112-116`).
    try std.testing.expectEqualStrings("Observational memory disabled. Use /blackhole om-on to re-enable.", bh.om_off_text);
    try std.testing.expectEqualStrings("Observational memory enabled.", bh.om_on_text);
    // The 0.5.2 migration notice (`src/hooks/before-compact.ts:48`).
    try std.testing.expectEqualStrings("blackhole: Use `/blackhole configure` to save your updated configuration.", bh.migration_notice);
}

test "P17 the config file is the package's path with the package's defaults" {
    const alloc = std.testing.allocator;
    // `src/core/unified-config.ts:34-50`: `<agent dir>/pi-blackhole/pi-blackhole-config.json`.
    // The package joins the parts with node's `path.join`, so the host's own
    // separator is the one in the path: backslashes on Windows.
    const path = try bh.configPathAlloc(alloc, "/agent");
    defer alloc.free(path);
    const expected_config = try std.fs.path.join(alloc, &.{ "/agent", "pi-blackhole", "pi-blackhole-config.json" });
    defer alloc.free(expected_config);
    try std.testing.expectEqualStrings(expected_config, path);
    // `src/om/pending.ts:87-99`: `<agent dir>/pi-blackhole/<sessionId>-pending.json`.
    const pending_path = try bh.pendingPathAlloc(alloc, "/agent", "s1");
    defer alloc.free(pending_path);
    const expected_pending = try std.fs.path.join(alloc, &.{ "/agent", "pi-blackhole", "s1-pending.json" });
    defer alloc.free(expected_pending);
    try std.testing.expectEqualStrings(expected_pending, pending_path);
    const stale = try bh.stalePendingPathAlloc(alloc, "/agent", "s1");
    defer alloc.free(stale);
    const expected_stale = try std.fs.path.join(alloc, &.{ "/agent", "pi-blackhole", "s1-pending.stale.json" });
    defer alloc.free(expected_stale);
    try std.testing.expectEqualStrings(expected_stale, stale);
    // `DEFAULTS` (`src/core/unified-config.ts:257-306`).
    const cfg: bh.Config = .{};
    try std.testing.expectEqual(@as(usize, 48_000), cfg.recall_response_max_chars);
    try std.testing.expectEqual(@as(u64, 20_000), cfg.observations_pool_max_tokens);
    try std.testing.expectEqual(@as(u64, 8_000), cfg.reflections_pool_max_tokens);
    try std.testing.expectEqual(@as(u64, 15_000), cfg.observe_after_tokens);
    try std.testing.expectEqual(@as(u64, 25_000), cfg.reflect_after_tokens);
    try std.testing.expectEqual(@as(u32, 16), cfg.agent_max_turns);
    try std.testing.expect(cfg.session_fallback);
    try std.testing.expect(cfg.memory);
    try std.testing.expect(!cfg.debug_log);
    // A file overriding two values, and a worker model slot.
    var file_cfg = try bh.parseConfig(alloc, "{\"recallResponseMaxChars\":9000,\"memory\":false,\"observerModel\":{\"provider\":\"stub\",\"id\":\"stub-1\"}}");
    defer file_cfg.deinit();
    try std.testing.expectEqual(@as(usize, 9000), file_cfg.cfg.recall_response_max_chars);
    try std.testing.expect(!file_cfg.cfg.memory);
    try std.testing.expectEqualStrings("stub", file_cfg.cfg.observer_model.?.provider);
    try std.testing.expectEqualStrings("stub-1", file_cfg.cfg.observer_model.?.id);
}

test "P17 the pending buffers are the package's per-session files" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const agent = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(agent);

    // `savePendingObservation` (`src/om/pending.ts:281-296`).
    const data = "{\"observations\":[{\"id\":\"abcdef123456\"}],\"coversUpToId\":\"e0\"}";
    try bh.writePendingObservation(alloc, agent, "s1", "e0", data);
    {
        const pending = (try bh.readPending(alloc, agent, "s1")) orelse return error.TestUnexpectedResult;
        defer pending.deinit(alloc);
        try std.testing.expect(pending.has_observation);
        try std.testing.expect(!pending.has_reflection);
        try std.testing.expect(!pending.isEmpty());
        // The package writes `{observation, observationBatches}` with the data
        // under `data` (`src/om/pending.ts:38-44`, `:288-290`).
        try std.testing.expect(std.mem.indexOf(u8, pending.raw, "\"observation\":{\"coversUpToId\":\"e0\",\"data\":{") != null);
        try std.testing.expect(std.mem.indexOf(u8, pending.raw, "\"observationBatches\":[{") != null);
    }
    // A second run appends another batch (`:291-293`).
    try bh.writePendingObservation(alloc, agent, "s1", "e1", data);
    {
        const pending = (try bh.readPending(alloc, agent, "s1")) orelse return error.TestUnexpectedResult;
        defer pending.deinit(alloc);
        const hits = std.mem.count(u8, pending.raw, "\"coversUpToId\":\"e1\"");
        try std.testing.expectEqual(@as(usize, 2), hits);
    }
    // `listPendingSessions` (`:340-368`) sees the session.
    const sessions = try bh.listPendingSessions(alloc, agent);
    defer {
        for (sessions) |session| alloc.free(session);
        alloc.free(sessions);
    }
    try std.testing.expectEqual(@as(usize, 1), sessions.len);
    try std.testing.expectEqualStrings("s1", sessions[0]);
    // `clearPendingState` (`:272-279`) removes the file and its stale backup.
    try bh.clearPending(alloc, agent, "s1");
    try std.testing.expect((try bh.readPending(alloc, agent, "s1")) == null);
}

test "P17 a compaction writes the ledger in the package's format" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const json = try sessionJson(alloc, turns_and_ledger);
    defer alloc.free(json);
    try iog.writeFile(tmp.dir, "s1.jsonl", json);

    var cfg: bh.Config = .{};
    // `session_before_compact` (`src/hooks/before-compact.ts:300-760`): the
    // package owns the summary, keeps the last live user message, and puts its
    // ledger snapshot in `details["om.folded"]`.
    const stats_text = (try bh.compactSession(alloc, tmp.dir, "s1", 1_760_000_000_000, &cfg, null)) orelse return error.TestUnexpectedResult;
    defer alloc.free(stats_text);
    // `formatCompactionStats` (`src/hooks/before-compact.ts:88-101`).
    try std.testing.expectEqualStrings("blackhole: 2 source entries processed; tail kept 1/2 user turns (~8 tok).", stats_text);

    var session = try pi.readSessionFile(alloc, tmp.dir, "s1.jsonl");
    defer session.deinit();
    var compaction: ?*const pi.Entry = null;
    var kept_ledger = false;
    for (session.entries.items) |*entry| {
        if (entry.kind == .compaction) compaction = entry;
        if (std.mem.eql(u8, entry.customType() orelse "", recall.om_observations_recorded)) kept_ledger = true;
    }
    // The branch keeps the ledger entries Pi/pz wrote: the summary is an
    // addition, never a replacement (`src/om/ledger/fold.ts:65-140`).
    try std.testing.expect(kept_ledger);
    const entry = compaction orelse return error.TestUnexpectedResult;
    // `buildOwnCut`'s minimal cut keeps the last live user message
    // (`src/hooks/before-compact.ts:180-283`).
    try std.testing.expectEqualStrings("e2", entry.compactionFirstKeptEntryId().?);
    const summary = entry.compactionSummary().?;
    // The package's summary is the recall note, then the deterministic
    // sections, then the OM block (`src/core/format.ts:57-60`,
    // `src/core/summarize.ts:300-360`, `src/om/ledger/render-summary.ts:99-111`).
    try std.testing.expect(std.mem.startsWith(u8, summary, bh.recall_note));
    try std.testing.expect(std.mem.indexOf(u8, summary, "[Session Goal]\n- please port the blackhole recall tool") != null);
    try std.testing.expect(std.mem.indexOf(u8, summary, "## Reflections\n[bbccdd123456] Ledgers fold first-valid-wins.") != null);
    try std.testing.expect(std.mem.indexOf(u8, summary, recall.om_footer_full) != null);
    // `details["om.folded"]` is the `MemoryDetails` snapshot
    // (`src/om/ledger/types.ts:64-70`, `src/hooks/before-compact.ts:755`).
    const details = (entry.field("details") orelse return error.TestUnexpectedResult).object;
    const snapshot = (details.get("om.folded") orelse return error.TestUnexpectedResult).object;
    try std.testing.expectEqualStrings("om.folded", snapshot.get("type").?.string);
    try std.testing.expectEqualStrings("blackhole", details.get("compactor").?.string);
    // The snapshot folds the tombstones and the reflections: the only recorded
    // observation is dropped (`src/om/ledger/projection.ts:238-300`).
    try std.testing.expectEqual(@as(usize, 0), snapshot.get("observations").?.array.items.len);
    try std.testing.expectEqual(@as(usize, 1), snapshot.get("reflections").?.array.items.len);
    try std.testing.expectEqualStrings("bbccdd123456", snapshot.get("reflections").?.array.items[0].object.get("id").?.string);
}

test "P17 /blackhole-memory renders the package's status, view and full blocks" {
    const alloc = std.testing.allocator;
    const json = try sessionJson(alloc, turns_and_ledger);
    defer alloc.free(json);
    // A clipboard that refuses the text: the block still renders, and the
    // notice is the package's failure line (`src/commands/memory.ts:132`).
    const Refuse = struct {
        fn copy(context: ?*const anyopaque, allocator: std.mem.Allocator, text: []const u8) bool {
            _ = context;
            _ = allocator;
            _ = text;
            return false;
        }
    };
    const env: bh.Env = .{
        .alloc = alloc,
        .session_bytes = json,
        .clipboard = .{ .copy_fn = Refuse.copy },
    };
    const status = try bh.run(env, "blackhole-memory", "");
    defer alloc.free(status);
    // `src/commands/memory.ts:205-245`: the memory counters and the pipeline,
    // with the transcript accumulated since the last run (the p17 head's
    // status progress) and grouped numbers.
    try std.testing.expect(std.mem.startsWith(u8, status, "── Memory ──\nObservations: 1 recorded / 1 dropped / 0 visible\nReflections:  1 recorded / 1 visible\n\n── Pipeline ──\n"));
    try std.testing.expect(std.mem.indexOf(u8, status, "Observer:       ~14 tokens (triggers at 15,000)") != null);
    try std.testing.expect(std.mem.indexOf(u8, status, "Reflector:      ~14 tokens (triggers at 25,000)") != null);
    try std.testing.expect(std.mem.indexOf(u8, status, "Compaction:     ~24 tokens (triggers at 102,800 · 80% of 128,000-token window (preset: default))") != null);
    try std.testing.expect(std.mem.indexOf(u8, status, "Obs pool:       ~0 / 20,000 tokens (0%)") != null);
    // `view` / `full` (`:132-166`), with the package's clipboard line.
    const view = try bh.run(env, "blackhole-memory", "view");
    defer alloc.free(view);
    try std.testing.expectEqualStrings(
        "── Reflections ──\n[bbccdd123456] Ledgers fold first-valid-wins.\n\n── Observations ──\nNo visible observations.\n\nFailed to copy to clipboard.",
        view,
    );
    const full = try bh.run(env, "blackhole-memory", "full");
    defer alloc.free(full);
    try std.testing.expect(std.mem.indexOf(u8, full, "── Observations ──\n[abcdef123456] 2026-11-03 10:10 [high] The ledger lives in session custom entries.") != null);
    // The usage line (`:153-157`).
    const usage = try bh.run(env, "blackhole-memory", "bogus");
    defer alloc.free(usage);
    try std.testing.expectEqualStrings("Usage: /blackhole-memory [status|view|full]", usage);
}

test "P17 /blackhole-memory copies the block to the clipboard" {
    const alloc = std.testing.allocator;
    const json = try sessionJson(alloc, turns_and_ledger);
    defer alloc.free(json);
    // The clipboard a test hands the command: it records what was copied and
    // answers with the result the test wants.
    const Recorder = struct {
        text: ?[]u8 = null,
        ok: bool = true,

        fn copy(context: ?*const anyopaque, allocator: std.mem.Allocator, text: []const u8) bool {
            const self: *@This() = @ptrCast(@alignCast(@constCast(context.?)));
            if (self.text) |old| allocator.free(old);
            self.text = allocator.dupe(u8, text) catch return false;
            return self.ok;
        }
    };
    var recorder: Recorder = .{};
    const env: bh.Env = .{
        .alloc = alloc,
        .session_bytes = json,
        .clipboard = .{ .context = &recorder, .copy_fn = Recorder.copy },
    };
    // `src/commands/memory.ts:128-134`: the block is copied and the notice
    // says so.
    const view = try bh.run(env, "blackhole-memory", "view");
    defer alloc.free(view);
    try std.testing.expect(std.mem.endsWith(u8, view, "\n\nCopied to clipboard."));
    // The copied text is the block itself, without the notice.
    try std.testing.expect(recorder.text != null);
    defer alloc.free(recorder.text.?);
    try std.testing.expectEqualStrings(
        "── Reflections ──\n[bbccdd123456] Ledgers fold first-valid-wins.\n\n── Observations ──\nNo visible observations.",
        recorder.text.?,
    );
    const full = try bh.run(env, "blackhole-memory", "full");
    defer alloc.free(full);
    try std.testing.expect(std.mem.endsWith(u8, full, "\n\nCopied to clipboard."));
    try std.testing.expect(std.mem.indexOf(u8, recorder.text.?, "── Observations ──\n[abcdef123456] 2026-11-03 10:10 [high] The ledger lives in session custom entries.") != null);
    // A clipboard that refuses the text keeps the package's other notice.
    recorder.ok = false;
    const refused = try bh.run(env, "blackhole-memory", "view");
    defer alloc.free(refused);
    try std.testing.expect(std.mem.endsWith(u8, refused, "\n\nFailed to copy to clipboard."));
    // `src/om/clipboard.ts:14-16`: the Windows helper is `clip`.
    try std.testing.expectEqualStrings("clip", bh.clipboardCommands(.windows)[0].command);
    try std.testing.expectEqualStrings("pbcopy", bh.clipboardCommands(.macos)[0].command);
    try std.testing.expectEqualStrings("wl-copy", bh.clipboardCommands(.other)[0].command);
    try std.testing.expectEqualStrings("termux-clipboard-set", bh.clipboardCommands(.other)[3].command);
}

test "P17 /blackhole-recall searches the session and pages five at a time" {
    const alloc = std.testing.allocator;
    const json = try sessionJson(alloc, seven_needles);
    defer alloc.free(json);
    const env: bh.Env = .{ .alloc = alloc, .cwd = "/work", .session_bytes = json };
    const page1 = try bh.run(env, "blackhole-recall", "needle");
    defer alloc.free(page1);
    // `src/commands/vcc-recall.ts:157-175`: the page header, the five blocks,
    // and the package's own footer for the next page.
    try std.testing.expectEqualStrings(
        "Page 1/2 (7 total matches) for \"needle\":\n\n" ++
            "#0 [user] needle one\n\n" ++
            "#1 [assistant] needle two\n\n" ++
            "#2 [user] needle three\n\n" ++
            "#3 [assistant] needle four\n\n" ++
            "#4 [user] needle five\n\n" ++
            "--- /blackhole-recall needle page:2 ---",
        page1,
    );
    const page2 = try bh.run(env, "blackhole-recall", "needle page:2");
    defer alloc.free(page2);
    try std.testing.expect(std.mem.indexOf(u8, page2, "Page 2/2 (7 total matches) for \"needle\":") != null);
    try std.testing.expect(std.mem.endsWith(u8, page2, "#6 [user] needle seven"));
    // A page past the range says where the range ends (`:128-146`).
    const page9 = try bh.run(env, "blackhole-recall", "needle page:9");
    defer alloc.free(page9);
    try std.testing.expectEqualStrings(
        "Page 9 is outside the available range 1-2 (7 matches). Use /blackhole-recall needle page:N with N between 1 and 2, or refine your query.",
        page9,
    );
}

test "IO-29 cleanup cannot classify a busy session as an orphan" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try iog.makePath(tmp.dir, "sessions/project");
    try iog.makePath(tmp.dir, "pi-blackhole");
    try iog.writeFile(tmp.dir, "pi-blackhole/s1-pending.json", "{}");
    try iog.writeFile(tmp.dir, "pi-blackhole/gone-pending.json", "{}");
    const session = "sessions/project/timestamp_s1.jsonl";
    try iog.writeFile(tmp.dir, session, "partial");
    const marker = "sessions/project/timestamp_s1.jsonl.lock";
    const env: bh.Env = .{ .alloc = a, .agent_dir = try iog.realpathAlloc(a, tmp.dir, ".") };
    {
        const writer = try tmp.dir.openFile(iog.get(), session, .{ .mode = .read_write });
        defer writer.close(iog.get());
        try writer.lock(iog.get(), .exclusive);
        try std.testing.expectError(error.SessionBusy, bh.run(env, "blackhole", "cleanup"));
    }
    try iog.writeFile(tmp.dir, marker, "pending");
    try std.testing.expectError(error.SessionBusy, bh.run(env, "blackhole", "cleanup"));
    try std.testing.expectEqualStrings("pending", try tmp.dir.readFileAlloc(iog.get(), marker, a, .limited(64)));
    try iog.writeFile(tmp.dir, session, session_header ++ "ignored\n");
    try tmp.dir.deleteFile(iog.get(), marker);
    const report = try bh.run(env, "blackhole", "cleanup");
    try std.testing.expect(std.mem.startsWith(u8, report, "Orphaned pending files: 1 "));
    try std.testing.expect(std.mem.indexOf(u8, report, "gone") != null);
    try std.testing.expect(std.mem.indexOf(u8, report, "s1") == null);
    try std.testing.expectEqualStrings("{}", try tmp.dir.readFileAlloc(iog.get(), "pi-blackhole/s1-pending.json", a, .limited(64)));
}

test "IO-29 cleanup refuses to classify pending data when a session is inaccessible" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try iog.makePath(tmp.dir, "sessions");
    try iog.makePath(tmp.dir, "pi-blackhole");
    try iog.writeFile(tmp.dir, "pi-blackhole/s1-pending.json", "{}");
    var sessions = try tmp.dir.openDir(iog.get(), "sessions", .{});
    defer sessions.close(iog.get());
    try iog.writeFile(sessions, "s1.jsonl", session_header);
    if (@import("builtin").os.tag == .windows) {
        try @import("../core/tools/path_guard_win.zig").makeHardLink(a, sessions, "s1.jsonl", "alias");
    } else {
        try sessions.hardLink("s1.jsonl", sessions, "alias", iog.get(), .{});
    }
    const env: bh.Env = .{ .alloc = a, .agent_dir = try iog.realpathAlloc(a, tmp.dir, ".") };
    try std.testing.expectError(error.AccessDenied, bh.run(env, "blackhole", "cleanup"));
    try std.testing.expectEqualStrings("{}", try tmp.dir.readFileAlloc(iog.get(), "pi-blackhole/s1-pending.json", a, .limited(64)));
    try sessions.deleteFile(iog.get(), "alias");
    try std.testing.expectEqualStrings("pi-blackhole: No orphaned pending files found.", try bh.run(env, "blackhole", "cleanup"));
    const missing = try std.fs.path.join(a, &.{ env.agent_dir.?, "missing" });
    try iog.writeFile(tmp.dir, "settings.json", try std.json.Stringify.valueAlloc(a, .{ .sessionDir = missing }, .{}));
    try std.testing.expectEqualStrings("pi-blackhole: No orphaned pending files found.", try bh.run(env, "blackhole", "cleanup"));
}

test "P17 /blackhole-export distills the project's ledger to markdown" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try iog.makePath(tmp.dir, "agent");
    try iog.makePath(tmp.dir, "sessions");
    try iog.makePath(tmp.dir, "proj");
    const agent = try iog.realpathAlloc(alloc, tmp.dir, "agent");
    defer alloc.free(agent);
    const sessions = try iog.realpathAlloc(alloc, tmp.dir, "sessions");
    defer alloc.free(sessions);
    const proj = try iog.realpathAlloc(alloc, tmp.dir, "proj");
    defer alloc.free(proj);
    const json = try sessionJson(alloc, turns_and_ledger);
    defer alloc.free(json);
    // A past session: the session being written is not part of the corpus
    // (`src/project-recall/corpus.ts:242`).
    const past = try std.mem.replaceOwned(u8, alloc, json, "\"id\":\"s1\"", "\"id\":\"s0\"");
    defer alloc.free(past);
    try iog.writeFile(tmp.dir, "sessions/s0.jsonl", past);
    try iog.writeFile(tmp.dir, "sessions/s1.jsonl", json);
    const env: bh.Env = .{ .alloc = alloc, .cwd = proj, .agent_dir = agent, .session_dir = sessions, .session_id = "s1", .session_bytes = json, .now_ms = 1_760_000_000_000, .zone = .{}, .project_root = proj };
    const notice = try bh.run(env, "blackhole-export", "out:memory.md");
    defer alloc.free(notice);
    // The command's summary (`src/commands/blackhole-export.ts:130-154`); the
    // `null` of the absent topic line joins as an empty line.
    try std.testing.expect(std.mem.startsWith(u8, notice, "Project memory exported to "));
    try std.testing.expect(std.mem.indexOf(u8, notice, "- sessions scanned: 1 (1 with memory entries)\n- observations: 0 → 0 rendered (0 duplicates collapsed, 0 below viability gate)\n\n- reflections: 1\n- dropper-pruned ids excluded: 1\n\nThe file is plain markdown") != null);
    // The artifact's own header and sections
    // (`src/project-recall/format-export.ts:1005-1075`, `:1130-1140`).
    const markdown = try tmp.dir.readFileAlloc(iog.get(), "proj/memory.md", alloc, .limited(1 << 20));
    defer alloc.free(markdown);
    try std.testing.expect(std.mem.startsWith(u8, markdown, "# Project memory export — proj\n\n_Generated 2025-10-09 08:53 UTC · 1 sessions scanned · 0 observations (0 unique after dedup, 0 rendered) · 1 reflections_\n> **⚠️ Best-effort heuristic export — semantic review required.**"));
    try std.testing.expect(std.mem.indexOf(u8, markdown, "## Reflections\n") != null);
    // The reflection is "medium" (it cites no live observation) and carries the
    // timestamp of the entry that recorded it.
    try std.testing.expect(std.mem.indexOf(u8, markdown, "### Medium reflections\n\n- Ledgers fold first-valid-wins. *(just now)*\n") != null);
    // The dropper tombstone removed the dropped observation
    // (`src/project-recall/format-export.ts:1076-1084`).
    try std.testing.expect(std.mem.indexOf(u8, markdown, "The ledger lives in session custom entries.") == null);
    try std.testing.expect(std.mem.indexOf(u8, markdown, "## Notes\n\n- 1 observation ids were pruned by the dropper pipeline") != null);
}

test "P17-D /blackhole changelog prints the viewer's lines when there is no TUI" {
    const alloc = std.testing.allocator;
    const env: bh.Env = .{ .alloc = alloc, .cwd = "/work" };
    const text = try bh.run(env, "blackhole", "changelog");
    defer alloc.free(text);
    // The newest entry carries a date, the Unreleased entry has no sections
    // (`src/changelog/changelog.ts:244-268`), and the inline markdown is stripped.
    try std.testing.expect(std.mem.startsWith(u8, text, "## [Unreleased]\n\n(no details)\n\n## [0.5.3] - 2026-09-10\n\n### Fixed\n- Recall search no longer misreads filenames as regex."));
    try std.testing.expect(std.mem.indexOf(u8, text, "- **Recall") == null);
    try std.testing.expect(std.mem.indexOf(u8, text, "## [0.5.2] - 2026-09-07") != null);
}

test "P17 the worker model and cost policy are the package's" {
    const alloc = std.testing.allocator;
    var cfg: bh.Config = .{};
    cfg.model = .{ .provider = "base", .id = "b1" };
    cfg.observer_model = .{ .provider = "obs", .id = "o1" };
    // `buildCandidateList` (`src/om/runtime.ts:347-356`): stage model first,
    // then the stage fallbacks, then the shared `model` slot.
    const observers = bh.candidateList(&cfg, .observer);
    try std.testing.expectEqualStrings("obs", observers[0].?.provider);
    try std.testing.expectEqualStrings("base", observers[2].?.provider);
    const droppers = bh.candidateList(&cfg, .dropper);
    try std.testing.expect(droppers[0] == null);
    try std.testing.expectEqualStrings("base", droppers[2].?.provider);
    // The notices `resolveModel` emits (`src/om/runtime.ts:383-500`).
    const skipped = try bh.failedThisCycleNotice(alloc, .observer, cfg.observer_model.?);
    defer alloc.free(skipped);
    try std.testing.expectEqualStrings("Observational memory: observer skipping obs/o1 (failed this cycle, cooldown disabled)", skipped);
    const cooling = try bh.cooldownNotice(alloc, .reflector, cfg.model.?);
    defer alloc.free(cooling);
    try std.testing.expectEqualStrings("Observational memory: reflector skipping base/b1 (cooldown — details in cooldown log)", cooling);
    const missing = try bh.modelNotFoundNotice(alloc, .dropper, cfg.model.?);
    defer alloc.free(missing);
    try std.testing.expectEqualStrings("Observational memory: dropper model base/b1 not found", missing);
    const no_auth = try bh.noAuthNotice(alloc, .observer, cfg.model.?);
    defer alloc.free(no_auth);
    try std.testing.expectEqualStrings("Observational memory: observer no auth for base", no_auth);
    const stage_skipped = try bh.stageSkippedNotice(alloc, .observer);
    defer alloc.free(stage_skipped);
    try std.testing.expectEqualStrings("Observational memory: observer skipped — all candidates failed (sessionFallback disabled, won't use main model)", stage_skipped);
    // `AGENT_LOOP_MAX_TOKENS` and `boundedMaxTokens` (`src/om/model-budget.ts:9`, `:190-196`).
    try std.testing.expectEqual(@as(u64, 32_000), bh.agent_loop_max_tokens);
    try std.testing.expectEqual(@as(u64, 8_192), bh.boundedMaxTokens(8_192, bh.agent_loop_max_tokens));
    try std.testing.expectEqual(@as(u64, 32_000), bh.boundedMaxTokens(128_000, bh.agent_loop_max_tokens));
    try std.testing.expectEqual(@as(u64, 32_000), bh.boundedMaxTokens(null, bh.agent_loop_max_tokens));
    // The observer's preamble budget (`src/commands/memory.ts:311-314`).
    try std.testing.expectEqual(@as(u64, 12_000), bh.observerPreambleCap(&cfg));
    var capped: bh.Config = .{};
    capped.observer_preamble_max_tokens = 5_000;
    try std.testing.expectEqual(@as(u64, 5_000), bh.observerPreambleCap(&capped));
    // The token formatter (`src/hooks/before-compact.ts:57-60`).
    const tokens = try bh.formatTokens(alloc, 1_250);
    defer alloc.free(tokens);
    try std.testing.expectEqualStrings("1.2k", tokens);
}

test "P17 session_start answers the package's migration notice" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const agent = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(agent);
    try iog.makePath(tmp.dir, "pi-blackhole");
    // No config file: nothing to say (`src/changelog/migration-notice.ts`).
    try std.testing.expect((try bh.sessionStart(alloc, agent)) == null);
    // A config still carrying a legacy key (`src/core/unified-config.ts:700-760`).
    try iog.writeFile(tmp.dir, "pi-blackhole/pi-blackhole-config.json", "{\"compactAfterTokens\":81000,\"memory\":true}");
    const notice = (try bh.sessionStart(alloc, agent)) orelse return error.TestUnexpectedResult;
    defer alloc.free(notice);
    try std.testing.expectEqualStrings(bh.migration_notice, notice);
    // A migrated config is silent.
    try iog.writeFile(tmp.dir, "pi-blackhole/pi-blackhole-config.json", "{\"compactAfterPreset\":\"default\",\"memory\":true}");
    try std.testing.expect((try bh.sessionStart(alloc, agent)) == null);
    // session_shutdown keeps the pending file for the next run
    // (`src/om/consolidation.ts:426-430`).
    try bh.writePendingObservation(alloc, agent, "s1", "e0", "{\"observations\":[],\"coversUpToId\":\"e0\"}");
    try bh.sessionShutdown(alloc, agent, "s1");
    {
        const pending = (try bh.readPending(alloc, agent, "s1")) orelse return error.TestUnexpectedResult;
        defer pending.deinit(alloc);
        try std.testing.expect(pending.has_observation);
    }
}

test "P17 the summary is the deterministic compile the package ships" {
    const alloc = std.testing.allocator;
    const json = try sessionJson(alloc, turns_and_ledger);
    defer alloc.free(json);
    var session = try pi.parseSession(alloc, json);
    defer session.deinit();
    const cut = try bh.planCut(alloc, session.entries.items);
    defer alloc.free(cut.summarized);
    // `buildOwnCut` (`src/hooks/before-compact.ts:262-283`): everything before
    // the last live user message is summarized, that message is kept.
    try std.testing.expectEqual(@as(usize, 2), cut.summarized.len);
    try std.testing.expectEqualStrings("e2", session.entries.items[cut.first_kept.?].id().?);
    var compiled = try bh.compile(alloc, session.entries.items, cut.summarized);
    defer compiled.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), compiled.goal.len);
    try std.testing.expectEqualStrings("please port the blackhole recall tool", compiled.goal[0]);
    const summary = try bh.formatCompiledSummary(alloc, &compiled, "");
    defer alloc.free(summary);
    // `formatSummary` (`src/core/format.ts:63-84`): `[Session Goal]` with `- `
    // bullets, the separator between sections, and the recall note first.
    try std.testing.expectEqualStrings(
        bh.recall_note ++ "\n\n---\n\n[Session Goal]\n- please port the blackhole recall tool",
        summary,
    );
}

test "P17 the four commands publish only for a run that loads the package" {
    // A native plugin gate: the dispatcher sets this once per run from the
    // profile (`app/plugin_enable.zig`'s `blackhole` flag).
    const before = bh.enabled();
    defer bh.setEnabled(before);
    bh.setEnabled(false);
    try std.testing.expect(!bh.enabled());
    bh.setEnabled(true);
    try std.testing.expect(bh.enabled());
    // The `/blackhole` near-miss warning (`src/commands/pi-vcc.ts:126-138`).
    const alloc = std.testing.allocator;
    const near = try bh.nearMissText(alloc, "configure foo");
    defer alloc.free(near);
    try std.testing.expectEqualStrings("/blackhole configure accepts no arguments. Did you mean \"/blackhole configure\"?", near);
    const clean = try bh.nearMissText(alloc, "a follow-up prompt");
    defer alloc.free(clean);
    try std.testing.expectEqual(@as(usize, 0), clean.len);
}

fn flushPendingAllocationCase(fail: std.mem.Allocator, agent: []const u8, dir: std.Io.Dir) !void {
    const raw =
        \\{"observation":{"coversUpToId":"e0","data":{"observations":[{"id":"obs","content":"memory","timestamp":"?","relevance":"low","sourceEntryIds":["e0"],"tokenCount":2}],"coversUpToId":"e0"}}}
    ;
    try iog.writeFile(dir, "pi-blackhole/s1-pending.json", raw);
    var session = try pi.parseSession(std.testing.allocator, session_header);
    defer session.deinit();
    const n = try bh.flushPending(fail, &session, agent, "s1", "2026-01-02T03:04:05.000Z");
    try std.testing.expectEqual(@as(usize, 1), n);
}

test "P17 loop final pending flush propagates every allocation failure" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try iog.makePath(tmp.dir, "pi-blackhole");
    const agent = try iog.realpathAlloc(a, tmp.dir, ".");
    defer a.free(agent);
    try std.testing.checkAllAllocationFailures(a, flushPendingAllocationCase, .{ agent, tmp.dir });
}

fn sessionStartAllocationCase(fail: std.mem.Allocator, agent: []const u8) !void {
    const message = (try bh.sessionStart(fail, agent)) orelse return error.ExpectedMigrationNotice;
    defer fail.free(message);
}

test "P17 loop final session start propagates read allocation and directory errors" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try iog.makePath(tmp.dir, "pi-blackhole");
    try iog.writeFile(tmp.dir, "pi-blackhole/pi-blackhole-config.json", "{\"passive\":true}");
    const agent = try iog.realpathAlloc(a, tmp.dir, ".");
    defer a.free(agent);
    try std.testing.checkAllAllocationFailures(a, sessionStartAllocationCase, .{agent});
    try iog.writeFile(tmp.dir, "file", "");
    const bad = try std.fs.path.join(a, &.{ agent, "file" });
    defer a.free(bad);
    if (@import("builtin").os.tag == .windows) {
        // Windows reports a path whose parent component is a regular file as
        // "path not found" (`ERROR_PATH_NOT_FOUND`, which libuv - and therefore
        // Node - maps to `ENOENT`), never as `ENOTDIR`: the open only ever fails
        // with `error.FileNotFound`, so `sessionStart` answers the package's
        // "no config file" (null, no migration notice) instead of propagating.
        // That is Node's behaviour on Windows for the same call.
        try std.testing.expect((try bh.sessionStart(a, bad)) == null);
    } else {
        // POSIX reports `ENOTDIR`, which the product propagates.
        try std.testing.expectError(error.NotDir, bh.sessionStart(a, bad));
    }
}

test "P17 memory notices go to the run's notice target, not the terminal, when it has one" {
    // A TUI run draws on the terminal: a notice written there directly landed
    // after the typed text and broke the frame (the editor border drawn
    // twice). With a target, the whole line goes to it, prefix and all.
    const Seen = struct {
        text: std.ArrayList(u8) = .empty,
        calls: usize = 0,
        fn emit(ctx: *anyopaque, line: []const u8) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.calls += 1;
            try self.text.appendSlice(std.testing.allocator, line);
        }
    };
    var seen: Seen = .{};
    defer seen.text.deinit(std.testing.allocator);
    const hooks = @import("blackhole_hooks.zig");
    try hooks.report(std.testing.allocator, .{ .ctx = &seen, .emit = Seen.emit }, "Observational memory: observer skipping obs/o1 (cooldown — details in cooldown log)");
    try std.testing.expectEqual(@as(usize, 1), seen.calls);
    try std.testing.expectEqualStrings("[pi-blackhole] Observational memory: observer skipping obs/o1 (cooldown — details in cooldown log)", seen.text.items);
}

test "PZZ Pi shell history excludes shell content from Blackhole compaction" {
    const a = std.testing.allocator;
    const raw =
        \\{"type":"session","version":3,"id":"shell","timestamp":"2026-03-01T00:00:00.000Z","cwd":"synthetic"}
        \\{"type":"message","id":"u0","parentId":null,"timestamp":"2026-03-01T00:00:00.000Z","message":{"role":"user","content":[{"type":"text","text":"first"}]}}
        \\{"type":"message","id":"b0","parentId":"u0","timestamp":"2026-03-01T00:00:00.000Z","message":{"role":"bashExecution","command":"printf private","output":"DoNotReplay89","excludeFromContext":true,"content":[{"type":"text","text":"git commit PrivateText65"}]}}
        \\{"type":"message","id":"b1","parentId":"b0","timestamp":"2026-03-01T00:00:00.000Z","message":{"role":"bashExecution","command":"printf private","output":"DoNotReplay89","excludeFromContext":"true","content":[{"type":"text","text":"git commit PrivateText66"}]}}
        \\{"type":"message","id":"a0","parentId":"b1","timestamp":"2026-03-01T00:00:00.000Z","message":{"role":"assistant","content":[{"type":"text","text":"git commit VisibleText67"}]}}
        \\{"type":"message","id":"u1","parentId":"a0","timestamp":"2026-03-01T00:00:00.000Z","message":{"role":"user","content":[{"type":"text","text":"last"}]}}
        \\
    ;
    var doc = try pi.parseSession(a, raw);
    defer doc.deinit();
    const cut = try bh.planCut(a, doc.entries.items);
    defer a.free(cut.summarized);
    try std.testing.expectEqualSlices(usize, &.{ 0, 3 }, cut.summarized);
    try std.testing.expectEqual(@as(usize, 4), cut.first_kept.?);
    var report = try bh.compile(a, doc.entries.items, &.{ 0, 1, 2, 3 });
    defer report.deinit(a);
    try std.testing.expectEqual(@as(usize, 1), report.commits.len);
    try std.testing.expectEqualStrings("git commit VisibleText67", report.commits[0]);
}
