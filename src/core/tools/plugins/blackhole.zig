//! Native port of the owner's `pi-blackhole` 0.5.3 `recall` tool (row P17).
//!
//! The package's extension (`index.ts:59`, `registerRecallTool`) registers one
//! tool, `recall` (`src/tools/recall.ts:414-455`), whose handler serves four
//! index spaces:
//!
//! * `#N` — the session-global message index. Every `type: "message"` entry in
//!   session-file order is numbered, across compaction windows
//!   (`src/core/global-indices.ts:16-17`, `src/core/load-messages.ts:99-124`);
//! * `#N:path` / `#N:text` — drill-down into a tool call's file content or a
//!   message body, with `:full` and `:offset[:limit]` paging
//!   (`src/core/drill-down.ts:250-295`);
//! * a 12-character hex memory id — an observation or reflection of the
//!   observational-memory ledger (`src/om/ledger/types.ts:18`,
//!   `src/om/ledger/recall.ts`), resolved to its source entries;
//! * free text — the package's literal search over the transcript and over file
//!   write/edit content (`src/core/search-entries.ts`), paged five at a time
//!   (`src/tools/recall.ts:24`).
//!
//! What a model sees is the package's own text: the description, prompt
//! snippet, prompt guidelines, parameter schema, entry blocks, page headers and
//! footers, and the budget note are the strings `src/tools/recall.ts`,
//! `src/core/format-recall.ts`, `src/core/recall-budget.ts` and
//! `src/om/ledger/render-summary.ts` build.
//!
//! The ledger itself is the package's storage format: observations,
//! reflections and tombstones live in the session as `custom` entries with the
//! `om.observations.recorded` / `om.reflections.recorded` /
//! `om.observations.dropped` custom types (`src/om/ledger/types.ts:7-10`).
//! `fold` reads them first-valid-wins, exactly as `src/om/ledger/fold.ts`
//! does, so a session Pi wrote and a session pz wrote fold the same way.
const std = @import("std");
const plugin = @import("../plugin.zig");
const pi = @import("../../session/pi_format.zig");
const regex = @import("../../regex.zig");

const Allocator = std.mem.Allocator;
const Value = std.json.Value;

/// The npm package the inventory's row P17 names (`pi-blackhole 0.5.3`).
pub const package_name = "pi-blackhole";

// ---------------------------------------------------------------------------
// The tool registration: `src/tools/recall.ts:414-455`.
// ---------------------------------------------------------------------------

/// `name: "recall"` (`src/tools/recall.ts:415`).
pub const tool_name = "recall";

/// `label: "Recall"` (`src/tools/recall.ts:416`).
pub const tool_label = "Recall";

/// `description` (`src/tools/recall.ts:417-421`), three concatenated sentences.
pub const tool_description =
    "Search session history and earlier lines omitted, file write/edit content by text/regex. " ++
    "Expand entries (#N), drill-down file content (#N:path) or message text (#N:text) with paging, or aggregate touched files (mode:touched). " ++
    "Responses are capped at a character budget; #N:text / #N:path page the full stored payload.";

/// `promptSnippet:` (`src/tools/recall.ts:422-423`).
pub const prompt_snippet =
    "Search session history + file write/edit content by text/regex. #N expand, #N:path / #N:text drill-down with optional :offset:limit or :full, mode:file/touched.";

/// `promptGuidelines[0]` (`src/tools/recall.ts:424-425`).
pub const prompt_guideline_1 =
    "Use recall — literal text/regex search across session history and file write/edit content. #N expands an entry; #N:path with optional :offset:limit or :full drills down into file content; #N:text pages a message body; 12-char hex ids recover observation/reflection sources. mode:file for file-content-only, mode:touched for aggregated files-by-path. scope:'all' to search the full session. If no results, try fewer terms or a regex pattern.";

/// `promptGuidelines[1]` (`src/tools/recall.ts:426-427`).
pub const prompt_guideline_2 =
    "Use recall — when a drill-down path matches multiple files, options are listed. Narrow with a more specific path substring. Only full-file writes are indexed for text search (edit diffs are not).";

/// The parameters, byte for byte as TypeBox renders `Type.Object`
/// (`src/tools/recall.ts:428-455`): every property is `Type.Optional`, so the
/// object has no `required`, and `Type.Object` closes it.
pub const schema_json =
    "{\"type\":\"object\",\"properties\":{" ++
    "\"query\":{\"type\":\"string\",\"description\":\"Text/regex search; #N expands entry; #N:path drills file (#N:file auto-selects); #N:text pages a message body; #N:path:full all lines; #N:path:offset:limit range; 12-char hex for observations. Only full-file writes indexed.\"}," ++
    "\"expand\":{\"type\":\"array\",\"items\":{\"type\":\"number\"},\"description\":\"Entry indices to return full untruncated content for. Standalone or with query.\"}," ++
    "\"page\":{\"type\":\"number\",\"description\":\"Page number (1-based) for paginated results. Default: 1.\"}," ++
    "\"scope\":{\"type\":\"string\",\"enum\":[\"lineage\",\"all\"],\"description\":\"Search scope. lineage = active lineage (default), all = entire session.\"}," ++
    "\"mode\":{\"type\":\"string\",\"enum\":[\"hybrid\",\"file\",\"touched\"],\"description\":\"What content to search. hybrid (default) = all session content. file = file content only. touched = files-by-path summary with entry indices.\"}" ++
    "},\"additionalProperties\":false}";

/// The registered tool. `pi.registerTool` (`src/tools/recall.ts:414`) makes it
/// an extension tool: Pi's Plan mode keeps only `read`/`bash`/`grep`/`find`/`ls`
/// active, so the extension tool is off in Plan mode, and the handler opens no
/// connection.
pub const recall: plugin.Spec = .{
    .name = tool_name,
    .label = tool_label,
    .description = tool_description,
    .prompt_snippet = prompt_snippet,
    .schema_json = schema_json,
    .ext = .{ .package_tool = package_name },
    .plan = false,
    .network = false,
    .reads = .yes,
    .handler = handler,
};

// ---------------------------------------------------------------------------
// The package's limits and result texts.
// ---------------------------------------------------------------------------

/// `DEFAULT_RECENT` (`src/tools/recall.ts:22`).
pub const default_recent: usize = 25;

/// `PAGE_SIZE` (`src/tools/recall.ts:23`).
pub const page_size: usize = 5;

/// `DEFAULT_RECALL_RESPONSE_MAX_CHARS` (`src/core/recall-budget.ts:17`).
pub const default_recall_response_max_chars: usize = 48_000;

/// `EXPAND_FLOOR_CHARS` (`src/core/recall-budget.ts:20`).
pub const expand_floor_chars: usize = 2_000;

/// `EXPAND_ENTRY_OVERHEAD` (`src/core/recall-budget.ts:29`).
pub const expand_entry_overhead: usize = 200;

/// `ctx.sessionManager.getSessionFile()` absent (`src/tools/recall.ts:88-95`).
pub const no_session_text = "Recall is unavailable because session saving is disabled. Enable session saving and try again.";

pub fn readFailure(err: anyerror) []const u8 {
    return switch (err) {
        error.StorageDisabled => no_session_text,
        error.FileNotFound => "The session file is missing. Save a turn or resume a saved session before using recall.",
        error.AccessDenied, error.PermissionDenied => "Access to the session file was denied. Check read permissions and retry recall.",
        error.StreamTooLong, error.FileTooBig, error.SessionTooLarge => "The session exceeds the recall size limit. Try a smaller saved session.",
        else => "Could not read the session file. Check storage and retry recall.",
    };
}

pub fn parseFailure(err: anyerror) []const u8 {
    return switch (err) {
        error.SessionTooLarge => readFailure(err),
        else => "The session file is invalid or incomplete. Retry after saving finishes or resume a valid session.",
    };
}

/// `MEMORY_ID_PATTERN` (`src/tools/recall.ts:316`): twelve lowercase hex.
pub fn isMemoryId(text: []const u8) bool {
    if (text.len != 12) return false;
    for (text) |c| if (!std.ascii.isHex(c) or std.ascii.isUpper(c)) return false;
    return true;
}

/// The pre-check the handler uses before it hands the query to `omRecall`
/// (`MEMORY_ID_PATTERN` is case-insensitive in `src/tools/recall.ts:316`; the
/// lowercase rule is `omRecall`'s own `:317-322`).
pub fn looksLikeMemoryId(text: []const u8) bool {
    if (text.len != 12) return false;
    for (text) |c| if (!std.ascii.isHex(c)) return false;
    return true;
}

/// `[${observation.id}] ${timestamp} [${relevance}] ${content}`
/// (`src/om/ledger/render-summary.ts:28-30`).
pub fn observationLine(alloc: Allocator, observation: Observation) anyerror![]u8 {
    return std.fmt.allocPrint(alloc, "[{s}] {s} [{s}] {s}", .{
        observation.id,
        observation.timestamp,
        @tagName(observation.relevance),
        observation.content,
    });
}

/// `[${reflection.id}] ${content}` (`src/om/ledger/render-summary.ts:87-89`).
pub fn reflectionLine(alloc: Allocator, reflection: Reflection) anyerror![]u8 {
    return std.fmt.allocPrint(alloc, "[{s}] {s}", .{ reflection.id, reflection.content });
}

/// `OM_INSTRUCTIONS_FULL` (`src/om/ledger/render-summary.ts:11-14`).
pub const om_instructions_full =
    "Bracketed ids in reflections and observations connect to their source session entries. These are condensed memories from earlier in this session.\n" ++
    "When entries conflict, the most recent observation reflects the latest known state.\n" ++
    "Use `recall` with an id to retrieve original context, or `#N:path` drill-down to explore file content from referenced entries.\n" ++
    "When exact source context is needed for precision or traceability, use the `recall` tool with the relevant observation or reflection id. This is especially useful when a reflection materially affects a decision or is too compressed to continue confidently.";

/// `OM_INSTRUCTIONS_BASIC` (`src/om/ledger/render-summary.ts:16-17`).
pub const om_instructions_basic =
    "Use `recall` with an id to retrieve original context, or `#N:path` drill-down to explore file content from referenced entries.\n" ++
    "When entries conflict, the most recent entry reflects the latest known state.";

/// `OM_FOOTER_FULL` (`src/om/ledger/render-summary.ts:19`).
pub const om_footer_full = "----\n" ++ om_instructions_full ++ "\n----";

/// `OM_FOOTER_BASIC` (`src/om/ledger/render-summary.ts:20`).
pub const om_footer_basic = "----\n" ++ om_instructions_basic ++ "\n----";

/// `## Reflections` / `## Observations` and the footer
/// (`src/om/ledger/render-summary.ts:99-111`).
pub fn renderSummary(alloc: Allocator, reflections: []const Reflection, observations: []const Observation) anyerror![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    var parts: usize = 0;
    if (reflections.len > 0) {
        try out.writer.writeAll("## Reflections\n");
        for (reflections, 0..) |reflection, i| {
            if (i != 0) try out.writer.writeByte('\n');
            const line = try reflectionLine(alloc, reflection);
            defer alloc.free(line);
            try out.writer.writeAll(line);
        }
        parts += 1;
    }
    if (observations.len > 0) {
        if (parts != 0) try out.writer.writeAll("\n\n");
        try out.writer.writeAll("## Observations\n");
        for (observations, 0..) |observation, i| {
            if (i != 0) try out.writer.writeByte('\n');
            const line = try observationLine(alloc, observation);
            defer alloc.free(line);
            try out.writer.writeAll(line);
        }
        parts += 1;
    }
    if (parts != 0) try out.writer.writeAll("\n\n");
    try out.writer.writeAll(if (parts != 0) om_footer_full else om_footer_basic);
    return out.toOwnedSlice();
}

/// The capped `capRecallBlocks` result (`src/core/recall-budget.ts:70-125`).
pub const CapResult = struct {
    text: []u8,
    omitted_entries: usize,
    total_entries: usize,
    capped: bool,

    pub fn deinit(self: CapResult, alloc: Allocator) void {
        alloc.free(self.text);
    }
};

/// Entry-aware total budget: never slices mid-entry, drops the header last, and
/// names what was omitted with a continuation hint
/// (`src/core/recall-budget.ts:83-125`). `budget == 0` is unbounded.
pub fn capBlocks(
    alloc: Allocator,
    header: []const u8,
    entry_blocks: []const []const u8,
    tail_blocks: []const []const u8,
    budget: usize,
    continuation: []const u8,
) anyerror!CapResult {
    const total_entries = entry_blocks.len;
    if (budget == 0 or (entry_blocks.len == 0 and tail_blocks.len == 0)) {
        return .{ .text = try joinBlocks(alloc, header, entry_blocks, tail_blocks), .omitted_entries = 0, .total_entries = total_entries, .capped = false };
    }
    var total: usize = header.len;
    var kept: usize = 0;
    for (entry_blocks) |block| {
        const cost = block.len + (if (kept > 0) @as(usize, 2) else 0);
        if (total + cost > budget) break;
        kept += 1;
        total += cost;
    }
    const omitted = total_entries - kept;
    var kept_tail: usize = 0;
    for (tail_blocks) |block| {
        const cost = block.len + (if (kept + kept_tail > 0) @as(usize, 2) else 0);
        if (total + cost > budget) break;
        kept_tail += 1;
        total += cost;
    }
    const body = try joinBlocks(alloc, header, entry_blocks[0..kept], tail_blocks[0..kept_tail]);
    if (omitted > 0) {
        const note = if (continuation.len > 0)
            try std.fmt.allocPrint(alloc, "\n\n--- recall response capped at {d} characters; {d} of {d} entries omitted. {s} ---", .{ budget, omitted, total_entries, continuation })
        else
            try std.fmt.allocPrint(alloc, "\n\n--- recall response capped at {d} characters; {d} of {d} entries omitted. ---", .{ budget, omitted, total_entries });
        defer alloc.free(note);
        defer alloc.free(body);
        return .{ .text = try std.mem.concat(alloc, u8, &.{ body, note }), .omitted_entries = omitted, .total_entries = total_entries, .capped = true };
    }
    if (tail_blocks.len - kept_tail > 0) {
        const note = if (continuation.len > 0)
            try std.fmt.allocPrint(alloc, "\n\n--- recall response capped at {d} characters; related content omitted. {s} ---", .{ budget, continuation })
        else
            try std.fmt.allocPrint(alloc, "\n\n--- recall response capped at {d} characters; related content omitted. ---", .{budget});
        defer alloc.free(note);
        defer alloc.free(body);
        return .{ .text = try std.mem.concat(alloc, u8, &.{ body, note }), .omitted_entries = 0, .total_entries = total_entries, .capped = true };
    }
    return .{ .text = body, .omitted_entries = 0, .total_entries = total_entries, .capped = false };
}

/// `[header, ...entryBlocks, ...tailBlocks].filter(Boolean).join("\n\n")`.
fn joinBlocks(alloc: Allocator, header: []const u8, entry_blocks: []const []const u8, tail_blocks: []const []const u8) anyerror![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    var first = true;
    if (header.len > 0) {
        try out.writer.writeAll(header);
        first = false;
    }
    for (entry_blocks) |block| {
        if (block.len == 0) continue;
        if (!first) try out.writer.writeAll("\n\n");
        try out.writer.writeAll(block);
        first = false;
    }
    for (tail_blocks) |block| {
        if (block.len == 0) continue;
        if (!first) try out.writer.writeAll("\n\n");
        try out.writer.writeAll(block);
        first = false;
    }
    return out.toOwnedSlice();
}

/// `expandAllocation` (`src/core/recall-budget.ts:41-45`).
pub fn expandAllocation(count: usize, budget: usize) usize {
    if (count == 0 or budget == 0) return 0;
    const overhead = count * expand_entry_overhead;
    const usable = if (budget > overhead) budget - overhead else 0;
    const share = usable / count;
    return if (count * expand_floor_chars <= usable) @max(share, expand_floor_chars) else share;
}

// ---------------------------------------------------------------------------
// The ledger: `src/om/ledger/types.ts`.
// ---------------------------------------------------------------------------

/// The three custom types the ledger writes (`src/om/ledger/types.ts:7-9`).
pub const om_observations_recorded = "om.observations.recorded";
pub const om_reflections_recorded = "om.reflections.recorded";
pub const om_observations_dropped = "om.observations.dropped";
/// The compaction snapshot's details key (`src/om/ledger/types.ts:10`).
pub const om_folded = "om.folded";

/// `RELEVANCE_VALUES` (`src/om/ledger/types.ts:12`).
pub const Relevance = enum {
    low,
    medium,
    high,
    critical,

    pub fn parse(text: []const u8) ?Relevance {
        if (std.mem.eql(u8, text, "low")) return .low;
        if (std.mem.eql(u8, text, "medium")) return .medium;
        if (std.mem.eql(u8, text, "high")) return .high;
        if (std.mem.eql(u8, text, "critical")) return .critical;
        return null;
    }
};

/// `Observation` (`src/om/ledger/types.ts:22-29`).
pub const Observation = struct {
    id: []const u8,
    content: []const u8,
    timestamp: []const u8,
    relevance: Relevance,
    source_entry_ids: []const []const u8,
    token_count: i64,
};

/// `Reflection` (`src/om/ledger/types.ts:31-36`).
pub const Reflection = struct {
    id: []const u8,
    content: []const u8,
    supporting_observation_ids: []const []const u8,
    token_count: i64,
};

fn jsonString(value: ?Value) ?[]const u8 {
    const v = value orelse return null;
    return switch (v) {
        .string => |s| s,
        else => null,
    };
}

fn nonEmpty(value: ?Value) ?[]const u8 {
    const s = jsonString(value) orelse return null;
    return if (s.len == 0) null else s;
}

fn stringArray(alloc: Allocator, value: ?Value) anyerror!?[]const []const u8 {
    const v = value orelse return null;
    const array = switch (v) {
        .array => |a| a,
        else => return null,
    };
    if (array.items.len == 0) return null;
    var out: std.ArrayList([]const u8) = .empty;
    var keep = false;
    defer if (!keep) out.deinit(alloc);
    for (array.items) |item| {
        const s = switch (item) {
            .string => |text| text,
            else => return null,
        };
        if (s.len == 0) return null;
        try out.append(alloc, s);
    }
    const owned = try out.toOwnedSlice(alloc);
    keep = true;
    return owned;
}

fn tokenCount(value: ?Value) ?i64 {
    const v = value orelse return null;
    return switch (v) {
        .integer => |i| if (i >= 0) i else null,
        .float => |f| if (f >= 0 and std.math.isFinite(f)) @intFromFloat(f) else null,
        // The session parser keeps numbers as the text pi wrote them
        // (`pi_format.zig`, "The numbers are kept as the text pi wrote them").
        .number_string => |s| std.fmt.parseInt(i64, s, 10) catch null,
        else => null,
    };
}

/// `isObservation` (`src/om/ledger/types.ts:86-97`).
pub fn parseObservation(alloc: Allocator, value: Value) anyerror!?Observation {
    const obj = switch (value) {
        .object => |o| o,
        else => return null,
    };
    const id = nonEmpty(obj.get("id")) orelse return null;
    if (!isMemoryId(id)) return null;
    const content = nonEmpty(obj.get("content")) orelse return null;
    const timestamp = nonEmpty(obj.get("timestamp")) orelse return null;
    const relevance = Relevance.parse(nonEmpty(obj.get("relevance")) orelse return null) orelse return null;
    const sources = (try stringArray(alloc, obj.get("sourceEntryIds"))) orelse return null;
    var keep = false;
    defer if (!keep) alloc.free(sources);
    const tokens = tokenCount(obj.get("tokenCount")) orelse return null;
    keep = true;
    return .{
        .id = id,
        .content = content,
        .timestamp = timestamp,
        .relevance = relevance,
        .source_entry_ids = sources,
        .token_count = tokens,
    };
}

/// `isReflection` (`src/om/ledger/types.ts:99-110`): a reflection is a single
/// line — the package rejects `\r`/`\n` in its content.
pub fn parseReflection(alloc: Allocator, value: Value) anyerror!?Reflection {
    const obj = switch (value) {
        .object => |o| o,
        else => return null,
    };
    const id = nonEmpty(obj.get("id")) orelse return null;
    if (!isMemoryId(id)) return null;
    const content = nonEmpty(obj.get("content")) orelse return null;
    if (std.mem.indexOfAny(u8, content, "\r\n") != null) return null;
    const supporting = (try stringArray(alloc, obj.get("supportingObservationIds"))) orelse return null;
    var keep = false;
    defer if (!keep) alloc.free(supporting);
    const tokens = tokenCount(obj.get("tokenCount")) orelse return null;
    keep = true;
    return .{ .id = id, .content = content, .supporting_observation_ids = supporting, .token_count = tokens };
}

/// What `foldLedger` yields (`src/om/ledger/fold.ts:22-38`).
pub const Folded = struct {
    alloc: Allocator,
    observations: []Observation = &.{},
    reflections: []Reflection = &.{},
    dropped_ids: []const []const u8 = &.{},
    active_observations: []Observation = &.{},

    pub fn deinit(self: *Folded, alloc: Allocator) void {
        for (self.observations) |o| alloc.free(o.source_entry_ids);
        alloc.free(self.observations);
        for (self.reflections) |r| alloc.free(r.supporting_observation_ids);
        alloc.free(self.reflections);
        alloc.free(self.dropped_ids);
        alloc.free(self.active_observations);
        self.* = undefined;
    }

    /// `activeObservations` (`src/om/ledger/fold.ts:31`).
    pub fn active(self: *const Folded) []const Observation {
        return self.active_observations;
    }

    pub fn isDropped(self: *const Folded, id: []const u8) bool {
        for (self.dropped_ids) |dropped| if (std.mem.eql(u8, dropped, id)) return true;
        return false;
    }
};

fn customTypeOf(entry: *const pi.Entry) ?[]const u8 {
    if (entry.kind != .custom) return null;
    return entry.customType();
}

fn coversUpTo(value: Value) bool {
    const obj = switch (value) {
        .object => |o| o,
        else => return false,
    };
    return nonEmpty(obj.get("coversUpToId")) != null;
}

fn dataItems(value: Value, key: []const u8) ?[]const Value {
    const obj = switch (value) {
        .object => |o| o,
        else => return null,
    };
    const field = obj.get(key) orelse return null;
    return switch (field) {
        .array => |a| a.items,
        else => null,
    };
}

/// `foldLedger` (`src/om/ledger/fold.ts:65-140`): first valid record wins,
/// drops are tombstones retained even for an unknown id.
pub fn fold(alloc: Allocator, entries: []const pi.Entry) anyerror!Folded {
    var observations: std.ArrayList(Observation) = .empty;
    errdefer {
        for (observations.items) |o| alloc.free(o.source_entry_ids);
        observations.deinit(alloc);
    }
    var reflections: std.ArrayList(Reflection) = .empty;
    errdefer {
        for (reflections.items) |r| alloc.free(r.supporting_observation_ids);
        reflections.deinit(alloc);
    }
    var dropped: std.ArrayList([]const u8) = .empty;
    errdefer dropped.deinit(alloc);

    for (entries) |*entry| {
        const custom_type = customTypeOf(entry) orelse continue;
        const data = entry.field("data") orelse continue;
        if (std.mem.eql(u8, custom_type, om_observations_recorded)) {
            if (!coversUpTo(data)) continue;
            const list = dataItems(data, "observations") orelse continue;
            if (list.len == 0) continue;
            var parsed: std.ArrayList(Observation) = .empty;
            // Items before `moved` were handed off (kept or freed); the rest
            // are still owned here, on every exit path (lesser2 green2 leak).
            var moved: usize = 0;
            defer {
                for (parsed.items[moved..]) |o| alloc.free(o.source_entry_ids);
                parsed.deinit(alloc);
            }
            var valid = true;
            for (list) |item| {
                const observation = (try parseObservation(alloc, item)) orelse {
                    valid = false;
                    break;
                };
                parsed.append(alloc, observation) catch |err| {
                    alloc.free(observation.source_entry_ids);
                    return err;
                };
            }
            if (!valid) continue;
            for (parsed.items) |observation| {
                moved += 1;
                var seen = false;
                for (observations.items) |existing| {
                    if (std.mem.eql(u8, existing.id, observation.id)) seen = true;
                }
                if (seen) {
                    alloc.free(observation.source_entry_ids);
                    continue;
                }
                observations.append(alloc, observation) catch |err| {
                    alloc.free(observation.source_entry_ids);
                    return err;
                };
            }
            continue;
        }
        if (std.mem.eql(u8, custom_type, om_reflections_recorded)) {
            if (!coversUpTo(data)) continue;
            const list = dataItems(data, "reflections") orelse continue;
            if (list.len == 0) continue;
            var parsed: std.ArrayList(Reflection) = .empty;
            var moved: usize = 0;
            defer {
                for (parsed.items[moved..]) |r| alloc.free(r.supporting_observation_ids);
                parsed.deinit(alloc);
            }
            var valid = true;
            for (list) |item| {
                const reflection = (try parseReflection(alloc, item)) orelse {
                    valid = false;
                    break;
                };
                parsed.append(alloc, reflection) catch |err| {
                    alloc.free(reflection.supporting_observation_ids);
                    return err;
                };
            }
            if (!valid) continue;
            for (parsed.items) |reflection| {
                moved += 1;
                var seen = false;
                for (reflections.items) |existing| {
                    if (std.mem.eql(u8, existing.id, reflection.id)) seen = true;
                }
                if (seen) {
                    alloc.free(reflection.supporting_observation_ids);
                    continue;
                }
                reflections.append(alloc, reflection) catch |err| {
                    alloc.free(reflection.supporting_observation_ids);
                    return err;
                };
            }
            continue;
        }
        if (std.mem.eql(u8, custom_type, om_observations_dropped)) {
            if (!coversUpTo(data)) continue;
            const ids = (try stringArray(alloc, dataObject(data).get("observationIds"))) orelse continue;
            defer alloc.free(ids);
            for (ids) |id| {
                var seen = false;
                for (dropped.items) |existing| if (std.mem.eql(u8, existing, id)) {
                    seen = true;
                };
                if (!seen) try dropped.append(alloc, id);
            }
        }
    }

    var active: std.ArrayList(Observation) = .empty;
    errdefer active.deinit(alloc);
    for (observations.items) |observation| {
        var dropped_away = false;
        for (dropped.items) |id| if (std.mem.eql(u8, id, observation.id)) {
            dropped_away = true;
        };
        if (!dropped_away) try active.append(alloc, observation);
    }
    // Assemble with `Folded.deinit` as the owner so a late toOwnedSlice
    // failure frees the slices already moved out of the lists.
    var result: Folded = .{ .alloc = alloc };
    errdefer result.deinit(alloc);
    result.observations = try observations.toOwnedSlice(alloc);
    result.reflections = try reflections.toOwnedSlice(alloc);
    result.dropped_ids = try dropped.toOwnedSlice(alloc);
    result.active_observations = try active.toOwnedSlice(alloc);
    return result;
}

fn dataObject(value: Value) std.json.ObjectMap {
    return switch (value) {
        .object => |o| o,
        else => .empty,
    };
}

// ---------------------------------------------------------------------------
// Session reading: the package's `loadAllMessages` and `renderMessage`.
// ---------------------------------------------------------------------------

pub const Scope = enum { lineage, all };
pub const Mode = enum { hybrid, file, touched };

/// A recall call's arguments (`src/tools/recall.ts:428-455`).
pub const Params = struct {
    query: ?[]const u8 = null,
    expand: []const i64 = &.{},
    page: i64 = 1,
    scope: Scope = .lineage,
    mode: Mode = .hybrid,
};

/// What the runtime hands the tool: the session file's bytes, re-read by the
/// run before each call the way the package reads its session file each time.
pub const Session = struct {
    /// The Pi session JSONL. Null when the run has no session file.
    bytes: ?[]const u8 = null,
    /// `ctx.cwd`, which `shortPath` shortens against (`src/core/format-recall.ts:26`).
    cwd: []const u8 = "",
    /// `recallResponseMaxChars` (`src/core/recall-budget.ts:17`).
    recall_response_max_chars: usize = default_recall_response_max_chars,
    /// When set, the handler asks for the session file as it is now before it
    /// answers: the package re-reads the file on every call
    /// (`src/core/load-messages.ts:88-140`). The returned bytes are owned by
    /// the handler and freed after the answer.
    loader: ?Loader = null,

    pub const Loader = struct {
        context: ?*const anyopaque = null,
        load_fn: *const fn (context: ?*const anyopaque, alloc: Allocator) anyerror!?[]u8,

        pub fn load(self: Loader, alloc: Allocator) anyerror!?[]u8 {
            return self.load_fn(self.context, alloc);
        }
    };
};

/// One file operation of an entry (`FileMatch`'s path and tool name,
/// `src/core/search-entries.ts:24-32`).
pub const FileRef = struct { path: []const u8, tool_name: []const u8 };

/// `RenderedEntry` (`src/core/render-entries.ts:16-22`), plus the unclipped body.
pub const Rendered = struct {
    index: usize,
    id: []const u8,
    role: []const u8,
    summary: []u8,
    full: []u8,
    /// The searchable text of the entry (`fullText`,
    /// `src/core/search-entries.ts:...`): the transcript text and the tool
    /// call arguments.
    text: ?[]u8 = null,
    /// The file content of the entry (`toolCallArgsText`,
    /// `src/core/content.ts:86-124`), what `mode:file` searches.
    file_text: ?[]u8 = null,
    /// The session entry, so the search can read its tool calls.
    entry: ?*const pi.Entry = null,
    files: []const FileRef = &.{},
    /// The entry's own timestamp text, for `Sources:` rendering.
    timestamp: []const u8 = "",

    fn deinit(self: *const Rendered, alloc: Allocator) void {
        alloc.free(self.summary);
        alloc.free(self.full);
        if (self.text) |text| alloc.free(text);
        if (self.file_text) |text| alloc.free(text);
        alloc.free(self.files);
    }
};

pub const RenderedList = struct {
    items: []Rendered = &.{},
    alloc: Allocator,

    pub fn deinit(self: *RenderedList) void {
        for (self.items) |*item| item.deinit(self.alloc);
        self.alloc.free(self.items);
        self.* = undefined;
    }
};

fn clip(text: []const u8, max: usize) []const u8 {
    if (text.len <= max) return text;
    const cut = std.mem.lastIndexOfScalar(u8, text[0..max], ' ') orelse max;
    const end = if (cut > max * 6 / 10) cut else max;
    return text[0..end];
}

/// `textOf` (`src/core/content.ts:58-61`): the `text` parts of a message body.
fn textOf(alloc: Allocator, content: ?std.json.Array) anyerror![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    const array = content orelse return out.toOwnedSlice();
    var first = true;
    for (array.items) |part| {
        const obj = switch (part) {
            .object => |o| o,
            else => continue,
        };
        const kind = jsonString(obj.get("type")) orelse continue;
        if (!std.mem.eql(u8, kind, "text")) continue;
        const text = jsonString(obj.get("text")) orelse continue;
        if (!first) try out.writer.writeByte('\n');
        try out.writer.writeAll(text);
        first = false;
    }
    return out.toOwnedSlice();
}

/// `PATH_KEYS` (`src/core/tool-args.ts:2`): the path-like argument keys, in
/// the package's order. pz keeps `filename` as a last resort.
const path_keys = [_][]const u8{ "path", "file_path", "filePath", "file" };

fn pathOf(call: std.json.ObjectMap) ?[]const u8 {
    const args = call.get("arguments") orelse return null;
    const obj = switch (args) {
        .object => |o| o,
        else => return null,
    };
    if (argsPath(obj)) |path| return path;
    // pz's own fallback: a tool that names the file it touches.
    if (jsonString(obj.get("filename"))) |path| if (path.len > 0) return path;
    return null;
}

/// `extractPath` (`src/core/tool-args.ts:4-9`): the first path-like argument.
fn argsPath(args: std.json.ObjectMap) ?[]const u8 {
    for (path_keys) |key| {
        if (args.get(key)) |value| {
            if (value == .string) return value.string;
        }
    }
    return null;
}

fn toolNameOf(call: std.json.ObjectMap) []const u8 {
    return jsonString(call.get("name")) orelse "tool";
}

/// `toolCalls` (`src/core/render-entries.ts:24-31`): `name(path)` pairs. pz
/// names the one argument every file tool carries and writes `{}` otherwise.
fn toolCallsText(alloc: Allocator, content: ?std.json.Array) anyerror![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    const array = content orelse return out.toOwnedSlice();
    var first = true;
    for (array.items) |part| {
        const obj = switch (part) {
            .object => |o| o,
            else => continue,
        };
        const kind = jsonString(obj.get("type")) orelse continue;
        if (!std.mem.eql(u8, kind, "toolCall")) continue;
        const name = toolNameOf(obj);
        if (!first) try out.writer.writeAll(", ");
        if (pathOf(obj)) |path| {
            try out.writer.print("{s}({s})", .{ name, path });
        } else {
            try out.writer.print("{s}({{}})", .{name});
        }
        first = false;
    }
    return out.toOwnedSlice();
}

fn filesOf(alloc: Allocator, content: ?std.json.Array) anyerror![]const FileRef {
    var out: std.ArrayList(FileRef) = .empty;
    errdefer out.deinit(alloc);
    const array = content orelse return out.toOwnedSlice(alloc);
    for (array.items) |part| {
        const obj = switch (part) {
            .object => |o| o,
            else => continue,
        };
        const kind = jsonString(obj.get("type")) orelse continue;
        if (!std.mem.eql(u8, kind, "toolCall")) continue;
        if (pathOf(obj)) |path| try out.append(alloc, .{ .path = path, .tool_name = toolNameOf(obj) });
    }
    return out.toOwnedSlice(alloc);
}

/// `renderMessage` (`src/core/render-entries.ts:38-96`).
fn renderOne(alloc: Allocator, entry: *const pi.Entry, index: usize) anyerror!?Rendered {
    if (entry.excludedBash()) return null;
    const message = entry.messageObject() orelse return null;
    const role = jsonString(message.get("role")) orelse return null;
    const content = entry.messageContent();
    const id = entry.id() orelse "";
    const timestamp = entry.timestamp() orelse "";
    if (std.mem.eql(u8, role, "user")) {
        const full = try textOf(alloc, content);
        errdefer alloc.free(full);
        const text = try searchableText(alloc, entry, message, content);
        errdefer alloc.free(text);
        const file_text = try toolCallArgsText(alloc, content);
        errdefer alloc.free(file_text);
        return .{ .index = index, .id = id, .role = "user", .summary = try alloc.dupe(u8, clip(full, 300)), .full = full, .text = text, .file_text = file_text, .entry = entry, .timestamp = timestamp };
    }
    if (std.mem.eql(u8, role, "toolResult")) {
        const body = try textOf(alloc, content);
        defer alloc.free(body);
        const tool_name_local = jsonString(message.get("toolName")) orelse "";
        const is_error = switch (message.get("isError") orelse Value{ .bool = false }) {
            .bool => |b| b,
            else => false,
        };
        const summary = try std.fmt.allocPrint(alloc, "{s}[{s}] {s}", .{ if (is_error) "ERROR " else "", tool_name_local, clip(body, 200) });
        errdefer alloc.free(summary);
        const full = try std.fmt.allocPrint(alloc, "{s}[{s}] {s}", .{ if (is_error) "ERROR " else "", tool_name_local, body });
        errdefer alloc.free(full);
        const text = try searchableText(alloc, entry, message, content);
        errdefer alloc.free(text);
        const file_text = try toolCallArgsText(alloc, content);
        errdefer alloc.free(file_text);
        return .{ .index = index, .id = id, .role = "tool_result", .summary = summary, .full = full, .text = text, .file_text = file_text, .entry = entry, .timestamp = timestamp };
    }
    if (std.mem.eql(u8, role, "bashExecution")) {
        const command = jsonString(message.get("command")) orelse "";
        const output = jsonString(message.get("output")) orelse "";
        const full = try std.fmt.allocPrint(alloc, "$ {s}\n{s}", .{ command, output });
        errdefer alloc.free(full);
        // `fullText` (`src/core/search-entries.ts:...`): the command and its
        // output.
        const text = try std.fmt.allocPrint(alloc, "{s} {s}", .{ command, output });
        errdefer alloc.free(text);
        const file_text = try toolCallArgsText(alloc, content);
        errdefer alloc.free(file_text);
        return .{ .index = index, .id = id, .role = "bash", .summary = try alloc.dupe(u8, clip(full, 300)), .full = full, .text = text, .file_text = file_text, .entry = entry, .timestamp = timestamp };
    }
    const body = try textOf(alloc, content);
    defer alloc.free(body);
    const calls = try toolCallsText(alloc, content);
    defer alloc.free(calls);
    const full = if (calls.len > 0)
        try std.fmt.allocPrint(alloc, "{s}\n{s}", .{ calls, body })
    else
        try alloc.dupe(u8, body);
    errdefer alloc.free(full);
    const summary = try alloc.dupe(u8, clip(full, 300));
    errdefer alloc.free(summary);
    const files = try filesOf(alloc, content);
    const text = try searchableText(alloc, entry, message, content);
    errdefer alloc.free(text);
    const file_text = try toolCallArgsText(alloc, content);
    errdefer alloc.free(file_text);
    return .{ .index = index, .id = id, .role = "assistant", .summary = summary, .full = full, .text = text, .file_text = file_text, .entry = entry, .files = files, .timestamp = timestamp };
}

/// `fullText` (`src/core/search-entries.ts:...`): the transcript text and
/// the tool call arguments, the text a search reads.
fn searchableText(alloc: Allocator, entry: *const pi.Entry, message: std.json.ObjectMap, content: ?std.json.Array) anyerror![]u8 {
    _ = entry;
    // A tool result of the `recall` tool is the search's own output: the
    // package does not index it.
    if (jsonString(message.get("role"))) |role| {
        if (std.mem.eql(u8, role, "toolResult")) {
            const tool_name_local = jsonString(message.get("toolName")) orelse "";
            if (std.ascii.eqlIgnoreCase(tool_name_local, "recall")) return alloc.dupe(u8, "");
        }
    }
    const text = try textOf(alloc, content);
    errdefer alloc.free(text);
    const args = try searchableToolCallArgs(alloc, content);
    defer alloc.free(args);
    if (args.len == 0) return text;
    const out = try std.mem.concat(alloc, u8, &.{ text, "\n", args });
    alloc.free(text);
    return out;
}

/// `searchableToolCallArgs` (`src/core/search-entries.ts:...`): the scalar
/// arguments of the tool calls, without the `recall` tool's own.
fn searchableToolCallArgs(alloc: Allocator, content: ?std.json.Array) anyerror![]u8 {
    const array = content orelse return alloc.dupe(u8, "");
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    var first = true;
    for (array.items) |part| {
        const obj = switch (part) {
            .object => |o| o,
            else => continue,
        };
        const kind = jsonString(obj.get("type")) orelse continue;
        if (!std.mem.eql(u8, kind, "toolCall")) continue;
        const name = toolNameOf(obj);
        if (std.ascii.eqlIgnoreCase(name, "recall")) continue;
        const args = switch (obj.get("arguments") orelse continue) {
            .object => |o| o,
            else => continue,
        };
        const text = try extractToolCallArgsText(alloc, args);
        defer alloc.free(text);
        if (text.len == 0) continue;
        if (!first) try out.writer.writeByte('\n');
        try out.writer.writeAll(text);
        first = false;
    }
    // `clip` (`src/core/content.ts:5-15`): the arguments are budgeted.
    const raw = try out.toOwnedSlice();
    defer alloc.free(raw);
    return alloc.dupe(u8, clip(raw, tool_args_budget));
}

/// `extractToolCallArgsText` (`src/core/content.ts:126-141`): the scalar
/// values of a tool call's arguments.
fn extractToolCallArgsText(alloc: Allocator, args: std.json.ObjectMap) anyerror![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    var first = true;
    var it = args.iterator();
    while (it.next()) |entry| {
        switch (entry.value_ptr.*) {
            .string => |text| {
                if (!first) try out.writer.writeByte('\n');
                try out.writer.writeAll(text);
                first = false;
            },
            .array => |items| {
                for (items.items) |item| switch (item) {
                    .string => |text| {
                        if (!first) try out.writer.writeByte('\n');
                        try out.writer.writeAll(text);
                        first = false;
                    },
                    .object => |obj| {
                        var nested = obj.iterator();
                        while (nested.next()) |field| switch (field.value_ptr.*) {
                            .string => |text| {
                                if (!first) try out.writer.writeByte('\n');
                                try out.writer.writeAll(text);
                                first = false;
                            },
                            else => {},
                        };
                    },
                    else => {},
                };
            },
            else => {},
        }
    }
    return out.toOwnedSlice();
}

/// `toolCallArgsText` (`src/core/content.ts:86-124`): the content of the
/// content-bearing tool calls, which is what `mode:file` searches.
fn toolCallArgsText(alloc: Allocator, content: ?std.json.Array) anyerror![]u8 {
    const array = content orelse return alloc.dupe(u8, "");
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    var first = true;
    for (array.items) |part| {
        const obj = switch (part) {
            .object => |o| o,
            else => continue,
        };
        const kind = jsonString(obj.get("type")) orelse continue;
        if (!std.mem.eql(u8, kind, "toolCall")) continue;
        const args = switch (obj.get("arguments") orelse continue) {
            .object => |o| o,
            else => continue,
        };
        if (!isContentBearing(args)) continue;
        var extracted: std.Io.Writer.Allocating = .init(alloc);
        defer extracted.deinit();
        if (jsonString(args.get("content"))) |content_text| {
            try extracted.writer.print("{s}\n", .{content_text[0..@min(content_text.len, tool_call_args_bytes)]});
        }
        if (args.get("edits")) |value| {
            if (value == .array) {
                for (value.array.items) |edit| {
                    if (extracted.writer.end > tool_call_args_bytes) break;
                    const edit_obj = switch (edit) {
                        .object => |o| o,
                        else => continue,
                    };
                    if (jsonString(edit_obj.get("oldText"))) |old| {
                        try extracted.writer.print("{s}\n", .{old[0..@min(old.len, tool_call_args_bytes / 2)]});
                    }
                    if (extracted.writer.end > tool_call_args_bytes) break;
                    if (jsonString(edit_obj.get("newText"))) |new| {
                        try extracted.writer.print("{s}\n", .{new[0..@min(new.len, tool_call_args_bytes / 2)]});
                    }
                }
            }
        }
        if (args.get("edits") == null) {
            if (jsonString(args.get("oldText"))) |old| {
                try extracted.writer.print("{s}\n", .{old[0..@min(old.len, tool_call_args_bytes)]});
            }
            if (jsonString(args.get("newText"))) |new| {
                try extracted.writer.print("{s}\n", .{new[0..@min(new.len, tool_call_args_bytes)]});
            }
        }
        const text = try extracted.toOwnedSlice();
        defer alloc.free(text);
        if (text.len == 0) continue;
        if (!first) try out.writer.writeByte('\n');
        try out.writer.writeAll(text[0..@min(text.len, tool_call_args_bytes)]);
        first = false;
    }
    return out.toOwnedSlice();
}

/// `loadAllMessages` (`src/core/load-messages.ts:88-140`): every persisted
/// `type: "message"` entry is numbered in file order; an entry the active
/// lineage does not hold keeps its global index but is not rendered.
pub fn renderSession(alloc: Allocator, entries: []const *const pi.Entry, allowed: ?[]const []const u8) anyerror!RenderedList {
    var out: std.ArrayList(Rendered) = .empty;
    errdefer {
        for (out.items) |*item| item.deinit(alloc);
        out.deinit(alloc);
    }
    var message_index: usize = 0;
    for (entries) |entry| {
        if (entry.kind != .message or entry.messageObject() == null) continue;
        const index = message_index;
        message_index += 1;
        if (allowed) |ids| {
            var found = false;
            const id = entry.id() orelse "";
            for (ids) |allowed_id| if (std.mem.eql(u8, allowed_id, id)) {
                found = true;
            };
            if (!found) continue;
        }
        const item = (try renderOne(alloc, entry, index)) orelse continue;
        // A failed append leaves `item` unowned (lesser2 green3 recall leak,
        // fail_index 15/59: summary/full/text).
        out.append(alloc, item) catch |err| {
            item.deinit(alloc);
            return err;
        };
    }
    return .{ .items = try out.toOwnedSlice(alloc), .alloc = alloc };
}

/// The active lineage (`getActiveLineageEntryIds`, `src/core/lineage.ts`): the
/// leaf's parent chain. pz writes linear sessions, so a file whose entries carry
/// no parent chain is its own lineage.
fn lineageIds(alloc: Allocator, session: *const pi.Session) anyerror!?[]const []const u8 {
    const entries = session.entries.items;
    if (entries.len == 0) return null;
    for (entries[1..]) |*entry| {
        if (entry.parentId() == null) return null;
    }
    var ids: std.ArrayList([]const u8) = .empty;
    errdefer ids.deinit(alloc);
    var cursor: ?[]const u8 = entries[entries.len - 1].id();
    while (cursor) |id| {
        const entry = session.findEntry(id) orelse break;
        try ids.append(alloc, id);
        cursor = entry.parentId();
    }
    reverse([]const u8, ids.items);
    return try ids.toOwnedSlice(alloc);
}

fn reverse(comptime T: type, items: []T) void {
    var i: usize = 0;
    var j: usize = items.len;
    while (i + 1 < j) : (i += 1) {
        j -= 1;
        const tmp = items[i];
        items[i] = items[j];
        items[j] = tmp;
    }
}

const Branch = struct { entries: []const *const pi.Entry, lineage: ?[]const []const u8 };

fn branchEntries(alloc: Allocator, session: *const pi.Session, scope: Scope) anyerror!Branch {
    var out: std.ArrayList(*const pi.Entry) = .empty;
    errdefer out.deinit(alloc);
    const lineage = if (scope == .lineage) try lineageIds(alloc, session) else null;
    for (session.entries.items) |*entry| {
        if (lineage) |ids| {
            var found = false;
            const id = entry.id() orelse "";
            for (ids) |allowed| if (std.mem.eql(u8, allowed, id)) {
                found = true;
            };
            if (!found) continue;
        }
        try out.append(alloc, entry);
    }
    return .{ .entries = try out.toOwnedSlice(alloc), .lineage = lineage };
}

// ---------------------------------------------------------------------------
// Search: `src/core/search-entries.ts`.
// ---------------------------------------------------------------------------

/// `FileMatch` (`src/core/search-entries.ts:24-32`): one file a hit touched.
pub const FileMatch = struct {
    /// The tool that wrote the file (`write`, `edit`, `hex_edit`).
    tool_name: []const u8,
    /// The path from the tool call arguments.
    path: []const u8,
    /// The number of lines that matched the query.
    line_count: usize,
    /// The first matching line, owned by the hit.
    snippet: ?[]u8 = null,
};

/// `SearchHit`'s renderable half (`src/core/search-entries.ts:59-70`).
pub const SearchHit = struct {
    rendered: *const Rendered,
    snippet: ?[]u8 = null,
    /// `matchCount`: how many query terms the entry matched.
    match_count: usize = 0,
    /// `fileMatches`: the per-file match indicators.
    file_matches: ?[]FileMatch = null,
    /// The expanded body, when `expand` named this index
    /// (`clipExpandedEntry`, `src/tools/recall.ts:41-48`).
    override: ?[]u8 = null,

    fn deinit(self: *const SearchHit, alloc: Allocator) void {
        if (self.snippet) |snippet| alloc.free(snippet);
        if (self.file_matches) |matches| {
            for (matches) |fm| {
                if (fm.snippet) |line| alloc.free(line);
            }
            alloc.free(matches);
        }
        if (self.override) |body| alloc.free(body);
    }
};

pub const Hits = struct {
    items: []SearchHit = &.{},
    /// `totalBeforeCap` (`src/core/search-entries.ts`): the real number of
    /// matches before the hard cap.
    total_before_cap: usize = 0,
    truncated: bool = false,
    alloc: Allocator,

    pub fn deinit(self: *Hits) void {
        for (self.items) |*hit| hit.deinit(self.alloc);
        self.alloc.free(self.items);
        self.* = undefined;
    }
};

/// `SEARCH_RESULT_CAP` (`src/core/search-entries.ts:496`): the hard cap on
/// the matches one search returns.
pub const max_matches: usize = 50;

/// `BM25_RELATIVE_FLOOR` (`src/core/search-entries.ts:495`): with two terms
/// or more, a hit below this share of the best score is dropped.
pub const bm25_relative_floor: f64 = 0.2;

/// `BM25_K` (`src/core/search-entries.ts:...`).
const bm25_k: f64 = 1.2;
/// `BM25_B` (`src/core/search-entries.ts:...`).
const bm25_b: f64 = 0.75;
/// `BM25_DELTA` (`src/core/search-entries.ts:...`): the BM25+ floor.
const bm25_delta: f64 = 0.5;

/// `SNIPPET_LINE_MAX` (`src/core/search-entries.ts:...`): the longest line a
/// snippet keeps.
pub const snippet_line_max: usize = 1000;

/// `TOOL_ARGS_BUDGET` (`src/core/search-entries.ts:...`): the tool call
/// arguments a haystack carries.
const tool_args_budget: usize = 2000;

/// `toolCallArgsText`'s per-call cap (`src/core/content.ts:86`).
const tool_call_args_bytes: usize = 10_240;

/// `escapeRegex` (`src/core/search-entries.ts:62`): the metacharacters a
/// literal term escapes.
fn escapeRegexLiteral(alloc: Allocator, term: []const u8) anyerror![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    for (term) |c| {
        switch (c) {
            '.', '*', '+', '?', '^', '$', '{', '}', '(', ')', '|', '[', ']', '\\' => {
                try out.writer.writeByte('\\');
                try out.writer.writeByte(c);
            },
            else => try out.writer.writeByte(c),
        }
    }
    return out.toOwnedSlice();
}

/// `REGEX_TERM_HINT` (`src/core/search-entries.ts:83`): the operators that
/// make a term a pattern. A dot is deliberately not one of them: a file
/// name and a version are prose, not patterns.
fn hasRegexHint(term: []const u8) bool {
    for (term) |c| {
        switch (c) {
            '|', '*', '+', '?', '{', '}', '(', ')', '[', ']', '\\', '^', '$' => return true,
            else => {},
        }
    }
    return false;
}

/// A query term with its matcher (`CompiledTerm`,
/// `src/core/search-entries.ts:107-110`).
const Term = struct {
    /// The term, borrowed from the query.
    term: []const u8,
    /// The matcher.
    pattern: regex.Pattern,
    /// `RegExp.source`: what the snippet matcher joins.
    source: []u8,
    alloc: Allocator,

    fn deinit(self: *Term) void {
        self.pattern.deinit();
        self.alloc.free(self.source);
    }
};

/// `compileTerm` (`src/core/search-entries.ts:98-99`): a term with an
/// operator is a pattern, and an invalid pattern falls back to the escaped
/// literal; a plain term matches literally, so `observer.ts` never matches
/// `observerXts`. It never throws.
fn compileTerm(alloc: Allocator, term: []const u8) anyerror!Term {
    if (hasRegexHint(term)) {
        if (regex.compile(alloc, term, true)) |compiled_pattern| {
            var pattern = compiled_pattern;
            errdefer pattern.deinit();
            const source = try alloc.dupe(u8, term);
            return .{ .term = term, .pattern = pattern, .source = source, .alloc = alloc };
        } else |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidPattern => {},
        }
    }
    const literal = try escapeRegexLiteral(alloc, term);
    errdefer alloc.free(literal);
    const pattern = regex.compile(alloc, literal, true) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidPattern => return error.OutOfMemory,
    };
    return .{ .term = term, .pattern = pattern, .source = literal, .alloc = alloc };
}

fn appendTerm(alloc: Allocator, list: *std.ArrayList(Term), text: []const u8) anyerror!void {
    var term = try compileTerm(alloc, text);
    list.append(alloc, term) catch |err| {
        term.deinit();
        return err;
    };
}

/// The terms' sources joined into one alternation (`snippetRegex`,
/// `src/core/search-entries.ts:113-116`). Caller frees.
fn joinSources(alloc: Allocator, terms: []const Term, separator: []const u8) anyerror![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    for (terms, 0..) |term, i| {
        if (i != 0) try out.writer.writeAll(separator);
        try out.writer.writeAll(term.source);
    }
    return out.toOwnedSlice();
}

/// The package's stopwords (`src/core/search-entries.ts:132-...`).
fn isStopword(term: []const u8) bool {
    const stopwords = [_][]const u8{
        "the",   "a",       "an",    "is",    "are",  "was",     "were",   "be",      "been",  "being",
        "have",  "has",     "had",   "do",    "does", "did",     "will",   "would",   "could", "should",
        "may",   "might",   "can",   "shall", "of",   "in",      "to",     "for",     "with",  "on",
        "at",    "from",    "by",    "as",    "into", "through", "during", "before",  "after", "above",
        "below", "between", "out",   "off",   "over", "under",   "again",  "further", "then",  "once",
        "here",  "there",   "when",  "where", "why",  "how",     "all",    "both",    "each",  "few",
        "more",  "most",    "other", "some",  "such", "no",      "nor",    "not",     "only",  "own",
        "same",  "so",      "than",  "too",   "very", "just",    "about",  "it",      "its",   "that",
        "this",  "what",    "which", "who",   "whom", "these",   "those",
    };
    for (stopwords) |word| {
        if (std.ascii.eqlIgnoreCase(word, term)) return true;
    }
    return false;
}

/// `filterStopwords` (`src/core/search-entries.ts:...`): the stopwords go,
/// unless that would leave nothing at all. Caller frees.
fn filterStopwords(alloc: Allocator, terms: []const []const u8) anyerror![]const []const u8 {
    var meaningful: std.ArrayList([]const u8) = .empty;
    errdefer meaningful.deinit(alloc);
    for (terms) |term| {
        if (isStopword(term)) continue;
        if (term.len <= 1) continue;
        try meaningful.append(alloc, term);
    }
    if (meaningful.items.len == 0) return alloc.dupe([]const u8, terms);
    return meaningful.toOwnedSlice(alloc);
}

/// `text.split(/\s+/).length`: the number of parts, the empty ones the
/// leading and trailing whitespace leave behind included.
fn wordCount(text: []const u8) usize {
    var parts: usize = 1;
    var i: usize = 0;
    while (i < text.len) {
        if (!std.ascii.isWhitespace(text[i])) {
            i += 1;
            continue;
        }
        parts += 1;
        while (i < text.len and std.ascii.isWhitespace(text[i])) i += 1;
    }
    return parts;
}

/// The BM25 context (`buildBM25Context`, `src/core/search-entries.ts:...`).
const Bm25Context = struct {
    /// The number of documents.
    n: usize,
    /// The average document length, in words.
    avg_dl: f64,
    /// The document frequency of every term.
    df: std.StringHashMapUnmanaged(usize) = .empty,
};

fn buildBm25Context(alloc: Allocator, docs: []const []u8, terms: []const Term) anyerror!Bm25Context {
    var ctx: Bm25Context = .{ .n = docs.len, .avg_dl = 0 };
    errdefer ctx.df.deinit(alloc);
    var total_len: f64 = 0;
    for (docs) |doc| {
        total_len += @floatFromInt(wordCount(doc));
        for (terms) |term| {
            if (!term.pattern.matches(doc)) continue;
            const entry = try ctx.df.getOrPut(alloc, term.term);
            if (!entry.found_existing) entry.value_ptr.* = 0;
            entry.value_ptr.* += 1;
        }
    }
    ctx.avg_dl = total_len / @as(f64, @floatFromInt(@max(docs.len, 1)));
    return ctx;
}

/// `bm25Score` (`src/core/search-entries.ts:...`): the BM25+ score of one
/// document.
fn bm25Score(doc: []const u8, terms: []const Term, ctx: *const Bm25Context) f64 {
    const dl = @as(f64, @floatFromInt(wordCount(doc)));
    var score: f64 = 0;
    for (terms) |term| {
        const tf = @as(f64, @floatFromInt(term.pattern.count(doc)));
        if (tf == 0) continue;
        const doc_freq = @as(f64, @floatFromInt(ctx.df.get(term.term) orelse 0));
        const n = @as(f64, @floatFromInt(ctx.n));
        const idf = @log((n - doc_freq + 0.5) / (doc_freq + 0.5) + 1.0);
        const tf_norm = (tf * (bm25_k + 1.0)) /
            (tf + bm25_k * (1.0 - bm25_b + (bm25_b * dl) / @max(ctx.avg_dl, 1.0)));
        score += idf * (tf_norm + bm25_delta);
    }
    return score;
}

/// `clipSnippetLine` (`src/core/search-entries.ts:...`): a long line keeps
/// the window around its match.
fn clipSnippetLine(alloc: Allocator, line: []const u8, matcher: ?*const regex.Pattern) anyerror![]u8 {
    if (line.len <= snippet_line_max) return alloc.dupe(u8, line);
    var trimmed: []const u8 = line[0..snippet_line_max];
    var prefix: []const u8 = "";
    if (matcher) |pattern| {
        if (pattern.find(line)) |match| {
            const radius = (snippet_line_max -| match.end + match.start) / 2;
            const start = match.start -| radius;
            const end = @min(line.len, match.end + radius);
            prefix = if (start > 0) "… " else "";
            trimmed = line[start..end];
        }
    }
    return std.fmt.allocPrint(alloc, "{s}{s} … [truncated]", .{ prefix, trimmed });
}

/// `lineSnippet` (`src/core/search-entries.ts:...`): the lines around the
/// first match, with the package's markers.
fn lineSnippet(alloc: Allocator, text: []const u8, matcher: *const regex.Pattern, context_lines: usize) anyerror!?[]u8 {
    var lines: std.ArrayList([]const u8) = .empty;
    defer lines.deinit(alloc);
    {
        var it = std.mem.splitScalar(u8, text, '\n');
        while (it.next()) |line| try lines.append(alloc, line);
    }
    var match_index: ?usize = null;
    for (lines.items, 0..) |line, i| {
        if (matcher.matches(line)) {
            match_index = i;
            break;
        }
    }
    const found = match_index orelse return null;
    const start = found -| context_lines;
    const end = @min(lines.items.len, found + context_lines + 1);
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    if (start > 0) try out.writer.print("...({d} lines above)", .{start});
    for (lines.items[start..end], 0..) |line, i| {
        if (i != 0 or start > 0) try out.writer.writeByte('\n');
        const clipped = try clipSnippetLine(alloc, line, if (i == found - start) matcher else null);
        defer alloc.free(clipped);
        try out.writer.writeAll(clipped);
    }
    if (end < lines.items.len) {
        if (start > 0) try out.writer.writeByte('\n');
        try out.writer.print("...({d} lines below)", .{lines.items.len - end});
    }
    return try out.toOwnedSlice();
}

/// `extractToolCallText` (`src/core/search-entries.ts:...`): the content a
/// content-bearing tool call carries. Caller frees.
fn toolCallText(alloc: Allocator, args: std.json.ObjectMap) anyerror![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    if (args.get("content")) |value| {
        if (value == .string) try out.writer.print("{s}\n", .{value.string});
    }
    if (args.get("edits")) |value| {
        if (value == .array) {
            for (value.array.items) |edit| {
                const obj = switch (edit) {
                    .object => |o| o,
                    else => continue,
                };
                if (jsonString(obj.get("oldText"))) |old| try out.writer.print("{s}\n", .{old});
                if (jsonString(obj.get("newText"))) |new| try out.writer.print("{s}\n", .{new});
            }
        }
    }
    if (args.get("edits") == null) {
        if (jsonString(args.get("oldText"))) |old| try out.writer.print("{s}\n", .{old});
        if (jsonString(args.get("newText"))) |new| try out.writer.print("{s}\n", .{new});
    }
    return out.toOwnedSlice();
}

/// `computeFileMatches` (`src/core/search-entries.ts:...`): the files a hit
/// touched whose content matched the query. Caller frees.
fn computeFileMatches(alloc: Allocator, entry: *const Rendered, matcher: *const regex.Pattern) anyerror!?[]FileMatch {
    const source = entry.entry orelse return null;
    const content = source.messageContent() orelse return null;
    var out: std.ArrayList(FileMatch) = .empty;
    errdefer out.deinit(alloc);
    for (content.items) |part| {
        const obj = switch (part) {
            .object => |o| o,
            else => continue,
        };
        const kind = jsonString(obj.get("type")) orelse continue;
        if (!std.mem.eql(u8, kind, "toolCall")) continue;
        const args = switch (obj.get("arguments") orelse continue) {
            .object => |o| o,
            else => continue,
        };
        if (!isContentBearing(args)) continue;
        const path = argsPath(args) orelse continue;
        const text = try toolCallText(alloc, args);
        defer alloc.free(text);
        if (text.len == 0) continue;
        var line_count: usize = 0;
        var first: ?[]u8 = null;
        errdefer if (first) |line| alloc.free(line);
        var it = std.mem.splitScalar(u8, text, '\n');
        while (it.next()) |line| {
            if (!matcher.matches(line)) continue;
            line_count += 1;
            if (first == null) first = try alloc.dupe(u8, line);
        }
        if (line_count == 0) continue;
        try out.append(alloc, .{
            .tool_name = toolNameOf(obj),
            .path = path,
            .line_count = line_count,
            .snippet = first,
        });
    }
    if (out.items.len == 0) return null;
    return try out.toOwnedSlice(alloc);
}

/// The text of an entry the search reads (`fullText`,
/// `src/core/search-entries.ts:...`).
fn entryText(entry: *const Rendered, mode: Mode) []const u8 {
    return switch (mode) {
        .file => entry.file_text orelse "",
        else => entry.text orelse "",
    };
}

/// `searchEntriesDetailed` (`src/core/search-entries.ts:...`): BM25+ over
/// the session's entries, with the package's regex terms, its snippet, its
/// per-file match indicators, its relative floor and its cap.
pub fn search(alloc: Allocator, rendered: []const Rendered, query: []const u8, mode: Mode) anyerror!Hits {
    const trimmed = std.mem.trim(u8, query, " \t\r\n");
    if (trimmed.len == 0) {
        // `:487`: an empty query is every entry.
        var all: std.ArrayList(SearchHit) = .empty;
        errdefer {
            for (all.items) |*hit| hit.deinit(alloc);
            all.deinit(alloc);
        }
        for (rendered) |*entry| try all.append(alloc, .{ .rendered = entry });
        return .{
            .items = try all.toOwnedSlice(alloc),
            .total_before_cap = rendered.len,
            .truncated = false,
            .alloc = alloc,
        };
    }

    // `rawQuery.split(/\s+/)` (`src/core/search-entries.ts:...`).
    var raw_terms: std.ArrayList([]const u8) = .empty;
    defer raw_terms.deinit(alloc);
    {
        var it = std.mem.tokenizeAny(u8, trimmed, " \t\r\n");
        while (it.next()) |token| try raw_terms.append(alloc, token);
    }
    // Every query is split into terms first: operator-bearing terms stay
    // patterns, plain terms — including dotted file names — match literally.
    const terms = try filterStopwords(alloc, raw_terms.items);
    defer alloc.free(terms);

    var compiled: std.ArrayList(Term) = .empty;
    defer {
        for (compiled.items) |*term| term.deinit();
        compiled.deinit(alloc);
    }
    // A failed append frees the owned term (lesser2 green4 recall leak,
    // fail_index 26/59: pattern program/arena and escaped literal).
    for (terms) |term| try appendTerm(alloc, &compiled, term);

    // The snippet matcher: the terms' sources, joined (`snippetRegex`).
    const snip_source = try joinSources(alloc, compiled.items, "|");
    defer alloc.free(snip_source);
    var snip = try regex.compile(alloc, snip_source, true);
    defer snip.deinit();

    // The file-match matcher: the raw terms, stopwords and all
    // (`computeFileMatches`).
    var raw_compiled: std.ArrayList(Term) = .empty;
    defer {
        for (raw_compiled.items) |*term| term.deinit();
        raw_compiled.deinit(alloc);
    }
    for (raw_terms.items) |term| try appendTerm(alloc, &raw_compiled, term);
    const file_source = try joinSources(alloc, raw_compiled.items, "|");
    defer alloc.free(file_source);
    var file_matcher = try regex.compile(alloc, file_source, true);
    defer file_matcher.deinit();

    // The documents: the role, the text and the files.
    var docs: std.ArrayList([]u8) = .empty;
    defer {
        for (docs.items) |doc| alloc.free(doc);
        docs.deinit(alloc);
    }
    for (rendered) |*entry| {
        const text = entryText(entry, mode);
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        try out.writer.print("{s} {s} ", .{ entry.role, text });
        for (entry.files, 0..) |file, i| {
            if (i != 0) try out.writer.writeByte(' ');
            try out.writer.writeAll(file.path);
        }
        const doc = try out.toOwnedSlice();
        docs.append(alloc, doc) catch |err| {
            alloc.free(doc);
            return err;
        };
    }

    var ctx = try buildBm25Context(alloc, docs.items, compiled.items);
    defer ctx.df.deinit(alloc);

    var scored: std.ArrayList(Scored) = .empty;
    defer scored.deinit(alloc);
    for (rendered, 0..) |_, i| {
        const hay = docs.items[i];
        var matched: usize = 0;
        for (compiled.items) |term| {
            if (term.pattern.matches(hay)) matched += 1;
        }
        if (matched == 0) continue;
        try scored.append(alloc, .{ .index = i, .score = bm25Score(hay, compiled.items, &ctx) });
    }
    // Sort by score, descending. The sort is stable, so equal scores keep the
    // session's order.
    sortScored(scored.items);

    // `applyRelativeFloor` (`src/core/search-entries.ts:...`): with two
    // terms or more, the hits below the floor are dropped.
    var effective_terms: usize = 0;
    for (compiled.items) |term| {
        var seen = false;
        for (compiled.items[0..effective_terms]) |other| {
            if (std.ascii.eqlIgnoreCase(other.term, term.term)) seen = true;
        }
        if (!seen) effective_terms += 1;
    }
    if (effective_terms >= 2 and scored.items.len > 0 and scored.items[0].score > 0) {
        const top = scored.items[0].score;
        var kept: usize = 0;
        for (scored.items) |item| {
            if (item.score < top * bm25_relative_floor) break;
            kept += 1;
        }
        scored.shrinkRetainingCapacity(kept);
    }

    const total_before_cap = scored.items.len;
    const kept = @min(scored.items.len, max_matches);

    var hits: std.ArrayList(SearchHit) = .empty;
    errdefer {
        for (hits.items) |*hit| hit.deinit(alloc);
        hits.deinit(alloc);
    }
    for (scored.items[0..kept]) |item| {
        const entry = &rendered[item.index];
        const text = entryText(entry, mode);
        // `hit` owns the snippet and file matches until appended; any later
        // failure frees both, including the file-match snippets.
        var hit: SearchHit = .{ .rendered = entry };
        errdefer hit.deinit(alloc);
        hit.snippet = try lineSnippet(alloc, text, &snip, 2);
        hit.file_matches = try computeFileMatches(alloc, entry, &file_matcher);
        for (compiled.items) |term| {
            if (term.pattern.matches(docs.items[item.index])) hit.match_count += 1;
        }
        try hits.append(alloc, hit);
    }
    return .{
        .items = try hits.toOwnedSlice(alloc),
        .total_before_cap = total_before_cap,
        .truncated = total_before_cap > kept,
        .alloc = alloc,
    };
}

/// One scored entry of a search (`src/core/search-entries.ts:...`).
const Scored = struct { index: usize, score: f64 };

/// A stable sort by score, descending.
fn sortScored(items: []Scored) void {
    var i: usize = 1;
    while (i < items.len) : (i += 1) {
        const key = items[i];
        var j = i;
        while (j > 0 and key.score > items[j - 1].score) : (j -= 1) {
            items[j] = items[j - 1];
        }
        items[j] = key;
    }
}

/// The first place `needle` appears in `haystack`, ignoring ASCII case.
fn indexOfIgnoreCase(haystack: []const u8, needle: []const u8) ?usize {
    if (needle.len == 0 or haystack.len < needle.len) return null;
    if (needle.len == 1) {
        const want = std.ascii.toLower(needle[0]);
        for (haystack, 0..) |c, i| if (std.ascii.toLower(c) == want) return i;
        return null;
    }
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return i;
    }
    return null;
}

/// The place of the entry with that global index.
fn findRenderedIndex(rendered: []const Rendered, index: usize) ?usize {
    for (rendered, 0..) |entry, i| if (entry.index == index) return i;
    return null;
}

// ---------------------------------------------------------------------------
// Formatting: `src/core/format-recall.ts`.
// ---------------------------------------------------------------------------

/// `shortPath` (`src/core/format-recall.ts:26-38`): an absolute path under
/// the working directory becomes `./relative/path`, a longer one keeps its
/// last three components.
fn shortPath(alloc: Allocator, cwd: []const u8, path: []const u8) anyerror![]u8 {
    var normalized: std.Io.Writer.Allocating = .init(alloc);
    defer normalized.deinit();
    for (path) |c| try normalized.writer.writeByte(if (c == '\\') '/' else c);
    const full = try normalized.toOwnedSlice();
    defer alloc.free(full);
    var cwd_normalized: std.Io.Writer.Allocating = .init(alloc);
    defer cwd_normalized.deinit();
    for (cwd) |c| try cwd_normalized.writer.writeByte(if (c == '\\') '/' else c);
    const base = try cwd_normalized.toOwnedSlice();
    defer alloc.free(base);
    if (base.len > 0 and std.mem.startsWith(u8, full, base) and full.len > base.len and full[base.len] == '/') {
        return std.fmt.allocPrint(alloc, ".{s}", .{full[base.len..]});
    }
    var parts: usize = 1;
    for (full) |c| {
        if (c == '/') parts += 1;
    }
    if (parts <= 3) return alloc.dupe(u8, full);
    var seen: usize = 0;
    var last: usize = 0;
    var i: usize = full.len;
    while (i > 0) : (i -= 1) {
        if (full[i - 1] != '/') continue;
        seen += 1;
        if (seen == 3) {
            last = i;
            break;
        }
    }
    if (last == 0) return alloc.dupe(u8, full);
    return std.fmt.allocPrint(alloc, "...{s}", .{full[last - 1 ..]});
}

/// Appends an owned block, freeing it if the append fails.
fn appendBlock(alloc: Allocator, list: *std.ArrayList([]u8), block: []u8) anyerror!void {
    list.append(alloc, block) catch |err| {
        alloc.free(block);
        return err;
    };
}

/// `formatRecallEntry` (`src/core/format-recall.ts:139-176`).
pub fn formatRecallEntry(alloc: Allocator, hit: SearchHit, query: ?[]const u8, cwd: []const u8) anyerror![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    try out.writer.print("#{d} [{s}]", .{ hit.rendered.index, hit.rendered.role });
    const body: []const u8 = if (hit.override) |override|
        override
    else if (query != null and hit.snippet != null)
        hit.snippet.?
    else
        hit.rendered.summary;
    if (hit.file_matches) |matches| {
        // The entry text on its own line, then the file indicators.
        try out.writer.print("\n  {s}", .{body});
        const is_query = query != null;
        for (matches[0..@min(matches.len, 3)]) |fm| {
            const label: []const u8 = if (is_query)
                (if (fm.line_count == 1) "match" else "matches")
            else
                (if (fm.line_count == 1) "line" else "lines");
            const display = try shortPath(alloc, cwd, fm.path);
            defer alloc.free(display);
            try out.writer.print("\n  [{s}] {s} — {d} {s}    use #{d}:{s}", .{ fm.tool_name, display, fm.line_count, label, hit.rendered.index, fm.path });
            if (fm.snippet) |snippet| try out.writer.print("\n    | {s}", .{snippet});
        }
        if (matches.len > 3) {
            try out.writer.print("\n  ...({d} more file matches)", .{matches.len - 3});
        }
    } else if (hit.rendered.files.len > 0) {
        try out.writer.writeAll(" files:[");
        for (hit.rendered.files, 0..) |file, i| {
            if (i != 0) try out.writer.writeAll(", ");
            try out.writer.writeAll(file.path);
        }
        try out.writer.print("] {s}", .{body});
    } else {
        try out.writer.print(" {s}", .{body});
    }
    return out.toOwnedSlice();
}

/// `formatTouchedFile` / `formatTouchedOutput`
/// (`src/core/format-recall.ts:51-126`).
pub const Touch = struct { index: usize, tool_name: []const u8 };

pub const Touched = struct {
    path: []const u8,
    indices: std.ArrayList(Touch) = .empty,
};

pub fn formatTouchedOutput(alloc: Allocator, touched: []const Touched, cwd: []const u8, page: i64) anyerror![]u8 {
    if (touched.len == 0) return alloc.dupe(u8, "No file operations found in session history.");
    const ps: usize = 5;
    const total_pages = (touched.len + ps - 1) / ps;
    const current: usize = @intCast(@max(page, 1));
    const start = (current - 1) * ps;
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    if (total_pages > 1) {
        try out.writer.print("Page {d}/{d} ({d} total files):\n\n", .{ current, total_pages, touched.len });
    } else {
        try out.writer.print("{d} files touched:\n\n", .{touched.len});
    }
    if (start < touched.len) {
        for (touched[start..@min(touched.len, start + ps)], 0..) |item, i| {
            if (i != 0) try out.writer.writeByte('\n');
            const path = try shortPath(alloc, cwd, item.path);
            defer alloc.free(path);
            try out.writer.print("  {s}    ", .{path});
            for (item.indices.items, 0..) |ref, j| {
                if (j != 0) try out.writer.writeAll(", ");
                try out.writer.print("#{d} ({s})", .{ ref.index, ref.tool_name });
            }
        }
    }
    if (current < total_pages) {
        try out.writer.print("\n\n--- Use page:{d} for more results ---", .{current + 1});
    }
    return out.toOwnedSlice();
}

// ---------------------------------------------------------------------------
// Recall: the four index spaces.
// ---------------------------------------------------------------------------

/// The tool handler. `ctx.blackhole` is the run's session; a run without one
/// explains how to enable session saving.
fn handler(ctx: *const plugin.Ctx, args: Value) anyerror!plugin.Outcome {
    const session = ctx.blackhole orelse return .{ .text = try ctx.alloc.dupe(u8, no_session_text) };
    var expand: std.ArrayList(i64) = .empty;
    defer expand.deinit(ctx.alloc);
    var params: Params = .{};
    if (args == .object) {
        const obj = args.object;
        if (obj.get("query")) |value| params.query = jsonString(value);
        if (obj.get("page")) |value| switch (value) {
            .integer => |i| params.page = i,
            .float => |f| params.page = @intFromFloat(f),
            else => {},
        };
        if (obj.get("expand")) |value| switch (value) {
            .array => |array| for (array.items) |item| switch (item) {
                .integer => |i| try expand.append(ctx.alloc, i),
                .float => |f| try expand.append(ctx.alloc, @intFromFloat(f)),
                else => {},
            },
            else => {},
        };
        if (obj.get("scope")) |value| {
            const scope = jsonString(value) orelse "";
            if (std.ascii.eqlIgnoreCase(scope, "all")) params.scope = .all;
        }
        if (obj.get("mode")) |value| {
            const mode = jsonString(value) orelse "";
            if (std.ascii.eqlIgnoreCase(mode, "file")) params.mode = .file;
            if (std.ascii.eqlIgnoreCase(mode, "touched")) params.mode = .touched;
        }
    }
    params.expand = expand.items;
    const text = try recallText(ctx.alloc, session, params);
    return .{ .text = text };
}

/// One recall response. The package's handler (`src/tools/recall.ts:456-521`)
/// answers in this order: a memory id, a drill-down, an expand-only request,
/// a search, then the recent entries.
pub fn recallText(alloc: Allocator, s: *const Session, params: Params) ![]u8 {
    var loaded: ?[]u8 = null;
    defer if (loaded) |bytes| alloc.free(bytes);
    if (s.loader) |loader| {
        loaded = loader.load(alloc) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            return alloc.dupe(u8, readFailure(err));
        };
    }
    const bytes = loaded orelse s.bytes orelse return alloc.dupe(u8, no_session_text);
    var session = pi.parseSession(alloc, bytes) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        return alloc.dupe(u8, parseFailure(err));
    };
    defer session.deinit();
    const branch = try branchEntries(alloc, &session, params.scope);
    defer {
        alloc.free(branch.entries);
        if (branch.lineage) |lineage| alloc.free(lineage);
    }
    const trimmed_query = if (params.query) |query| std.mem.trim(u8, query, " \t\r\n") else "";

    if (trimmed_query.len > 0) {
        if (looksLikeMemoryId(trimmed_query)) return memoryRecall(alloc, branch.entries, trimmed_query, s.recall_response_max_chars);
        if (parseDrillDown(trimmed_query)) |drill| return drillDown(alloc, branch.entries, drill);
    }

    var rendered = try renderSession(alloc, branch.entries, branch.lineage);
    defer rendered.deinit();
    const budget = s.recall_response_max_chars;

    if (params.mode == .touched) {
        const touched = try touchedFiles(alloc, rendered.items);
        defer {
            for (touched) |*item| item.indices.deinit(alloc);
            alloc.free(touched);
        }
        return formatTouchedOutput(alloc, touched, s.cwd, params.page);
    }

    // `#N` full bodies (`src/tools/recall.ts:132-187`).
    var expanded: std.ArrayList(usize) = .empty;
    defer expanded.deinit(alloc);
    for (params.expand) |requested| {
        if (requested < 0) continue;
        if (findRenderedIndex(rendered.items, @intCast(requested))) |i| try expanded.append(alloc, i);
    }

    if (trimmed_query.len == 0 and expanded.items.len > 0) {
        var blocks: std.ArrayList([]u8) = .empty;
        defer {
            for (blocks.items) |block| alloc.free(block);
            blocks.deinit(alloc);
        }
        const allocation = expandAllocation(expanded.items.len, budget);
        for (expanded.items) |i| try blocks.append(alloc, try expandedEntry(alloc, &rendered.items[i], allocation));
        const header = if (params.scope == .all)
            try std.fmt.allocPrint(alloc, "Scope: all\n\nSession history ({d} entries):", .{expanded.items.len})
        else
            try std.fmt.allocPrint(alloc, "Session history ({d} entries):", .{expanded.items.len});
        defer alloc.free(header);
        const result = try capBlocks(alloc, header, blocks.items, &.{}, budget, "Use expand:[N] individually, or #N:text / #N:path to page a specific entry");
        return result.text;
    }

    if (trimmed_query.len > 0) {
        var hits = try search(alloc, rendered.items, trimmed_query, params.mode);
        defer hits.deinit();
        var all: std.ArrayList(SearchHit) = .empty;
        defer all.deinit(alloc);
        var appended: usize = 0;
        for (hits.items) |hit| try all.append(alloc, hit);
        const allocation = expandAllocation(expanded.items.len, budget);
        for (expanded.items) |i| {
            const entry = &rendered.items[i];
            const body = if (allocation == 0 or entry.full.len <= allocation)
                try alloc.dupe(u8, entry.full)
            else
                try expandedEntry(alloc, entry, allocation);
            var replaced = false;
            for (all.items) |*hit| {
                if (hit.rendered.index != entry.index) continue;
                if (hit.snippet) |snippet| alloc.free(snippet);
                hit.snippet = null;
                hit.override = body;
                replaced = true;
            }
            if (!replaced) {
                appended += 1;
                try all.append(alloc, .{ .rendered = entry, .override = body });
            }
        }
        sortHits(all.items);
        return searchPage(alloc, branch.entries, all.items, appended, hits.truncated, hits.total_before_cap, trimmed_query, params, budget, s.cwd);
    }

    // No query: the last `DEFAULT_RECENT` entries.
    const start = if (rendered.items.len > default_recent) rendered.items.len - default_recent else 0;
    var blocks: std.ArrayList([]u8) = .empty;
    defer {
        for (blocks.items) |block| alloc.free(block);
        blocks.deinit(alloc);
    }
    for (rendered.items[start..]) |*entry| try appendBlock(alloc, &blocks, try formatRecallEntry(alloc, .{ .rendered = entry }, null, s.cwd));
    const header = if (params.scope == .all)
        try std.fmt.allocPrint(alloc, "Scope: all\n\nSession history ({d} entries):", .{rendered.items[start..].len})
    else
        try std.fmt.allocPrint(alloc, "Session history ({d} entries):", .{rendered.items[start..].len});
    defer alloc.free(header);
    const result = try capBlocks(alloc, header, blocks.items, &.{}, budget, "Refine the query or use expand:[N] for specific entries");
    return result.text;
}

/// `clipExpandedEntry` (`src/tools/recall.ts:41-48`): an expanded body is
/// clipped to its share and points at the drill-downs that page it in full.
fn expandedEntry(alloc: Allocator, entry: *const Rendered, allocation: usize) anyerror![]u8 {
    if (allocation == 0 or entry.full.len <= allocation) return alloc.dupe(u8, entry.full);
    return std.fmt.allocPrint(alloc, "{s}\n… [entry #{d} truncated — use recall #{d}:text:full for the full body, #{d}:path:full for tool file content]", .{ clip(entry.full, allocation), entry.index, entry.index, entry.index });
}

fn sortHits(items: []SearchHit) void {
    var i: usize = 1;
    while (i < items.len) : (i += 1) {
        const key = items[i];
        var j = i;
        while (j > 0 and items[j - 1].rendered.index > key.rendered.index) : (j -= 1) {
            items[j] = items[j - 1];
        }
        items[j] = key;
    }
}

fn searchPage(
    alloc: Allocator,
    entries: []const *const pi.Entry,
    all: []const SearchHit,
    appended: usize,
    truncated: bool,
    total_before_cap: usize,
    query: []const u8,
    params: Params,
    budget: usize,
    cwd: []const u8,
) anyerror![]u8 {
    const page: usize = @intCast(@max(params.page, 1));
    const truncation_note = if (truncated)
        try std.fmt.allocPrint(alloc, " — showing {d} of {d} matches, refine your query for more precise results", .{ all.len, total_before_cap })
    else
        try alloc.dupe(u8, "");
    defer alloc.free(truncation_note);
    const total_pages = (all.len + page_size - 1) / page_size;
    const scope_suffix: []const u8 = if (params.scope == .all) " (scope: all)" else "";
    if (all.len > 0 and page > total_pages) {
        return std.fmt.allocPrint(alloc, "Page {d} is outside the available range 1-{d} ({d} matches{s}{s}). Use a page between 1 and {d}.", .{ page, total_pages, all.len, scope_suffix, truncation_note, total_pages });
    }
    const start = (page - 1) * page_size;
    const page_hits = all[@min(start, all.len)..@min(all.len, start + page_size)];
    if (page_hits.len == 0) return std.fmt.allocPrint(alloc, "No matches for \"{s}\" in session history.", .{query});
    const match_count = all.len - appended;
    var header_buf: std.Io.Writer.Allocating = .init(alloc);
    defer header_buf.deinit();
    if (total_pages > 1) {
        try header_buf.writer.print("Page {d}/{d} ({d} matches", .{ page, total_pages, match_count });
        if (appended > 0) try header_buf.writer.print(" + {d} expanded", .{appended});
        try header_buf.writer.print("{s})", .{scope_suffix});
    } else {
        try header_buf.writer.print("{d} matches", .{match_count});
        if (appended > 0) try header_buf.writer.print(" (+ {d} expanded)", .{appended});
        try header_buf.writer.print("{s}", .{scope_suffix});
    }
    try header_buf.writer.print("{s}", .{truncation_note});
    const page_header = try std.fmt.allocPrint(alloc, "{s} for \"{s}\":", .{ header_buf.written(), query });
    defer alloc.free(page_header);
    var blocks: std.ArrayList([]u8) = .empty;
    defer {
        for (blocks.items) |block| alloc.free(block);
        blocks.deinit(alloc);
    }
    for (page_hits) |hit| try appendBlock(alloc, &blocks, try formatRecallEntry(alloc, hit, query, cwd));
    var tails: std.ArrayList([]u8) = .empty;
    defer {
        for (tails.items) |tail| alloc.free(tail);
        tails.deinit(alloc);
    }
    if (page < total_pages) {
        const footer = if (params.scope == .all)
            try std.fmt.allocPrint(alloc, "--- Use page:{d} with scope:'all' for more results ---", .{page + 1})
        else
            try std.fmt.allocPrint(alloc, "--- Use page:{d} for more results ---", .{page + 1});
        try tails.append(alloc, footer);
    }
    if (try relatedBlock(alloc, entries, page_hits)) |block| try tails.append(alloc, block);
    const continuation = if (page < total_pages)
        try std.fmt.allocPrint(alloc, "Use page:{d} for more results", .{page + 1})
    else
        try alloc.dupe(u8, "");
    defer alloc.free(continuation);
    const result = try capBlocks(alloc, page_header, blocks.items, tails.items, budget, continuation);
    return result.text;
}

/// `formatRelatedObservations` (`src/om/reverse-recall.ts:98-125`): the
/// observations that cite a page's entries, then the reflections that support
/// those observations.
fn relatedBlock(alloc: Allocator, entries: []const *const pi.Entry, hits: []const SearchHit) anyerror!?[]u8 {
    if (hits.len == 0) return null;
    const flat = try flatten(alloc, entries);
    defer alloc.free(flat);
    var folded = try fold(alloc, flat);
    defer folded.deinit(alloc);
    const Related = struct { observation: *const Observation, ids: []const []const u8 };
    var related: std.ArrayList(Related) = .empty;
    defer {
        for (related.items) |item| alloc.free(item.ids);
        related.deinit(alloc);
    }
    for (folded.observations) |*observation| {
        var ids: std.ArrayList([]const u8) = .empty;
        errdefer ids.deinit(alloc);
        for (hits) |hit| {
            for (observation.source_entry_ids) |source_id| {
                if (!std.mem.eql(u8, source_id, hit.rendered.id)) continue;
                var seen = false;
                for (ids.items) |existing| if (std.mem.eql(u8, existing, source_id)) {
                    seen = true;
                };
                if (!seen) try ids.append(alloc, source_id);
            }
        }
        if (ids.items.len == 0) {
            ids.deinit(alloc);
            continue;
        }
        try related.append(alloc, .{ .observation = observation, .ids = try ids.toOwnedSlice(alloc) });
    }
    if (related.items.len == 0) return null;
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    try out.writer.writeAll("Related observations:");
    for (related.items) |item| {
        const dropped = folded.isDropped(item.observation.id);
        try out.writer.print("\n  [{s}]{s} {s} [{s}] {s} (", .{
            item.observation.id,
            if (dropped) " [dropped]" else "",
            item.observation.timestamp,
            @tagName(item.observation.relevance),
            item.observation.content,
        });
        for (item.ids, 0..) |id, i| {
            if (i != 0) try out.writer.writeAll(", ");
            try out.writer.writeAll(id);
        }
        try out.writer.writeAll(")");
    }
    return try out.toOwnedSlice();
}

/// `parseDrillDown` (`src/core/drill-down.ts:250-295`).
pub const DrillDown = struct {
    index: usize,
    pattern: []const u8,
    full: bool = false,
    offset: ?usize = null,
    limit: ?usize = null,
};

fn allDigits(text: []const u8) bool {
    if (text.len == 0) return false;
    for (text) |c| if (!std.ascii.isDigit(c)) return false;
    return true;
}

pub fn parseDrillDown(query: []const u8) ?DrillDown {
    if (query.len < 3 or query[0] != '#') return null;
    const colon = std.mem.indexOfScalar(u8, query, ':') orelse return null;
    const index = std.fmt.parseInt(usize, query[1..colon], 10) catch return null;
    const rest = query[colon + 1 ..];
    if (rest.len == 0) return null;
    if (std.mem.endsWith(u8, rest, ":full")) {
        return .{ .index = index, .pattern = rest[0 .. rest.len - 5], .full = true };
    }
    if (std.mem.lastIndexOfScalar(u8, rest, ':')) |last| {
        const suffix = rest[last + 1 ..];
        if (allDigits(suffix)) {
            const before = rest[0..last];
            if (std.mem.lastIndexOfScalar(u8, before, ':')) |second| {
                const maybe_offset = before[second + 1 ..];
                if (allDigits(maybe_offset)) {
                    return .{
                        .index = index,
                        .pattern = before[0..second],
                        .offset = std.fmt.parseInt(usize, maybe_offset, 10) catch null,
                        .limit = std.fmt.parseInt(usize, suffix, 10) catch null,
                    };
                }
            }
            return .{ .index = index, .pattern = before, .offset = std.fmt.parseInt(usize, suffix, 10) catch null };
        }
    }
    return .{ .index = index, .pattern = rest };
}

/// The preview the package pages: 30 lines per page (`src/core/drill-down.ts:256-261`).
pub const drill_preview_lines: usize = 30;
/// `MAX_FULL_BYTES` (`src/core/drill-down.ts:21`).
pub const max_full_bytes: usize = 50 * 1024;

fn entryByMessageIndex(entries: []const *const pi.Entry, index: usize) ?*const pi.Entry {
    var message_index: usize = 0;
    for (entries) |entry| {
        if (entry.kind != .message or entry.messageObject() == null) continue;
        if (message_index == index) return if (entry.excludedBash()) null else entry;
        message_index += 1;
    }
    return null;
}

/// `#N:text` and `#N:path` (`src/core/drill-down.ts:96-236`).
fn drillDown(alloc: Allocator, entries: []const *const pi.Entry, drill: DrillDown) anyerror![]u8 {
    const entry = entryByMessageIndex(entries, drill.index) orelse return std.fmt.allocPrint(alloc, "Entry #{d} not found in session history.", .{drill.index});
    if (std.mem.eql(u8, drill.pattern, "text")) {
        const content = entry.messageContent();
        const body = try textOf(alloc, content);
        defer alloc.free(body);
        if (body.len == 0 and !std.mem.eql(u8, entry.messageRole() orelse "", "toolResult")) {
            return std.fmt.allocPrint(alloc, "Entry #{d} has no message text.", .{drill.index});
        }
        return pageText(alloc, drill, body);
    }
    // A file drill-down: list the entry's file operations, or page the one
    // content-bearing call's body (`src/core/drill-down.ts:321-397`).
    const calls = try fileCalls(alloc, entry);
    defer {
        for (calls) |call| alloc.free(call.body);
        alloc.free(calls);
    }
    if (calls.len == 0) return std.fmt.allocPrint(alloc, "No file content found in entry #{d}.", .{drill.index});
    if (std.mem.eql(u8, drill.pattern, "file")) {
        if (calls.len == 1) return pageFile(alloc, drill, calls[0].path, calls[0].tool_name, calls[0].body);
        var out: std.Io.Writer.Allocating = .init(alloc);
        errdefer out.deinit();
        try out.writer.print("Entry #{d} has {d} file operations:\n", .{ drill.index, calls.len });
        for (calls, 0..) |call, i| {
            if (i != 0) try out.writer.writeByte('\n');
            try out.writer.print("  [#{d}:{s}] {s}({s})", .{ drill.index, call.path, call.tool_name, call.path });
        }
        try out.writer.print("\n\nUse #{d}:path to drill into a specific file.", .{drill.index});
        return out.toOwnedSlice();
    }
    var matched: std.ArrayList(FileCall) = .empty;
    defer matched.deinit(alloc);
    for (calls) |call| {
        if (indexOfIgnoreCase(call.path, drill.pattern) != null) try matched.append(alloc, call);
    }
    if (matched.items.len == 0) return std.fmt.allocPrint(alloc, "No file content found in entry #{d} for \"{s}\".", .{ drill.index, drill.pattern });
    if (matched.items.len == 1) return pageFile(alloc, drill, matched.items[0].path, matched.items[0].tool_name, matched.items[0].body);
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    try out.writer.print("Entry #{d} has {d} file operations matching \"{s}\":\n", .{ drill.index, matched.items.len, drill.pattern });
    for (matched.items, 0..) |call, i| {
        if (i != 0) try out.writer.writeByte('\n');
        try out.writer.print("  [#{d}:{s}] {s}({s})", .{ drill.index, call.path, call.tool_name, call.path });
    }
    try out.writer.print("\n\nUse #{d}:<more-specific-path> to drill into a specific file.", .{drill.index});
    return out.toOwnedSlice();
}

/// `isContentBearing` (`src/core/content.ts:63-82`): a tool call carries file
/// content when it has a path and at least one content-bearing field.
fn isContentBearing(args: std.json.ObjectMap) bool {
    var has_path = false;
    for (path_keys) |key| {
        if (args.get(key)) |value| {
            if (value == .string) {
                has_path = true;
                break;
            }
        }
    }
    if (!has_path) return false;
    if (args.get("content")) |value| {
        if (value == .string and value.string.len > 0) return true;
    }
    if (args.get("edits")) |value| {
        if (value == .array and value.array.items.len > 0) {
            var all_objects = true;
            for (value.array.items) |edit| {
                if (edit != .object) {
                    all_objects = false;
                    break;
                }
            }
            if (all_objects) return true;
        }
    }
    // `oldText`/`newText` count only when the call has no `edits` array.
    if (args.get("edits") == null) {
        if (args.get("oldText")) |value| {
            if (value == .string and value.string.len > 0) return true;
        }
        if (args.get("newText")) |value| {
            if (value == .string and value.string.len > 0) return true;
        }
    }
    return false;
}

/// The body of a content-bearing call (`formatToolCallContent`,
/// `src/core/drill-down.ts:96-113`): the file's content, the edits as diff
/// blocks, or the old/new pair. Caller frees.
fn callBody(alloc: Allocator, args: std.json.ObjectMap) anyerror![]u8 {
    if (args.get("content")) |value| {
        if (value == .string and value.string.len > 0) return alloc.dupe(u8, value.string);
    }
    if (args.get("edits")) |value| {
        if (value == .array) {
            var out: std.Io.Writer.Allocating = .init(alloc);
            errdefer out.deinit();
            var written: usize = 0;
            for (value.array.items) |edit| {
                const obj = switch (edit) {
                    .object => |o| o,
                    else => continue,
                };
                if (written != 0) try out.writer.writeAll("\n\n");
                try out.writer.print("--- edit {d} ---\n{s}\n--- becomes ---\n{s}", .{
                    written + 1,
                    jsonString(obj.get("oldText")) orelse "",
                    jsonString(obj.get("newText")) orelse "",
                });
                written += 1;
            }
            return out.toOwnedSlice();
        }
    }
    const old_text = if (args.get("oldText")) |value| switch (value) {
        .string => |text| text,
        else => null,
    } else null;
    const new_text = if (args.get("newText")) |value| switch (value) {
        .string => |text| text,
        else => null,
    } else null;
    if (old_text != null and old_text.?.len > 0 and new_text != null and new_text.?.len > 0) {
        return std.fmt.allocPrint(alloc, "--- old ---\n{s}\n--- new ---\n{s}", .{ old_text.?, new_text.? });
    }
    return alloc.dupe(u8, "(no file content found in tool call arguments)");
}

/// One content-bearing tool call of an entry (`findContentBearingCalls`,
/// `src/core/drill-down.ts:41-66`).
const FileCall = struct {
    /// The path, borrowed from the session entry.
    path: []const u8,
    /// The tool name, borrowed from the session entry.
    tool_name: []const u8,
    /// The body the package renders under the file and tool lines.
    body: []u8,
};

fn fileCalls(alloc: Allocator, entry: *const pi.Entry) anyerror![]FileCall {
    var out: std.ArrayList(FileCall) = .empty;
    errdefer {
        for (out.items) |call| alloc.free(call.body);
        out.deinit(alloc);
    }
    const content = entry.messageContent() orelse return out.toOwnedSlice(alloc);
    for (content.items) |part| {
        const obj = switch (part) {
            .object => |o| o,
            else => continue,
        };
        const kind = jsonString(obj.get("type")) orelse continue;
        if (!std.mem.eql(u8, kind, "toolCall")) continue;
        const args = switch (obj.get("arguments") orelse continue) {
            .object => |o| o,
            else => continue,
        };
        if (!isContentBearing(args)) continue;
        const path = argsPath(args) orelse continue;
        if (path.len == 0) continue;
        const body = try callBody(alloc, args);
        try out.append(alloc, .{ .path = path, .tool_name = toolNameOf(obj), .body = body });
    }
    return out.toOwnedSlice(alloc);
}

/// `formatToolCallContent` (`src/core/drill-down.ts:115-176`): the body under
/// the file and tool lines, paged 30 lines at a time.
fn pageFile(alloc: Allocator, drill: DrillDown, path: []const u8, tool: []const u8, body: []const u8) anyerror![]u8 {
    const lines = countLines(body);
    if (drill.full) {
        if (body.len <= max_full_bytes) {
            return std.fmt.allocPrint(alloc, "File: {s}\nTool: {s}\n\n{s}", .{ path, tool, body });
        }
        return std.fmt.allocPrint(alloc, "File: {s}\nTool: {s}\n\n{s}\n\n... ({d} more bytes — file exceeds 50KB display limit. Use #{d}:{s}:{d} for next page.)", .{ path, tool, body[0..max_full_bytes], body.len - max_full_bytes, drill.index, path, drill_preview_lines });
    }
    const offset = drill.offset orelse 0;
    if (drill.offset != null) {
        const start_line = offset;
        const max_lines = drill.limit orelse drill_preview_lines;
        const end_line = @min(start_line + max_lines, lines);
        if (start_line >= lines or end_line == start_line) {
            return std.fmt.allocPrint(alloc, "Offset {d} is beyond file length {d}. Use #{d}:{s} for the first {d} lines.", .{ start_line, lines, drill.index, path, drill_preview_lines });
        }
        const slice = linesBetween(body, start_line, end_line);
        var out: std.Io.Writer.Allocating = .init(alloc);
        errdefer out.deinit();
        try out.writer.print("File: {s}\nTool: {s}\nLines {d}-{d} (of {d}):\n\n{s}", .{ path, tool, start_line + 1, end_line, lines, slice });
        if (end_line < lines) {
            try out.writer.print("\n\n--- Use #{d}:{s}:{d} or #{d}:{s}:{d}:{d} for next {d} lines, #{d}:{s}:full for complete ---", .{ drill.index, path, end_line, drill.index, path, end_line, max_lines, max_lines, drill.index, path });
        } else if (start_line > 0) {
            try out.writer.writeAll("\n\n(End of file)");
        }
        return out.toOwnedSlice();
    }
    if (lines > drill_preview_lines) {
        return std.fmt.allocPrint(alloc, "File: {s}\nTool: {s}\n\n{s}\n\n...({d} more lines — use #{d}:{s}:full for complete content, or #{d}:{s}:{d} for next {d} lines)", .{ path, tool, firstLines(body, drill_preview_lines), lines - drill_preview_lines, drill.index, path, drill.index, path, drill_preview_lines, drill_preview_lines });
    }
    return std.fmt.allocPrint(alloc, "File: {s}\nTool: {s}\n\n{s}", .{ path, tool, body });
}

fn pageText(alloc: Allocator, drill: DrillDown, body: []const u8) anyerror![]u8 {
    if (drill.full) {
        if (body.len <= max_full_bytes) return std.fmt.allocPrint(alloc, "Entry #{d} message text:\n\n{s}", .{ drill.index, body });
        return std.fmt.allocPrint(alloc, "Entry #{d} message text:\n\n{s}\n\n... ({d} more bytes — entry exceeds 50KB display limit. Use #{d}:text:{d} for next page.)", .{ drill.index, body[0..max_full_bytes], body.len - max_full_bytes, drill.index, drill_preview_lines });
    }
    const lines = countLines(body);
    const offset = drill.offset orelse 0;
    if (offset >= lines) {
        return std.fmt.allocPrint(alloc, "Offset {d} is beyond message length {d}. Use #{d}:text for the first {d} lines.", .{ offset, lines, drill.index, drill_preview_lines });
    }
    if (drill.offset == null and lines > drill_preview_lines) {
        return std.fmt.allocPrint(alloc, "Entry #{d} message text:\n\n{s}\n\n...({d} more lines — use #{d}:text:full for complete content, or #{d}:text:{d} for next {d} lines)", .{ drill.index, firstLines(body, drill_preview_lines), lines - drill_preview_lines, drill.index, drill.index, drill_preview_lines, drill_preview_lines });
    }
    const limit = drill.limit orelse drill_preview_lines;
    const start_line = offset;
    const end_line = @min(lines, start_line + limit);
    const slice = linesBetween(body, start_line, end_line);
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    try out.writer.print("Entry #{d} message text — lines {d}-{d} (of {d}):\n\n{s}", .{ drill.index, start_line + 1, end_line, lines, slice });
    if (end_line < lines) {
        try out.writer.print("\n\n--- Use #{d}:text:{d} or #{d}:text:{d}:{d} for next {d} lines, #{d}:text:full for complete ---", .{ drill.index, end_line, drill.index, end_line, drill_preview_lines, drill_preview_lines, drill.index });
    } else {
        try out.writer.writeAll("\n\n(End of message)");
    }
    return out.toOwnedSlice();
}

/// `body.split("\n").length`: the package counts the empty line a trailing
/// newline leaves behind, so a body always has at least one line.
fn countLines(text: []const u8) usize {
    var count: usize = 1;
    for (text) |c| if (c == '\n') {
        count += 1;
    };
    return count;
}

fn firstLines(text: []const u8, n: usize) []const u8 {
    var seen: usize = 1;
    for (text, 0..) |c, i| {
        if (c != '\n') continue;
        if (seen == n) return text[0..i];
        seen += 1;
    }
    return text;
}

fn linesBetween(text: []const u8, start_line: usize, end_line: usize) []const u8 {
    var line: usize = 0;
    var start: usize = 0;
    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        if (text[i] != '\n') continue;
        line += 1;
        if (line == start_line) start = i + 1;
        if (line == end_line) return text[start..i];
    }
    return text[@min(start, text.len)..];
}

// ---------------------------------------------------------------------------
// Memory-id recall: `src/om/ledger/recall.ts` + `src/tools/recall.ts:314-406`.
// ---------------------------------------------------------------------------

fn flatten(alloc: Allocator, entries: []const *const pi.Entry) anyerror![]pi.Entry {
    const out = try alloc.alloc(pi.Entry, entries.len);
    for (entries, 0..) |entry, i| out[i] = entry.*;
    return out;
}

fn memoryRecall(alloc: Allocator, entries: []const *const pi.Entry, id: []const u8, budget: usize) anyerror![]u8 {
    // `omRecall` rejects anything that is not twelve lowercase hex digits,
    // even though the handler's pre-check accepts either case
    // (`src/tools/recall.ts:317-322`).
    if (!isMemoryId(id)) return std.fmt.allocPrint(alloc, "Memory id must be 12 lowercase hex characters. Received: {s}", .{id});
    const flat = try flatten(alloc, entries);
    defer alloc.free(flat);
    var folded = try fold(alloc, flat);
    defer folded.deinit(alloc);

    var blocks: std.ArrayList([]u8) = .empty;
    defer {
        for (blocks.items) |block| alloc.free(block);
        blocks.deinit(alloc);
    }
    var matched_reflection = false;
    var matched_observation: ?Observation = null;
    for (folded.reflections) |reflection| {
        if (!std.mem.eql(u8, reflection.id, id)) continue;
        matched_reflection = true;
        try blocks.append(alloc, try std.fmt.allocPrint(alloc, "[{s}] {s}", .{ reflection.id, reflection.content }));
        break;
    }
    for (folded.observations) |observation| {
        if (!std.mem.eql(u8, observation.id, id)) continue;
        matched_observation = observation;
        const dropped = folded.isDropped(observation.id);
        try blocks.append(alloc, try std.fmt.allocPrint(alloc, "[{s}]{s} {s} [{s}] {s}", .{
            observation.id,
            if (dropped) " [dropped]" else "",
            observation.timestamp,
            @tagName(observation.relevance),
            observation.content,
        }));
        break;
    }
    if (!matched_reflection and matched_observation == null) {
        return std.fmt.allocPrint(alloc, "No observation or reflection with id {s} was found on the current branch.", .{id});
    }
    var tails: std.ArrayList([]u8) = .empty;
    defer {
        for (tails.items) |tail| alloc.free(tail);
        tails.deinit(alloc);
    }
    if (matched_observation) |observation| {
        var rendered = try renderSession(alloc, entries, null);
        defer rendered.deinit();
        var indices: std.ArrayList(usize) = .empty;
        defer indices.deinit(alloc);
        for (observation.source_entry_ids) |source_id| {
            for (rendered.items) |entry| {
                if (!std.mem.eql(u8, entry.id, source_id)) continue;
                try indices.append(alloc, entry.index);
                break;
            }
        }
        var sources: std.Io.Writer.Allocating = .init(alloc);
        defer sources.deinit();
        try sources.writer.writeAll("Sources:");
        if (indices.items.len > 0) {
            insertionSortUsize(indices.items);
            try sources.writer.writeAll("\n\n(at index #");
            for (indices.items, 0..) |index, i| {
                if (i != 0) try sources.writer.writeAll(", #");
                try sources.writer.print("{d}", .{index});
            }
            try sources.writer.writeAll(")");
        }
        for (entries) |entry| {
            const source_id = entry.id() orelse continue;
            var wanted = false;
            for (observation.source_entry_ids) |sid| if (std.mem.eql(u8, sid, source_id)) {
                wanted = true;
            };
            if (!wanted) continue;
            const block = try recallSourceEntry(alloc, entry);
            defer alloc.free(block);
            if (block.len == 0) continue;
            try sources.writer.print("\n\n{s}", .{block});
        }
        try tails.append(alloc, try sources.toOwnedSlice());
    }
    const result = try capBlocks(alloc, "", blocks.items, tails.items, budget, "Full bodies stay stored — page the underlying entries via the #N source indices");
    return result.text;
}

fn insertionSortUsize(items: []usize) void {
    var i: usize = 1;
    while (i < items.len) : (i += 1) {
        const key = items[i];
        var j = i;
        while (j > 0 and items[j - 1] > key) : (j -= 1) items[j] = items[j - 1];
        items[j] = key;
    }
}

/// `renderRecallSourceEntry` (`src/om/serialize.ts:238-247`).
fn recallSourceEntry(alloc: Allocator, entry: *const pi.Entry) anyerror![]u8 {
    if (entry.excludedBash()) return alloc.dupe(u8, "");
    const stamp = try formatStamp(alloc, entry.timestamp() orelse "");
    defer alloc.free(stamp);
    const time: []const u8 = if (stamp.len > 0) stamp else "Unknown time";
    switch (entry.kind) {
        .message => {
            const message = entry.messageObject() orelse return alloc.dupe(u8, "");
            const role = jsonString(message.get("role")) orelse return alloc.dupe(u8, "");
            const body = try textOf(alloc, entry.messageContent());
            defer alloc.free(body);
            if (std.mem.eql(u8, role, "user")) return std.fmt.allocPrint(alloc, "[User @ {s}]: {s}", .{ time, body });
            if (std.mem.eql(u8, role, "assistant")) return std.fmt.allocPrint(alloc, "[Assistant @ {s}]: {s}", .{ time, std.mem.trim(u8, body, "\n") });
            const message_tool = jsonString(message.get("toolName")) orelse "";
            return std.fmt.allocPrint(alloc, "[Tool result: {s} @ {s}]: {s}", .{ message_tool, time, body });
        },
        .custom_message => {
            const body = try textOf(alloc, entry.messageContent());
            defer alloc.free(body);
            const custom_type = entry.customType() orelse "";
            if (custom_type.len > 0) return std.fmt.allocPrint(alloc, "[Custom message ({s}) @ {s}]: {s}", .{ custom_type, time, body });
            return std.fmt.allocPrint(alloc, "[Custom message @ {s}]: {s}", .{ time, body });
        },
        .branch_summary => {
            const summary = entry.stringField("summary") orelse "";
            return std.fmt.allocPrint(alloc, "[Branch summary @ {s}]: {s}", .{ time, summary });
        },
        else => return alloc.dupe(u8, ""),
    }
}

/// `fmtLocal` (`src/om/serialize.ts:8-10`) over an ISO stamp: pz keeps the
/// stamp's own `YYYY-MM-DD` and `HH:MM` fields, which pi's session writer
/// stamps in UTC.
fn formatStamp(alloc: Allocator, stamp: []const u8) anyerror![]u8 {
    if (stamp.len < 16 or stamp[10] != 'T') return alloc.dupe(u8, "");
    return std.fmt.allocPrint(alloc, "{s} {s}", .{ stamp[0..10], stamp[11..16] });
}

/// The files touched by the session, aggregated by path (`getTouchedFiles`,
/// `src/core/search-entries.ts`).
fn touchedFiles(alloc: Allocator, rendered: []const Rendered) anyerror![]Touched {
    var out: std.ArrayList(Touched) = .empty;
    errdefer {
        for (out.items) |*item| item.indices.deinit(alloc);
        out.deinit(alloc);
    }
    for (rendered) |entry| {
        for (entry.files) |file| {
            var found: ?usize = null;
            for (out.items, 0..) |item, i| {
                if (std.mem.eql(u8, item.path, file.path)) found = i;
            }
            if (found) |i| {
                try out.items[i].indices.append(alloc, .{ .index = entry.index, .tool_name = file.tool_name });
            } else {
                var item: Touched = .{ .path = file.path };
                try item.indices.append(alloc, .{ .index = entry.index, .tool_name = file.tool_name });
                try out.append(alloc, item);
            }
        }
    }
    return out.toOwnedSlice(alloc);
}

test "PZZ Pi shell history excludes private commands from Blackhole search and direct lookup" {
    const a = std.testing.allocator;
    const raw =
        \\{"type":"session","version":3,"id":"shell","timestamp":"2026-03-01T00:00:00.000Z","cwd":"synthetic"}
        \\{"type":"message","id":"b0","parentId":null,"timestamp":"2026-03-01T00:00:00.000Z","message":{"role":"bashExecution","command":"printf private","output":"DoNotReplay89","excludeFromContext":true,"content":[{"type":"text","text":"PrivateText65"}]}}
        \\{"type":"message","id":"b1","parentId":"b0","timestamp":"2026-03-01T00:00:00.000Z","message":{"role":"bashExecution","command":"printf visible","output":"AllowedValue71","excludeFromContext":false}}
        \\
    ;
    var doc = try pi.parseSession(a, raw);
    defer doc.deinit();
    const entries = [_]*const pi.Entry{ &doc.entries.items[0], &doc.entries.items[1] };
    var rendered = try renderSession(a, &entries, null);
    defer rendered.deinit();
    try std.testing.expectEqual(@as(usize, 1), rendered.items.len);
    try std.testing.expectEqual(@as(usize, 1), rendered.items[0].index);
    try std.testing.expect(std.mem.indexOf(u8, rendered.items[0].full, "AllowedValue71") != null);
    try std.testing.expect(entryByMessageIndex(&entries, 0) == null);
    try std.testing.expect(entryByMessageIndex(&entries, 1) == entries[1]);
    const source = try recallSourceEntry(a, entries[0]);
    defer a.free(source);
    try std.testing.expectEqualStrings("", source);
    var targeted = try renderSession(a, &entries, &.{"b0"});
    defer targeted.deinit();
    try std.testing.expectEqual(@as(usize, 0), targeted.items.len);
}
