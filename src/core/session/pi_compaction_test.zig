//! Pi 0.85.1 compaction against the recorded oracle (`tools/compaction_oracle/compaction.mjs`).
//! `compaction_reference.json` is the oracle's stdout (`--check` pins it to installed Pi); no expected
//! value in this file is hand-written except the three ohsnap rows, which are copied from it.
const std = @import("std");
const pc = @import("pi_compaction.zig");
const pi = @import("pi_format.zig");
const pi_errors = @import("../pi_errors.zig");
const oh = @import("ohsnap"){};

const ref_json = @embedFile("compaction_reference.json");
const Value = std.json.Value;
const Alloc = std.mem.Allocator;

// ---------------------------------------------------------------------------
// reference access
// ---------------------------------------------------------------------------

fn get(v: Value, key: []const u8) Value {
    return v.object.get(key) orelse std.debug.panic("reference lacks {s}", .{key});
}

fn str(v: Value) []const u8 {
    return v.string;
}

fn num(v: Value) f64 {
    return switch (v) {
        .integer => |n| @floatFromInt(n),
        .float => |f| f,
        else => std.debug.panic("not a number", .{}),
    };
}

fn int(v: Value) u64 {
    return @intFromFloat(num(v));
}

fn settingsOf(v: Value) pc.Settings {
    return .{ .enabled = get(v, "enabled").bool, .reserve_tokens = int(get(v, "reserveTokens")), .keep_recent_tokens = int(get(v, "keepRecentTokens")) };
}

fn parseRef(alloc: Alloc) !std.json.Parsed(Value) {
    return std.json.parseFromSlice(Value, alloc, ref_json, .{});
}

/// A v3 session whose entries are the given JSON values, in order.
fn sessionOf(alloc: Alloc, entries: []const Value) !pi.Session {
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

/// The bare messages of the reference wrapped as message entries (ids chain from "m1").
fn sessionOfMessages(alloc: Alloc, messages: []const Value) !pi.Session {
    var entries: std.ArrayListUnmanaged(Value) = .empty;
    defer entries.deinit(alloc);
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    for (messages, 0..) |m, i| {
        var obj: std.json.ObjectMap = .{};
        try obj.put(a, "type", .{ .string = "message" });
        try obj.put(a, "id", .{ .string = try std.fmt.allocPrint(a, "m{d}", .{i + 1}) });
        try obj.put(a, "parentId", if (i == 0) .null else .{ .string = try std.fmt.allocPrint(a, "m{d}", .{i}) });
        try obj.put(a, "timestamp", .{ .string = "2026-10-01T00:00:00.000Z" });
        try obj.put(a, "message", m);
        try entries.append(alloc, .{ .object = obj });
    }
    return sessionOf(alloc, entries.items);
}

fn expectStr(want: []const u8, got: []const u8) !void {
    try std.testing.expectEqualStrings(want, got);
}

// ---------------------------------------------------------------------------
// constants
// ---------------------------------------------------------------------------

test "pi compaction: constants are Pi's bytes" {
    const alloc = std.testing.allocator;
    var parsed = try parseRef(alloc);
    defer parsed.deinit();
    const k = get(parsed.value, "constants");
    try expectStr(str(get(k, "summarizationSystemPrompt")), pc.summarization_system_prompt);
    try expectStr(str(get(k, "compactionSummaryPrefix")), pc.compaction_summary_prefix);
    try expectStr(str(get(k, "compactionSummarySuffix")), pc.compaction_summary_suffix);
    try expectStr(str(get(k, "branchSummaryPrefix")), pc.branch_summary_prefix);
    try expectStr(str(get(k, "branchSummarySuffix")), pc.branch_summary_suffix);
    const d = get(k, "defaults");
    const defaults: pc.Settings = .{};
    try std.testing.expectEqual(get(d, "enabled").bool, defaults.enabled);
    try std.testing.expectEqual(int(get(d, "reserveTokens")), defaults.reserve_tokens);
    try std.testing.expectEqual(int(get(d, "keepRecentTokens")), defaults.keep_recent_tokens);
}

// ---------------------------------------------------------------------------
// estimates and the trigger
// ---------------------------------------------------------------------------

test "pi compaction: estimateTokens matches Pi for every message shape" {
    const alloc = std.testing.allocator;
    var parsed = try parseRef(alloc);
    defer parsed.deinit();
    const rows = get(parsed.value, "estimateShapes").array.items;
    try std.testing.expect(rows.len >= 9);
    for (rows) |row| {
        var messages = [_]Value{get(row, "message")};
        var session = try sessionOfMessages(alloc, &messages);
        defer session.deinit();
        const ctx = try pc.contextMessages(alloc, session.entries.items);
        defer alloc.free(ctx);
        try std.testing.expectEqual(@as(usize, 1), ctx.len);
        try std.testing.expectEqual(int(get(row, "tokens")), try pc.estimateTokens(alloc, ctx[0]));
    }
}

test "pi compaction: shouldCompact and calculateContextTokens match Pi" {
    const alloc = std.testing.allocator;
    var parsed = try parseRef(alloc);
    defer parsed.deinit();
    for (get(parsed.value, "shouldCompactRows").array.items) |row| {
        const s: pc.Settings = .{ .enabled = get(row, "enabled").bool, .reserve_tokens = int(get(row, "reserve")), .keep_recent_tokens = 1 };
        try std.testing.expectEqual(get(row, "result").bool, pc.shouldCompact(num(get(row, "tokens")), num(get(row, "window")), s));
    }
    for (get(parsed.value, "usageRows").array.items) |row| {
        var usage: std.json.ObjectMap = .{};
        defer usage.deinit(alloc);
        try usage.put(alloc, "totalTokens", get(row, "total"));
        try usage.put(alloc, "input", get(row, "input"));
        try usage.put(alloc, "output", get(row, "output"));
        try usage.put(alloc, "cacheRead", get(row, "cacheRead"));
        try usage.put(alloc, "cacheWrite", get(row, "cacheWrite"));
        try std.testing.expectEqual(num(get(row, "result")), pc.calculateContextTokens(usage));
    }
}

test "pi compaction: estimateContextTokens anchors on the last valid usage" {
    const alloc = std.testing.allocator;
    var parsed = try parseRef(alloc);
    defer parsed.deinit();
    // The messages of these rows are not recorded as inputs; rebuild them from the oracle's own shapes.
    const rows = get(parsed.value, "trailing").array.items;
    try std.testing.expectEqual(@as(usize, 5), rows.len);
    const usage_ok = "{\"input\":100,\"output\":50,\"cacheRead\":0,\"cacheWrite\":0,\"totalTokens\":150,\"cost\":{}}";
    const usage_zero = "{\"input\":0,\"output\":0,\"cacheRead\":0,\"cacheWrite\":0,\"totalTokens\":0,\"cost\":{}}";
    const usage_big = "{\"input\":0,\"output\":0,\"cacheRead\":0,\"cacheWrite\":0,\"totalTokens\":9999,\"cost\":{}}";
    const texts = comptime [_][]const u8{
        // usage-then-trailing
        "[{\"role\":\"user\",\"content\":\"aaaa\"}," ++ asst("stop", usage_ok) ++ ",{\"role\":\"user\",\"content\":\"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb\"}]",
        // error-skipped
        "[" ++ asst("stop", usage_ok) ++ "," ++ asst("error", usage_big) ++ ",{\"role\":\"user\",\"content\":\"bbbbbbbb\"}]",
        // aborted-skipped-no-anchor
        "[" ++ asst("aborted", usage_ok) ++ ",{\"role\":\"user\",\"content\":\"bbbbbbbb\"}]",
        // zero-usage-skipped
        "[" ++ asst("stop", usage_zero) ++ ",{\"role\":\"user\",\"content\":\"bbbbbbbb\"}]",
        // no-assistant
        "[{\"role\":\"user\",\"content\":\"bbbbbbbbb\"}]",
    };
    for (rows, texts) |row, text| {
        var arena = std.heap.ArenaAllocator.init(alloc);
        defer arena.deinit();
        const msgs = try std.json.parseFromSliceLeaky(Value, arena.allocator(), text, .{});
        var session = try sessionOfMessages(alloc, msgs.array.items);
        defer session.deinit();
        const ctx = try pc.contextMessages(alloc, session.entries.items);
        defer alloc.free(ctx);
        const est = try pc.estimateContextTokens(alloc, ctx);
        const want = get(row, "estimate");
        try std.testing.expectEqual(num(get(want, "tokens")), est.tokens);
        try std.testing.expectEqual(num(get(want, "usageTokens")), est.usage_tokens);
        try std.testing.expectEqual(num(get(want, "trailingTokens")), est.trailing_tokens);
        const li = get(want, "lastUsageIndex");
        if (li == .null) try std.testing.expectEqual(@as(?usize, null), est.last_usage_index) else try std.testing.expectEqual(@as(?usize, @intFromFloat(num(li))), est.last_usage_index);
    }
}

fn asst(comptime stop: []const u8, comptime usage: []const u8) []const u8 {
    return "{\"role\":\"assistant\",\"api\":\"openai-completions\",\"provider\":\"fixture\",\"model\":\"fixture\",\"content\":[{\"type\":\"text\",\"text\":\"x\"}],\"usage\":" ++ usage ++ ",\"stopReason\":\"" ++ stop ++ "\",\"timestamp\":1}";
}

test "pi compaction: auto-compaction decision matches AgentSession._checkCompaction" {
    const alloc = std.testing.allocator;
    var parsed = try parseRef(alloc);
    defer parsed.deinit();
    const rows = get(parsed.value, "checks").array.items;
    try std.testing.expectEqual(@as(usize, 20), rows.len);
    for (rows) |row| {
        const settings = settingsOf(get(row, "settings"));
        const message = get(row, "message").object;
        var messages: [64]Value = undefined;
        const agent = get(row, "agentMessages").array.items;
        for (agent, 0..) |m, i| messages[i] = m;
        var session = try sessionOfMessages(alloc, messages[0..agent.len]);
        defer session.deinit();
        const ctx = try pc.contextMessages(alloc, session.entries.items);
        defer alloc.free(ctx);
        const est = try pc.estimateContextTokens(alloc, ctx);

        const branch = get(row, "branch").array.items;
        const comp_ms: ?f64 = if (branch.len > 0) isoMs(str(get(branch[branch.len - 1], "timestamp"))) else null;
        const msg_ts = num(message.get("timestamp").?);
        const usage_v = message.get("usage");
        var direct: f64 = 0;
        var input: u64 = 0;
        var cache_read: u64 = 0;
        var output: u64 = 0;
        if (usage_v) |u| if (u == .object) {
            direct = pc.calculateContextTokens(u.object);
            input = int(u.object.get("input").?);
            cache_read = int(u.object.get("cacheRead").?);
            output = int(u.object.get("output").?);
        };
        var anchor_old = false;
        if (est.last_usage_index) |idx| if (comp_ms) |cm| {
            anchor_old = num(get(agent[idx], "timestamp")) <= cm;
        };
        const checked: pc.Checked = .{
            .stop_reason = str(message.get("stopReason").?),
            .error_text = if (message.get("errorMessage")) |e| str(e) else "",
            .same_model = std.mem.eql(u8, str(message.get("provider").?), "fixture") and std.mem.eql(u8, str(message.get("model").?), "fixture"),
            .from_before_compaction = if (comp_ms) |cm| msg_ts <= cm else false,
            .input = input,
            .cache_read = cache_read,
            .output = output,
            .direct_context_tokens = direct,
            .estimate = est,
            .anchor_from_before_compaction = anchor_old,
            .has_compaction = branch.len > 0,
            .skip_aborted_check = get(row, "skipAbortedCheck").bool,
            .recovery_attempted = get(row, "attemptedBefore").bool,
            .context_window = int(get(row, "contextWindow")),
            .model_max_tokens = int(get(row, "modelMaxTokens")),
        };
        const decision = pc.checkCompaction(settings, checked);
        const run_auto = get(row, "runAuto").array.items;
        const id = str(get(row, "id"));
        errdefer std.debug.print("check row {s}\n", .{id});
        switch (decision) {
            .none => {
                try std.testing.expectEqual(@as(usize, 0), run_auto.len);
                try std.testing.expect(!get(row, "result").bool);
                try std.testing.expectEqual(@as(usize, 0), get(row, "emitted").array.items.len);
            },
            .run_overflow => |o| {
                try std.testing.expectEqual(@as(usize, 1), run_auto.len);
                try expectStr("overflow", str(get(run_auto[0], "reason")));
                try std.testing.expectEqual(o.will_retry, get(run_auto[0], "willRetry").bool);
                try std.testing.expect(get(row, "result").bool);
            },
            .run_threshold => {
                try std.testing.expectEqual(@as(usize, 1), run_auto.len);
                try expectStr("threshold", str(get(run_auto[0], "reason")));
                try std.testing.expect(!get(run_auto[0], "willRetry").bool);
                try std.testing.expect(get(row, "result").bool);
            },
            .overflow_recovery_failed => |f| {
                try std.testing.expectEqual(@as(usize, 0), run_auto.len);
                try std.testing.expect(!get(row, "result").bool);
                const emitted = get(row, "emitted").array.items;
                try std.testing.expectEqual(@as(usize, 1), emitted.len);
                try expectStr(str(get(emitted[0], "errorMessage")), f.text);
            },
        }
    }
}

fn isoMs(text: []const u8) f64 {
    return @floatFromInt(pi.isoToUnixMs(text) orelse std.debug.panic("bad iso", .{}));
}

test "pi compaction: pre-send threshold check matches _compactBeforeNextAssistantResponse" {
    const alloc = std.testing.allocator;
    var parsed = try parseRef(alloc);
    defer parsed.deinit();
    for (get(parsed.value, "preSendRows").array.items) |row| {
        const settings = settingsOf(get(row, "settings"));
        const msgs = get(row, "contextMessages").array.items;
        var session = try sessionOfMessages(alloc, msgs);
        defer session.deinit();
        const ctx = try pc.contextMessages(alloc, session.entries.items);
        defer alloc.free(ctx);
        const est = try pc.estimateContextTokens(alloc, ctx);
        try std.testing.expectEqual(num(get(row, "estimate")), est.tokens);
        const compacts = pc.shouldCompact(est.tokens, num(get(row, "contextWindow")), settings) and num(get(row, "contextWindow")) > 0;
        try std.testing.expectEqual(get(row, "replaced").bool, compacts);
        try std.testing.expectEqual(@as(usize, if (compacts) 1 else 0), get(row, "runAuto").array.items.len);
    }
}

// ---------------------------------------------------------------------------
// serialization
// ---------------------------------------------------------------------------

test "pi compaction: serializeConversation matches Pi" {
    const alloc = std.testing.allocator;
    var parsed = try parseRef(alloc);
    defer parsed.deinit();
    var parsed140 = try std.json.parseFromSlice(Value, alloc, ref140_json, .{});
    defer parsed140.deinit();
    for (get(parsed.value, "serialize").array.items) |row| {
        const id = str(get(row, "id"));
        var session = try sessionOfMessages(alloc, get(row, "messages").array.items);
        defer session.deinit();
        const ctx = try pc.contextMessages(alloc, session.entries.items);
        defer alloc.free(ctx);
        const got = try pc.serializeConversation(alloc, ctx);
        defer alloc.free(got);
        errdefer std.debug.print("serialize row {s}\n", .{id});
        // Pi 1.4.0 omits the thinking blocks (P-38): the 1.4.0 recording is the reference.
        try expectStr(serializeCase140(parsed140.value, id), got);
    }
}

test "pi compaction: convertToLlm wrapper text serializes like Pi" {
    const alloc = std.testing.allocator;
    var parsed = try parseRef(alloc);
    defer parsed.deinit();
    for (get(parsed.value, "convertRows").array.items) |row| {
        var one = [_]Value{get(row, "message")};
        var session = try sessionOfMessages(alloc, &one);
        defer session.deinit();
        const ctx = try pc.contextMessages(alloc, session.entries.items);
        defer alloc.free(ctx);
        const got = try pc.serializeConversation(alloc, ctx);
        defer alloc.free(got);
        errdefer std.debug.print("convert row {s}\n", .{str(get(row, "id"))});
        try expectStr(str(get(row, "serialized")), got);
    }
}

test "pi compaction: file operations footer and sorted lists match Pi" {
    const alloc = std.testing.allocator;
    var parsed = try parseRef(alloc);
    defer parsed.deinit();
    for (get(parsed.value, "fileFormat").array.items) |row| {
        const read = try strings(alloc, get(row, "read"));
        defer alloc.free(read);
        const modified = try strings(alloc, get(row, "modified"));
        defer alloc.free(modified);
        const got = try pc.formatFileOperations(alloc, read, modified);
        defer alloc.free(got);
        try expectStr(str(get(row, "text")), got);
    }
    const fl = get(parsed.value, "fileLists");
    var ops: pc.FileOps = .{};
    defer ops.deinit(alloc);
    for (get(fl, "read").array.items) |p| try ops.read.put(alloc, str(p), {});
    for (get(fl, "edited").array.items) |p| try ops.edited.put(alloc, str(p), {});
    for (get(fl, "written").array.items) |p| try ops.written.put(alloc, str(p), {});
    const lists = try pc.computeFileLists(alloc, &ops);
    defer lists.deinit(alloc);
    const want = get(fl, "lists");
    try expectStrings(get(want, "readFiles"), lists.read_files);
    try expectStrings(get(want, "modifiedFiles"), lists.modified_files);
}

test "pi compaction: file lists sort by UTF-16 unit like JS" {
    // U+FF5E (BMP, 0xFF5E) sorts after U+1F600 (surrogate 0xD83D) in UTF-16 but before it as code points.
    try std.testing.expect(pc.lessUtf16({}, "\u{1F600}", "\u{FF5E}"));
    try std.testing.expect(!pc.lessUtf16({}, "\u{FF5E}", "\u{1F600}"));
    try std.testing.expect(pc.lessUtf16({}, "a", "ab"));
    try std.testing.expect(!pc.lessUtf16({}, "ab", "ab"));
}

fn strings(alloc: Alloc, v: Value) ![][]const u8 {
    const out = try alloc.alloc([]const u8, v.array.items.len);
    for (v.array.items, out) |item, *dst| dst.* = str(item);
    return out;
}

fn expectStrings(want: Value, got: []const []const u8) !void {
    try std.testing.expectEqual(want.array.items.len, got.len);
    for (want.array.items, got) |w, g| try expectStr(str(w), g);
}

// ---------------------------------------------------------------------------
// the cut point, preparation and requests for every fixture session
// ---------------------------------------------------------------------------

const Row = struct {
    first_kept_index: usize,
    turn_start_index: i64,
    is_split_turn: bool,
    to_summarize: usize,
    turn_prefix: usize,
    tokens_before: u64,
    read_files: usize,
    modified_files: usize,
};

fn caseById(parsed: Value, id: []const u8) Value {
    for (get(parsed, "cases").array.items) |c| if (std.mem.eql(u8, str(get(c, "id")), id)) return c;
    std.debug.panic("no case {s}", .{id});
}

fn rowOf(alloc: Alloc, case: Value) !Row {
    var session = try sessionOf(alloc, get(case, "entries").array.items);
    defer session.deinit();
    const path = try pc.branchEntries(alloc, &session);
    defer alloc.free(path);
    const settings = settingsOf(get(case, "settings"));
    const b = pc.boundary(path);
    const cut = try pc.findCutPoint(alloc, path, b.start, path.len, settings.keep_recent_tokens);
    var prep = (try pc.prepare(alloc, path, settings)) orelse return error.NoPreparation;
    defer prep.deinit(alloc);
    const lists = try pc.computeFileLists(alloc, &prep.file_ops);
    defer lists.deinit(alloc);
    return .{
        .first_kept_index = cut.first_kept_entry_index,
        .turn_start_index = if (cut.turn_start_index) |t| @intCast(t) else -1,
        .is_split_turn = cut.is_split_turn,
        .to_summarize = prep.messages_to_summarize.len,
        .turn_prefix = prep.turn_prefix_messages.len,
        .tokens_before = @intFromFloat(prep.tokens_before),
        .read_files = lists.read_files.len,
        .modified_files = lists.modified_files.len,
    };
}

test "pi compaction: tools session cuts mid-turn with no history (ohsnap)" {
    const alloc = std.testing.allocator;
    var parsed = try parseRef(alloc);
    defer parsed.deinit();
    try oh.snap(@src(),
        \\core.session.pi_compaction_test.Row
        \\  .first_kept_index: usize = 8
        \\  .turn_start_index: i64 = 0
        \\  .is_split_turn: bool = true
        \\  .to_summarize: usize = 0
        \\  .turn_prefix: usize = 8
        \\  .tokens_before: u64 = 1706
        \\  .read_files: usize = 1
        \\  .modified_files: usize = 2
    ).expectEqual(try rowOf(alloc, caseById(parsed.value, "tools")));
}

test "pi compaction: a cut after metadata entries scans back and counts as a split turn (ohsnap)" {
    const alloc = std.testing.allocator;
    var parsed = try parseRef(alloc);
    defer parsed.deinit();
    try oh.snap(@src(),
        \\core.session.pi_compaction_test.Row
        \\  .first_kept_index: usize = 2
        \\  .turn_start_index: i64 = 0
        \\  .is_split_turn: bool = true
        \\  .to_summarize: usize = 0
        \\  .turn_prefix: usize = 2
        \\  .tokens_before: u64 = 195
        \\  .read_files: usize = 0
        \\  .modified_files: usize = 0
    ).expectEqual(try rowOf(alloc, caseById(parsed.value, "meta-scanback")));
}

test "pi compaction: a session with an earlier compaction carries its file lists (ohsnap)" {
    const alloc = std.testing.allocator;
    var parsed = try parseRef(alloc);
    defer parsed.deinit();
    try oh.snap(@src(),
        \\core.session.pi_compaction_test.Row
        \\  .first_kept_index: usize = 7
        \\  .turn_start_index: i64 = -1
        \\  .is_split_turn: bool = false
        \\  .to_summarize: usize = 2
        \\  .turn_prefix: usize = 0
        \\  .tokens_before: u64 = 507
        \\  .read_files: usize = 1
        \\  .modified_files: usize = 1
    ).expectEqual(try rowOf(alloc, caseById(parsed.value, "earlier-compaction")));
}

test "pi compaction: cut point, preparation and token estimates match Pi for all fixtures" {
    const alloc = std.testing.allocator;
    var parsed = try parseRef(alloc);
    defer parsed.deinit();
    const cases = get(parsed.value, "cases").array.items;
    try std.testing.expectEqual(@as(usize, 12), cases.len);
    for (cases) |case| {
        errdefer std.debug.print("case {s}\n", .{str(get(case, "id"))});
        var session = try sessionOf(alloc, get(case, "entries").array.items);
        defer session.deinit();
        const path = try pc.branchEntries(alloc, &session);
        defer alloc.free(path);
        const settings = settingsOf(get(case, "settings"));

        // token estimate of the model-visible context and of each message
        const ctx_entries = try pc.contextEntries(alloc, path);
        defer alloc.free(ctx_entries);
        const ctx = try pc.contextMessages(alloc, ctx_entries);
        defer alloc.free(ctx);
        const est = try pc.estimateContextTokens(alloc, ctx);
        const want_est = get(case, "contextEstimate");
        try std.testing.expectEqual(num(get(want_est, "tokens")), est.tokens);
        try std.testing.expectEqual(num(get(want_est, "usageTokens")), est.usage_tokens);
        const per = get(case, "perMessage").array.items;
        try std.testing.expectEqual(per.len, ctx.len);
        for (per, ctx) |row, m| {
            try expectStr(str(get(row, "role")), m.role());
            try std.testing.expectEqual(int(get(row, "tokens")), try pc.estimateTokens(alloc, m));
        }

        // cut point
        const b = pc.boundary(path);
        const cut = try pc.findCutPoint(alloc, path, b.start, path.len, settings.keep_recent_tokens);
        const want_cut = get(case, "cutPoint");
        try std.testing.expectEqual(@as(usize, @intCast(int(get(want_cut, "firstKeptEntryIndex")))), cut.first_kept_entry_index);
        const ts = num(get(want_cut, "turnStartIndex"));
        try std.testing.expectEqual(if (ts < 0) @as(?usize, null) else @as(?usize, @intFromFloat(ts)), cut.turn_start_index);
        try std.testing.expectEqual(get(want_cut, "isSplitTurn").bool, cut.is_split_turn);

        // preparation
        const want_prep = get(case, "preparation");
        const prep_opt = try pc.prepare(alloc, path, settings);
        if (want_prep == .null) {
            try std.testing.expect(prep_opt == null);
            continue;
        }
        var prep = prep_opt.?;
        defer prep.deinit(alloc);
        try expectStr(str(get(want_prep, "firstKeptEntryId")), prep.first_kept_entry_id);
        try std.testing.expectEqual(get(want_prep, "isSplitTurn").bool, prep.is_split_turn);
        try std.testing.expectEqual(num(get(want_prep, "tokensBefore")), prep.tokens_before);
        const ps = get(want_prep, "previousSummary");
        if (ps == .null) try std.testing.expect(prep.previous_summary == null) else try expectStr(str(ps), prep.previous_summary.?);
        const roles = get(want_prep, "messagesToSummarizeRoles").array.items;
        const toks = get(want_prep, "messagesToSummarizeTokens").array.items;
        try std.testing.expectEqual(roles.len, prep.messages_to_summarize.len);
        for (roles, toks, prep.messages_to_summarize) |r, t, m| {
            try expectStr(str(r), m.role());
            try std.testing.expectEqual(int(t), try pc.estimateTokens(alloc, m));
        }
        const proles = get(want_prep, "turnPrefixRoles").array.items;
        try std.testing.expectEqual(proles.len, prep.turn_prefix_messages.len);
        for (proles, prep.turn_prefix_messages) |r, m| try expectStr(str(r), m.role());
        const fo = get(want_prep, "fileOps");
        try expectSet(get(fo, "read"), &prep.file_ops.read);
        try expectSet(get(fo, "written"), &prep.file_ops.written);
        try expectSet(get(fo, "edited"), &prep.file_ops.edited);
    }
}

fn expectSet(want: Value, got: *const std.StringArrayHashMapUnmanaged(void)) !void {
    // The oracle lists each set sorted; compare as sets.
    try std.testing.expectEqual(want.array.items.len, got.count());
    for (want.array.items) |item| try std.testing.expect(got.contains(str(item)));
}

/// The text of the one user message of a recorded request.
fn requestText(req: Value) []const u8 {
    const msgs = get(req, "messages").array.items;
    std.debug.assert(msgs.len == 1);
    const content = get(msgs[0], "content").array.items;
    std.debug.assert(content.len == 1);
    return str(get(content[0], "text"));
}

test "pi compaction: summarization requests match what Pi sends" {
    const alloc = std.testing.allocator;
    var parsed = try parseRef(alloc);
    defer parsed.deinit();
    var parsed140 = try std.json.parseFromSlice(Value, alloc, ref140_json, .{});
    defer parsed140.deinit();
    var checked: usize = 0;
    var split: usize = 0;
    var update: usize = 0;
    var focus: usize = 0;
    for (get(parsed.value, "cases").array.items) |case| {
        const compaction = get(case, "compaction");
        if (compaction == .null) continue;
        const id = str(get(case, "id"));
        errdefer std.debug.print("case {s}\n", .{id});
        var session = try sessionOf(alloc, get(case, "entries").array.items);
        defer session.deinit();
        const path = try pc.branchEntries(alloc, &session);
        defer alloc.free(path);
        var prep = (try pc.prepare(alloc, path, settingsOf(get(case, "settings")))).?;
        defer prep.deinit(alloc);
        const custom = get(case, "customInstructions");
        const plan = try pc.plan(alloc, &prep, if (custom == .null) null else str(custom));
        defer plan.deinit(alloc);
        const reqs = get(compaction, "requests").array.items;
        try std.testing.expectEqual(@as(usize, @intFromBool(plan.history != null)) + @as(usize, @intFromBool(plan.turn_prefix != null)), reqs.len);
        var next: usize = 0;
        if (plan.history) |h| {
            // Pi 1.4.0's own request for the same case (P-37's prompt, P-38's dropped thinking).
            try expectStr(caseRequest140(parsed140.value, id, next), h);
            try expectStr(pc.summarization_system_prompt, str(get(reqs[next], "systemPrompt")));
            next += 1;
        }
        if (plan.turn_prefix) |t| {
            try expectStr(caseRequest140(parsed140.value, id, next), t);
            try expectStr(pc.summarization_system_prompt, str(get(reqs[next], "systemPrompt")));
            split += 1;
        }
        // Pi tests truthiness: an empty previous summary gives the initial prompt (the oracle row pins it).
        if (prep.previous_summary) |p| if (p.len > 0) {
            update += 1;
        };
        if (custom != .null) focus += 1;
        checked += 1;
    }
    // Every shape is exercised: split with history, split without history, update prompt, custom focus.
    try std.testing.expectEqual(@as(usize, 10), checked);
    try std.testing.expect(split >= 3);
    try std.testing.expectEqual(@as(usize, 1), update);
    try std.testing.expectEqual(@as(usize, 1), focus);
}

test "pi compaction: request budget and reasoning options match Pi" {
    const alloc = std.testing.allocator;
    var parsed = try parseRef(alloc);
    defer parsed.deinit();
    for (get(parsed.value, "optionRows").array.items) |row| {
        const model_max = int(get(row, "modelMaxTokens"));
        const reasoning_model = get(row, "reasoningModel").bool;
        const level = str(get(row, "thinkingLevel"));
        const opts = get(row, "options").array.items;
        errdefer std.debug.print("options row {s}\n", .{str(get(row, "name"))});
        // `long` is a non-split session: exactly one (history) request.
        try std.testing.expectEqual(@as(usize, 1), opts.len);
        // Pi 1.4.0: the summary request carries no cap of its own; the model's own output limit
        // is the cap (pi issue #9512). The 0.85.1 row still records the old
        // `0.8 × reserveTokens` cap.
        const want_max: ?u32 = if (model_max > 0) @intCast(model_max) else null;
        try std.testing.expectEqual(want_max, pc.summaryMaxTokens(model_max));
        const want_reasoning = get(opts[0], "reasoning");
        const got = pc.summaryReasoning(reasoning_model, level);
        if (want_reasoning == .null) try std.testing.expect(got == null) else try expectStr(str(want_reasoning), got.?);
    }
    // The split fixture's two requests carry the model's own output limit as well.
    const split = caseById(parsed.value, "long-split-at-assistant");
    const reqs = get(get(split, "compaction"), "requests").array.items;
    try std.testing.expectEqual(@as(usize, 2), reqs.len);
    try std.testing.expectEqual(@as(?u32, 4096), pc.summaryMaxTokens(4096));
}

test "pi compaction: merged summary, details and the next request's wrapper match Pi" {
    const alloc = std.testing.allocator;
    var parsed = try parseRef(alloc);
    defer parsed.deinit();
    var wrappers: usize = 0;
    for (get(parsed.value, "cases").array.items) |case| {
        const compaction = get(case, "compaction");
        if (compaction == .null) continue;
        errdefer std.debug.print("case {s}\n", .{str(get(case, "id"))});
        var session = try sessionOf(alloc, get(case, "entries").array.items);
        defer session.deinit();
        const path = try pc.branchEntries(alloc, &session);
        defer alloc.free(path);
        var prep = (try pc.prepare(alloc, path, settingsOf(get(case, "settings")))).?;
        defer prep.deinit(alloc);
        const result = get(compaction, "result");

        // The stub answered "SUMMARY-<n>" in request order: history first, then the turn prefix.
        const two = prep.is_split_turn and prep.turn_prefix_messages.len > 0;
        const has_history = prep.messages_to_summarize.len > 0;
        const history_text: ?[]const u8 = if (two) (if (has_history) "SUMMARY-1" else null) else "SUMMARY-1";
        const prefix_text: ?[]const u8 = if (two) (if (has_history) "SUMMARY-2" else "SUMMARY-1") else null;
        const lists = try pc.computeFileLists(alloc, &prep.file_ops);
        defer lists.deinit(alloc);
        const summary = try pc.mergeSummary(alloc, history_text, prefix_text, lists);
        defer alloc.free(summary);
        try expectStr(str(get(result, "summary")), summary);
        try expectStrings(get(get(result, "details"), "readFiles"), lists.read_files);
        try expectStrings(get(get(result, "details"), "modifiedFiles"), lists.modified_files);
        try std.testing.expectEqual(num(get(result, "tokensBefore")), prep.tokens_before);

        // The next request: the compaction entry, the kept entries, then the new user message.
        const stamp = "2026-10-01T00:15:00.000Z";
        // The stub answered request n with usage {5n, 7n, 2n, 3n, 0, 100n}; Pi combines them for a split turn.
        const usage = stubUsage(prep, has_history);
        const want_usage = get(result, "usage");
        try std.testing.expectEqual(int(get(want_usage, "input")), usage.input);
        try std.testing.expectEqual(int(get(want_usage, "output")), usage.output);
        try std.testing.expectEqual(int(get(want_usage, "cacheRead")), usage.cache_read);
        try std.testing.expectEqual(int(get(want_usage, "cacheWrite")), usage.cache_write);
        try std.testing.expectEqual(int(get(want_usage, "totalTokens")), usage.total);
        try pc.appendCompaction(&session, "cmp1", stamp, summary, prep.first_kept_entry_id, prep.tokens_before, lists, usage);
        const after = try pc.branchEntries(alloc, &session);
        defer alloc.free(after);
        const ctx_entries = try pc.contextEntries(alloc, after);
        defer alloc.free(ctx_entries);
        const ctx = try pc.contextMessages(alloc, ctx_entries);
        defer alloc.free(ctx);
        const next = get(get(compaction, "nextRequest"), "contextRolesJustAfterCompaction").array.items;
        try std.testing.expectEqual(next.len, ctx.len);
        for (next, ctx) |r, m| try expectStr(str(r), m.role());
        try std.testing.expectEqual(@as(u64, int(get(get(compaction, "nextRequest"), "estimatedTokensAfter"))), try pc.estimateMessagesTokens(alloc, ctx));
        // The compaction summary is the first message and wraps the summary exactly as Pi does.
        const first = get(get(compaction, "nextRequest"), "llmMessages").array.items[0];
        const want_text = str(get(get(first, "content").array.items[0], "text"));
        const wrapped = try pc.compactionSummaryText(alloc, summary);
        defer alloc.free(wrapped);
        try expectStr(want_text, wrapped);
        try std.testing.expect(ctx[0] == .compaction_summary);
        wrappers += 1;
    }
    try std.testing.expectEqual(@as(usize, 10), wrappers);
}

fn stubUsage(prep: pc.Preparation, has_history: bool) pc.Usage {
    const two = prep.is_split_turn and prep.turn_prefix_messages.len > 0;
    const one = struct {
        fn at(n: u64) pc.Usage {
            return .{ .input = 5 * n, .output = 7 * n, .cache_read = 2 * n, .cache_write = 3 * n, .total = 100 * n };
        }
    };
    if (!two) return one.at(1);
    if (!has_history) return one.at(1);
    return pc.combineUsage(one.at(1), one.at(2));
}

test "pi compaction: an empty previous summary is falsy like Pi's (initial prompt, no previous-summary block)" {
    const alloc = std.testing.allocator;
    var parsed = try parseRef(alloc);
    defer parsed.deinit();
    const case = caseById(parsed.value, "earlier-compaction-empty-summary");
    var session = try sessionOf(alloc, get(case, "entries").array.items);
    defer session.deinit();
    const path = try pc.branchEntries(alloc, &session);
    defer alloc.free(path);
    var prep = (try pc.prepare(alloc, path, settingsOf(get(case, "settings")))).?;
    defer prep.deinit(alloc);
    const plan = try pc.plan(alloc, &prep, null);
    defer plan.deinit(alloc);
    const want = requestText(get(get(case, "compaction"), "requests").array.items[0]);
    try expectStr(want, plan.history.?);
    try std.testing.expect(std.mem.indexOf(u8, plan.history.?, "<previous-summary>") == null);
    try std.testing.expect(std.mem.endsWith(u8, plan.history.?, pc.summarization_prompt));
}

test "pi compaction: summarization failure texts match Pi" {
    const alloc = std.testing.allocator;
    var parsed = try parseRef(alloc);
    defer parsed.deinit();
    for (get(parsed.value, "failures").array.items) |row| {
        const name = str(get(row, "name"));
        errdefer std.debug.print("failure {s}\n", .{name});
        // Success rows (empty answer, separate text blocks) need a stream: compact.zig asserts them end to end.
        if (get(row, "ok").bool) continue;
        const want = str(get(row, "message"));
        if (std.mem.eql(u8, name, "length")) {
            const got = (try pc.summarizationFailure(alloc, pc.history_label, .length, "")).?;
            defer alloc.free(got);
            try expectStr(want, got);
        } else if (std.mem.eql(u8, name, "error-message")) {
            const got = (try pc.summarizationFailure(alloc, pc.history_label, .error_stop, "boom")).?;
            defer alloc.free(got);
            try expectStr(want, got);
        } else if (std.mem.eql(u8, name, "error-no-message")) {
            const got = (try pc.summarizationFailure(alloc, pc.history_label, .error_stop, "")).?;
            defer alloc.free(got);
            try expectStr(want, got);
        } else if (std.mem.eql(u8, name, "tool-call")) {
            try expectStr(want, pc.history_tool_call_failure);
        } else return error.UnknownFailureRow;
    }
    // A stop or tool-use stop is not a failure; the empty-text answer is accepted as a summary.
    try std.testing.expect((try pc.summarizationFailure(alloc, pc.history_label, .stop, "")) == null);
    try expectStr("Turn prefix summarization attempted to call a tool", pc.turn_prefix_tool_call_failure);
    const turn = (try pc.summarizationFailure(alloc, pc.turn_prefix_label, .length, "")).?;
    defer alloc.free(turn);
    try expectStr("Turn prefix summarization failed: generation hit the token cap and the summary is incomplete", turn);
}

// ---------------------------------------------------------------------------
// allocation failure
// ---------------------------------------------------------------------------

fn runOnce(alloc: Alloc, case: Value) !void {
    var session = try sessionOf(alloc, get(case, "entries").array.items);
    defer session.deinit();
    const path = try pc.branchEntries(alloc, &session);
    defer alloc.free(path);
    var prep = (try pc.prepare(alloc, path, settingsOf(get(case, "settings")))) orelse return;
    defer prep.deinit(alloc);
    const plan = try pc.plan(alloc, &prep, "focus");
    defer plan.deinit(alloc);
    const lists = try pc.computeFileLists(alloc, &prep.file_ops);
    defer lists.deinit(alloc);
    const summary = try pc.mergeSummary(alloc, "h", if (plan.turn_prefix != null) "p" else null, lists);
    defer alloc.free(summary);
    const wrapped = try pc.compactionSummaryText(alloc, summary);
    defer alloc.free(wrapped);
}

test "pi compaction: plain success run over every fixture" {
    const alloc = std.testing.allocator;
    var parsed = try parseRef(alloc);
    defer parsed.deinit();
    for (get(parsed.value, "cases").array.items) |case| try runOnce(alloc, case);
}

test "pi compaction: allocation failure sweep with resize declined leaves no leak" {
    const alloc = std.testing.allocator;
    var parsed = try parseRef(alloc);
    defer parsed.deinit();
    // The tools session exercises tool-call stringification, file operations and both prompt kinds.
    const case = caseById(parsed.value, "tools");
    var fail_index: usize = 0;
    var failed_once = false;
    while (true) : (fail_index += 1) {
        var failing = std.testing.FailingAllocator.init(alloc, .{ .fail_index = fail_index, .resize_fail_index = 0 });
        if (runOnce(failing.allocator(), case)) |_| {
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

// P-35: Pi 1.4.0 projection-based cut point. Expected cuts are derived by hand from compaction.js
// findProjectedCutPoint (tokens = ceil(chars/4)): backward walk over the projected entries,
// `cutPoints.find(c >= i) ?? last`, then the recovery-omission advance and zero-message scan-back.
// Edit-free transcripts must also agree with the raw-path `findCutPoint`.
const P35 = struct {
    alloc: Alloc,
    bytes: std.ArrayListUnmanaged(u8) = .empty,
    n: usize = 0,

    fn init(alloc: Alloc) !P35 {
        var b: P35 = .{ .alloc = alloc };
        try b.bytes.appendSlice(alloc, "{\"type\":\"session\",\"version\":3,\"id\":\"s\",\"timestamp\":\"2026-01-01T00:00:00.000Z\",\"cwd\":\"x\"}\n");
        return b;
    }
    fn deinit(b: *P35) void {
        b.bytes.deinit(b.alloc);
    }
    fn emit(b: *P35, body: []const u8) !void {
        b.n += 1;
        var parent_buf: [24]u8 = undefined;
        const parent = if (b.n == 1) "null" else try std.fmt.bufPrint(&parent_buf, "\"e{d}\"", .{b.n - 1});
        const line = try std.fmt.allocPrint(b.alloc, "{{\"id\":\"e{d}\",\"parentId\":{s},\"timestamp\":\"2026-01-01T00:00:00.000Z\",{s}}}\n", .{ b.n, parent, body });
        defer b.alloc.free(line);
        try b.bytes.appendSlice(b.alloc, line);
    }
    fn msg(b: *P35, role: []const u8, content_kind: []const u8, chars: usize) !void {
        const xs = try b.alloc.alloc(u8, chars);
        defer b.alloc.free(xs);
        @memset(xs, 'x');
        const body = if (std.mem.eql(u8, role, "user"))
            try std.fmt.allocPrint(b.alloc, "\"type\":\"message\",\"message\":{{\"role\":\"user\",\"content\":\"{s}\"}}", .{xs})
        else if (std.mem.eql(u8, role, "toolResult"))
            try std.fmt.allocPrint(b.alloc, "\"type\":\"message\",\"message\":{{\"role\":\"toolResult\",\"toolCallId\":\"c\",\"toolName\":\"read\",\"content\":[{{\"type\":\"text\",\"text\":\"{s}\"}}]}}", .{xs})
        else if (std.mem.eql(u8, content_kind, "thinking"))
            try std.fmt.allocPrint(b.alloc, "\"type\":\"message\",\"message\":{{\"role\":\"assistant\",\"content\":[{{\"type\":\"thinking\",\"thinking\":\"{s}\"}}]}}", .{xs})
        else
            try std.fmt.allocPrint(b.alloc, "\"type\":\"message\",\"message\":{{\"role\":\"assistant\",\"content\":[{{\"type\":\"text\",\"text\":\"{s}\"}}]}}", .{xs});
        defer b.alloc.free(body);
        try b.emit(body);
    }
    fn user(b: *P35, chars: usize) !void {
        try b.msg("user", "", chars);
    }
    fn assistant(b: *P35, chars: usize) !void {
        try b.msg("assistant", "text", chars);
    }
    fn thinking(b: *P35, chars: usize) !void {
        try b.msg("assistant", "thinking", chars);
    }
    fn toolResult(b: *P35, chars: usize) !void {
        try b.msg("toolResult", "", chars);
    }
    fn omit(b: *P35, target: []const u8) !void {
        var buf: [96]u8 = undefined;
        try b.emit(try std.fmt.bufPrint(&buf, "\"type\":\"context_edit\",\"targetId\":\"{s}\",\"replacement\":null", .{target}));
    }
};

const P35Cuts = struct { raw: pc.CutPoint, projected: pc.CutPoint };

fn p35Cuts(alloc: Alloc, b: *P35, keep: u64) !P35Cuts {
    var session = try pi.parseSession(alloc, b.bytes.items);
    defer session.deinit();
    const path = try pc.branchEntries(alloc, &session);
    defer alloc.free(path);
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const proj = try pc.project(arena.allocator(), path);
    const raw = try pc.findCutPoint(alloc, path, 0, path.len, keep);
    const projected = try pc.findProjectedCutPoint(alloc, proj, 0, proj.len, keep);
    return .{ .raw = raw, .projected = projected };
}

fn p35Agree(c: P35Cuts, first: usize, turn: ?usize, split: bool, exceeded: bool) !void {
    try std.testing.expectEqual(first, c.projected.first_kept_entry_index);
    try std.testing.expectEqual(turn, c.projected.turn_start_index);
    try std.testing.expectEqual(split, c.projected.is_split_turn);
    try std.testing.expectEqual(exceeded, c.projected.exceeded_budget);
    try std.testing.expectEqual(first, c.raw.first_kept_entry_index);
    try std.testing.expectEqual(turn, c.raw.turn_start_index);
    try std.testing.expectEqual(split, c.raw.is_split_turn);
}

test "PI140-P35-projected-cut-point" {
    const alloc = std.testing.allocator;
    // A context_edit changes the cut: u1 a1 u2 a2 at 100 tokens each, keep 250.
    {
        var b = try P35.init(alloc);
        defer b.deinit();
        try b.user(400);
        try b.assistant(400);
        try b.user(400);
        try b.assistant(400);
        // Walk reaches 300 at a1 (index 1); first candidate >= 1 is a1; mid-turn => split at u1.
        try p35Agree(try p35Cuts(alloc, &b, 250), 1, 0, true, true);
        try b.omit("e2"); // omit a1
        const c = try p35Cuts(alloc, &b, 250);
        // Projected: a2 100, u2 200, a1 omitted (skipped), u1 300 at index 0 => cut u1, no split.
        try std.testing.expectEqual(@as(usize, 0), c.projected.first_kept_entry_index);
        try std.testing.expect(c.projected.exceeded_budget);
        try std.testing.expect(!c.projected.is_split_turn);
        try std.testing.expect(c.raw.first_kept_entry_index != c.projected.first_kept_entry_index);
    }
    // Tool-heavy: u1 a1 tr tr tr a2, keep 250. Walk: 25,125,225,325>=250 at index 2; cut points
    // {0,1,5}; first >= 2 is 5 (toolResult is not a cut point).
    {
        var b = try P35.init(alloc);
        defer b.deinit();
        try b.user(40);
        try b.assistant(100);
        try b.toolResult(400);
        try b.toolResult(400);
        try b.toolResult(400);
        try b.assistant(100);
        try p35Agree(try p35Cuts(alloc, &b, 250), 5, 0, true, true);
    }
    // Long user turns: u(250 tok) a(10) u(250) a(10).
    {
        var b = try P35.init(alloc);
        defer b.deinit();
        try b.user(1000);
        try b.assistant(40);
        try b.user(1000);
        try b.assistant(40);
        try p35Agree(try p35Cuts(alloc, &b, 300), 0, null, false, true); // 10,260,270,520 at 0
        try p35Agree(try p35Cuts(alloc, &b, 200), 2, null, false, true); // 260 at index 2
    }
    // Thinking blocks count: u(10) thinking(200) a(10), keep 150 => 10, 210 at index 1: split.
    {
        var b = try P35.init(alloc);
        defer b.deinit();
        try b.user(40);
        try b.thinking(800);
        try b.assistant(40);
        try p35Agree(try p35Cuts(alloc, &b, 150), 1, 0, true, true);
    }
    // Budget never reached: exceeded stays false, the cut is the first candidate.
    {
        var b = try P35.init(alloc);
        defer b.deinit();
        try b.user(40);
        try b.assistant(40);
        try p35Agree(try p35Cuts(alloc, &b, 20000), 0, null, false, false);
    }
    // Open suffix (u2 visible after the cut) with an omitted a2: the cut does not advance.
    {
        var b = try P35.init(alloc);
        defer b.deinit();
        try b.user(400);
        try b.assistant(400);
        try b.user(400);
        try b.assistant(400);
        try b.omit("e4");
        // a2 omitted, u2 100, a1 200>=150 at 1 => cut a1; suffix holds visible u2 => no advance.
        const c = try p35Cuts(alloc, &b, 150);
        try std.testing.expectEqual(@as(usize, 1), c.projected.first_kept_entry_index);
    }
    // Recovery-omission suffix: keep 100 reaches the budget at u2 (index 2); the closed suffix
    // {a2 omitted, edit} advances the cut to index 3 (the omitted attempt).
    {
        var b = try P35.init(alloc);
        defer b.deinit();
        try b.user(400);
        try b.assistant(400);
        try b.user(400);
        try b.assistant(400);
        try b.omit("e4");
        const c = try p35Cuts(alloc, &b, 100);
        try std.testing.expectEqual(@as(usize, 3), c.projected.first_kept_entry_index);
        try std.testing.expect(c.projected.exceeded_budget);
    }
}

test "PI140-P06-cancel-texts-literals" {
    // Audit D.4: Pi names a cancelled summarization three ways, and none of them is `Aborted.`.
    // A manual `/compact` throws `Compaction cancelled` (agent-session.js:2265, `:2295`); the
    // interactive mode shows `Auto-compaction cancelled` for an aborted automatic compaction and
    // `Branch summarization cancelled` after an aborted tree-navigation summary
    // (interactive-mode.js:2957-2960, `:4675`).
    try std.testing.expectEqualStrings("Compaction cancelled", pc.compaction_cancelled);
    try std.testing.expectEqualStrings("Auto-compaction cancelled", pc.auto_compaction_cancelled);
    try std.testing.expectEqualStrings("Branch summarization cancelled", pc.branch_summarization_cancelled);
    try std.testing.expectEqualStrings("Compaction cancelled", pc.cancelText(.compaction));
    try std.testing.expectEqualStrings("Auto-compaction cancelled", pc.cancelText(.auto_compaction));
    try std.testing.expectEqualStrings("Branch summarization cancelled", pc.cancelText(.branch_summarization));
    for ([_]pc.Cancelled{ .compaction, .auto_compaction, .branch_summarization }) |what| {
        try std.testing.expect(!std.mem.eql(u8, pc.cancelText(what), "Aborted."));
    }
}

/// Pi 1.4.0's own compaction requests (`tools/pi140_compaction_oracle/compaction_140_oracle.mjs`
/// reads pi 1.4.0's `compact()` out of git and records what it sends).
const ref140_json = @embedFile("compaction_140_reference.json");

fn row140(v: Value, id: []const u8) Value {
    for (get(v, "summaryRows").array.items) |row| {
        if (std.mem.eql(u8, str(get(row, "id")), id)) return row;
    }
    std.debug.panic("the 1.4.0 reference lacks the row {s}", .{id});
}

/// The user text of a recorded 1.4.0 request.
fn request140(v: Value, id: []const u8) []const u8 {
    const reqs = get(row140(v, id), "requests").array.items;
    if (reqs.len != 1) std.debug.panic("the row {s} has {d} requests", .{ id, reqs.len });
    return str(get(reqs[0], "userText"));
}

/// The user text of the `index`th request pi 1.4.0 sends for a recorded 0.85.1 case.
fn caseRequest140(v: Value, id: []const u8, index: usize) []const u8 {
    for (get(v, "caseRows").array.items) |row| {
        if (!std.mem.eql(u8, str(get(row, "id")), id)) continue;
        const reqs = get(row, "requests").array.items;
        if (index >= reqs.len) std.debug.panic("the case {s} has {d} requests", .{ id, reqs.len });
        return str(get(reqs[index], "userText"));
    }
    std.debug.panic("the 1.4.0 reference lacks the case {s}", .{id});
}

test "PI140-P37-turn-prefix-prompt" {
    const alloc = std.testing.allocator;
    var parsed = try std.json.parseFromSlice(Value, alloc, ref140_json, .{});
    defer parsed.deinit();

    // The framing: `# Conversation … # Instructions …`.
    const want = request140(parsed.value, "turn-prefix");
    try std.testing.expect(std.mem.startsWith(u8, want, "# Conversation\n"));
    const marker = "\n\n# Instructions\n";
    const at = std.mem.indexOf(u8, want, marker) orelse return error.TestUnexpectedResult;
    try std.testing.expect(at > "# Conversation\n".len);
    const instructions = want[at + marker.len ..];

    // Pi 1.4.0's instruction text.
    try std.testing.expect(std.mem.startsWith(u8, instructions, "The messages above are earlier context from an ongoing conversation."));
    try std.testing.expect(std.mem.indexOf(u8, instructions, "# Original Request") != null);
    try std.testing.expectEqualStrings(pc.turn_prefix_summarization_prompt, instructions);

    // The custom instructions are an "Additional focus" line.
    const focus = request140(parsed.value, "turn-prefix-with-focus");
    try std.testing.expect(std.mem.endsWith(u8, focus, "\n\nAdditional focus: keep the file names"));
    try std.testing.expectEqualStrings(pc.turn_prefix_summarization_prompt, focus[at + marker.len .. focus.len - "\n\nAdditional focus: keep the file names".len]);

    // pz sends pi 1.4.0's framing and instruction text for the same messages. The conversation
    // body is pi's own serialization, which P-38 pins separately.
    const row = row140(parsed.value, "turn-prefix");
    var session = try sessionOfMessages(alloc, get(row, "turnPrefixMessages").array.items);
    defer session.deinit();
    const path = try pc.branchEntries(alloc, &session);
    defer alloc.free(path);
    const messages = try pc.contextMessages(alloc, path);
    defer alloc.free(messages);
    const got = try pc.turnPrefixPrompt(alloc, messages, null);
    defer alloc.free(got);
    try std.testing.expect(std.mem.startsWith(u8, got, "# Conversation\n"));
    const got_at = std.mem.indexOf(u8, got, marker) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings(want[at..], got[got_at..]);
    const got_focus = try pc.turnPrefixPrompt(alloc, messages, "keep the file names");
    defer alloc.free(got_focus);
    try std.testing.expect(std.mem.endsWith(u8, got_focus, "\n\nAdditional focus: keep the file names"));
    const focus_at = std.mem.indexOf(u8, got_focus, marker) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings(focus[at..], got_focus[focus_at..]);
}

test "PI140-P38-drop-thinking" {
    const alloc = std.testing.allocator;
    var parsed = try std.json.parseFromSlice(Value, alloc, ref140_json, .{});
    defer parsed.deinit();
    // Pi 1.4.0's `serializeConversation` omits the thinking blocks: "Thinking is omitted.
    // Providers return summaries of the real reasoning, and replayed thinking is often not part
    // of the model's live context."
    for (get(parsed.value, "serializeRows").array.items) |row| {
        const id = str(get(row, "id"));
        errdefer std.debug.print("row {s}\n", .{id});
        const want = str(get(row, "text"));
        var session = try sessionOfMessages(alloc, get(row, "messages").array.items);
        defer session.deinit();
        const path = try pc.branchEntries(alloc, &session);
        defer alloc.free(path);
        const messages = try pc.contextMessages(alloc, path);
        defer alloc.free(messages);
        const got = try pc.serializeConversation(alloc, messages);
        defer alloc.free(got);
        try std.testing.expectEqualStrings(want, got);
        // No thinking survives; the visible text and the tool calls do.
        try std.testing.expect(std.mem.indexOf(u8, got, "thinking") == null);
        try std.testing.expect(std.mem.indexOf(u8, got, "reasoning") == null);
    }
    // An assistant turn with only a thinking block contributes nothing at all.
    const only = try serializeRow(alloc, parsed.value, "assistant-thinking-only");
    defer alloc.free(only);
    try std.testing.expectEqualStrings("", only);
    // The text and the tool calls of an assistant turn are unchanged.
    const with_thinking = try serializeRow(alloc, parsed.value, "assistant-with-thinking");
    defer alloc.free(with_thinking);
    try std.testing.expect(std.mem.indexOf(u8, with_thinking, "[Assistant]: Noted.") != null);
    try std.testing.expect(std.mem.indexOf(u8, with_thinking, "[Assistant tool calls]: read(path=\"notes.md\")") != null);
}

/// The text pi 1.4.0 writes for a recorded 0.85.1 serialization row.
fn serializeCase140(v: Value, id: []const u8) []const u8 {
    for (get(v, "serializeCaseRows").array.items) |row| {
        if (std.mem.eql(u8, str(get(row, "id")), id)) return str(get(row, "text"));
    }
    std.debug.panic("the 1.4.0 reference lacks the serialize row {s}", .{id});
}

/// pz's serialization of a recorded 1.4.0 row. Caller frees.
fn serializeRow(alloc: std.mem.Allocator, v: Value, id: []const u8) ![]u8 {
    for (get(v, "serializeRows").array.items) |row| {
        if (!std.mem.eql(u8, str(get(row, "id")), id)) continue;
        var session = try sessionOfMessages(alloc, get(row, "messages").array.items);
        defer session.deinit();
        const path = try pc.branchEntries(alloc, &session);
        defer alloc.free(path);
        const messages = try pc.contextMessages(alloc, path);
        defer alloc.free(messages);
        return pc.serializeConversation(alloc, messages);
    }
    std.debug.panic("the 1.4.0 reference lacks the row {s}", .{id});
}

test "PI140-P40-compaction-system-message" {
    const alloc = std.testing.allocator;

    var session = try pi.initSession(alloc, .{
        .id = "s1",
        .timestamp = "2026-10-01T00:14:00.000Z",
        .cwd = "/tmp/x",
        .parent_session = null,
        .version = pi.current_version,
    });
    defer session.deinit();
    const a = session.allocator();

    // The system prompt the session carries: content, a section and a tool.
    var system: std.json.ObjectMap = try pi.newObjectMap(a);
    try system.put(a, "role", .{ .string = "system" });
    try system.put(a, "content", .{ .string = "base prompt" });
    var sections: std.json.ObjectMap = try pi.newObjectMap(a);
    try sections.put(a, "project", .{ .string = "ctx" });
    try system.put(a, "sections", .{ .object = sections });
    var tools: std.json.Array = .init(a);
    var tool: std.json.ObjectMap = try pi.newObjectMap(a);
    try tool.put(a, "name", .{ .string = "bash" });
    try tools.append(.{ .object = tool });
    try system.put(a, "toolsAdded", .{ .array = tools });
    try system.put(a, "timestamp", .{ .integer = 1 });
    try pi.appendEntry(&session, try pi.newMessage(a, "m1", null, "2026-10-01T00:14:01.000Z", system));

    var user: std.json.ObjectMap = try pi.newObjectMap(a);
    try user.put(a, "role", .{ .string = "user" });
    try user.put(a, "content", .{ .string = "hello" });
    try user.put(a, "timestamp", .{ .integer = 2 });
    try pi.appendEntry(&session, try pi.newMessage(a, "m2", "m1", "2026-10-01T00:14:02.000Z", user));

    var assistant: std.json.ObjectMap = try pi.newObjectMap(a);
    try assistant.put(a, "role", .{ .string = "assistant" });
    var blocks: std.json.Array = .init(a);
    var block: std.json.ObjectMap = try pi.newObjectMap(a);
    try block.put(a, "type", .{ .string = "text" });
    try block.put(a, "text", .{ .string = "hi" });
    try blocks.append(.{ .object = block });
    try assistant.put(a, "content", .{ .array = blocks });
    try assistant.put(a, "timestamp", .{ .integer = 3 });
    try pi.appendEntry(&session, try pi.newMessage(a, "m3", "m2", "2026-10-01T00:14:03.000Z", assistant));

    const lists: pc.FileLists = .{ .read_files = &.{}, .modified_files = &.{} };
    const stamp = "2026-10-01T00:15:00.000Z";
    try pc.appendCompaction(&session, "cmp1", stamp, "SUMMARY", "m1", 1200, lists, null);

    const entry = &session.entries.items[session.entries.items.len - 1];
    try std.testing.expectEqual(pi.Kind.compaction, entry.kind);
    try std.testing.expectEqualStrings("m1", entry.compactionFirstKeptEntryId().?);

    // `systemMessage`: the complete prompt and tool state at this boundary, with
    // the entry timestamp in milliseconds (session-manager.js:885-896).
    const message = entry.field("systemMessage").?.object;
    try std.testing.expectEqualStrings("system", message.get("role").?.string);
    try std.testing.expectEqualStrings("base prompt", message.get("content").?.string);
    try std.testing.expectEqualStrings("ctx", message.get("sections").?.object.get("project").?.string);
    try std.testing.expectEqualStrings("bash", message.get("toolsAdded").?.array.items[0].object.get("name").?.string);
    try std.testing.expectEqual(pi.isoToUnixMs(stamp).?, message.get("timestamp").?.integer);

    // A second compaction replays the prompt the retained one checkpointed: the kept
    // system message is dropped from the kept range (buildContextEntries), so the
    // previous boundary's `systemMessage` is the state, with the new entry's timestamp.
    try pc.appendCompaction(&session, "cmp1b", "2026-10-01T00:16:00.000Z", "SUMMARY-2", "m2", 800, lists, null);
    const second = &session.entries.items[session.entries.items.len - 1];
    const second_message = second.field("systemMessage").?.object;
    try std.testing.expectEqualStrings("base prompt", second_message.get("content").?.string);
    try std.testing.expectEqualStrings("ctx", second_message.get("sections").?.object.get("project").?.string);
    try std.testing.expectEqual(pi.isoToUnixMs("2026-10-01T00:16:00.000Z").?, second_message.get("timestamp").?.integer);

    // Pi writes the field last, after `fromHook`; the whole file round-trips.
    const written = try pi.writeSessionAlloc(alloc, &session);
    defer alloc.free(written);
    const hook_at = std.mem.indexOf(u8, written, "\"fromHook\":false").?;
    const system_at = std.mem.indexOf(u8, written, "\"systemMessage\"").?;
    try std.testing.expect(hook_at < system_at);
    var reread = try pi.parseSession(alloc, written);
    defer reread.deinit();
    const again = try pi.writeSessionAlloc(alloc, &reread);
    defer alloc.free(again);
    try std.testing.expectEqualStrings(written, again);

    // A branch with no system message carries no `systemMessage` field at all.
    const bare = try pi.initSession(alloc, .{
        .id = "s2",
        .timestamp = "2026-10-01T00:14:00.000Z",
        .cwd = "/tmp/x",
        .parent_session = null,
        .version = pi.current_version,
    });
    var bare_session = bare;
    defer bare_session.deinit();
    const b = bare_session.allocator();
    var bare_user: std.json.ObjectMap = try pi.newObjectMap(b);
    try bare_user.put(b, "role", .{ .string = "user" });
    try bare_user.put(b, "content", .{ .string = "hello" });
    try pi.appendEntry(&bare_session, try pi.newMessage(b, "u1", null, "2026-10-01T00:14:02.000Z", bare_user));
    // A retain-none compaction: `firstKeptEntryId ?? id` stores its own id.
    try pc.appendCompaction(&bare_session, "cmp2", stamp, "SUMMARY", null, 12, lists, null);
    const bare_entry = &bare_session.entries.items[bare_session.entries.items.len - 1];
    try std.testing.expectEqualStrings("cmp2", bare_entry.compactionFirstKeptEntryId().?);
    try std.testing.expect(bare_entry.field("systemMessage") == null);
}
