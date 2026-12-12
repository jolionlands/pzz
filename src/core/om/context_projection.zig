//! The `context` hook of the owner's `pi-blackhole` 0.5.3 package: the
//! append-chain projection and the retained tool output projection
//! (`src/hooks/compaction-context.ts:1-53`).
//!
//! The package replays the persisted compaction chain into the provider
//! context: the one fallback summary the compaction entry contributes becomes
//! one summary per append segment, plus the trailing note the compaction
//! kept. The tool outputs the compaction dropped are replaced by the
//! package's omission marker.
//!
//! pz reads a session Pi wrote with the package, so it has to project the
//! same context: the segments are the package's own text
//! (`renderSegmentCoverageMarker`, `src/core/compaction-chain.ts:428-443`),
//! and the omission marker is the package's
//! (`omissionMarker`, `src/core/tool-output-budget.ts:33-34`).
const std = @import("std");

const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const pi = @import("../session/pi_format.zig");
const pc = @import("../session/pi_compaction.zig");

// ---------------------------------------------------------------------------
// The details the package writes: `src/details.ts`.
// ---------------------------------------------------------------------------

/// `PiVccSegmentCoverage` (`src/details.ts:18-31`).
pub const Coverage = struct {
    /// The first source message entry the segment summarizes.
    first_covered_entry_id: []const u8,
    /// The last source message entry the segment summarizes.
    last_covered_entry_id: []const u8,
    /// The entry kept right after the covered range. Empty means
    /// compact-all.
    first_kept_entry_id: []const u8,
    /// The number of source messages the segment represents.
    source_message_count: u32,
    /// True when a legacy aggregate summary was folded into this chain start.
    includes_legacy_summary: bool = false,
    /// The real session compaction entry whose legacy summary was folded in.
    rebased_from_compaction_id: ?[]const u8 = null,
};

/// `PiVccSegment` (`src/details.ts:33-41`).
pub const Segment = struct {
    /// The one-based position in the append chain.
    sequence: u32,
    /// The provider-visible content of the segment.
    summary: []const u8,
    coverage: Coverage,
    /// The token count recorded when the segment was created.
    tokens_before: f64,
};

fn isRecord(value: ?Value) bool {
    return switch (value orelse return false) {
        .object => true,
        else => false,
    };
}

fn objectString(value: ?Value, key: []const u8) ?[]const u8 {
    const obj = switch (value orelse return null) {
        .object => |o| o,
        else => return null,
    };
    const field = obj.get(key) orelse return null;
    return switch (field) {
        .string => |text| text,
        else => null,
    };
}

fn objectBool(value: ?Value, key: []const u8) ?bool {
    const obj = switch (value orelse return null) {
        .object => |o| o,
        else => return null,
    };
    const field = obj.get(key) orelse return null;
    return switch (field) {
        .bool => |flag| flag,
        else => null,
    };
}

/// A number of a parsed session entry. pz's session parser keeps the raw
/// lexeme of a number (`src/core/session/pi_json.zig`), so a number is read
/// from the text.
fn numberValue(value: ?Value) ?f64 {
    const field = value orelse return null;
    return switch (field) {
        .integer => |number| @floatFromInt(number),
        .float => |number| number,
        .number_string => |text| std.fmt.parseFloat(f64, text) catch null,
        else => null,
    };
}

fn objectInt(value: ?Value, key: []const u8) ?i64 {
    const number = numberValue(objectValue(value, key)) orelse return null;
    if (!std.math.isFinite(number)) return null;
    // `Number.isInteger`: 2.0 is an integer, 2.5 is not.
    if (number != @floor(number) or number < -0x1p63 or number >= 0x1p63) return null;
    return @intFromFloat(number);
}

fn objectNumber(value: ?Value, key: []const u8) ?f64 {
    return numberValue(objectValue(value, key));
}

fn objectValue(value: ?Value, key: []const u8) ?Value {
    const obj = switch (value orelse return null) {
        .object => |o| o,
        else => return null,
    };
    return obj.get(key);
}

fn isStringArray(value: ?Value) bool {
    const items = switch (value orelse return false) {
        .array => |array| array.items,
        else => return false,
    };
    for (items) |item| {
        switch (item) {
            .string => {},
            else => return false,
        }
    }
    return true;
}

/// `isPiVccCompactionDetailsV2` (`src/details.ts:67-129`): the fail-closed
/// validator of the package's version-2 append details.
pub fn isAppendDetails(details: ?Value) bool {
    if (!isRecord(details)) return false;
    if (!std.mem.eql(u8, objectString(details, "compactor") orelse return false, "blackhole")) return false;
    const version = objectInt(details, "version") orelse return false;
    if (version != 2) return false;
    if (!std.mem.eql(u8, objectString(details, "summaryMode") orelse return false, "append")) return false;
    if (objectBool(details, "chainStart") == null) return false;
    if (objectString(details, "trailingSummary") == null) return false;
    if (!isStringArray(objectValue(details, "sections"))) return false;
    const source_count = objectInt(details, "sourceMessageCount") orelse return false;
    if (source_count < 1) return false;
    if (objectBool(details, "previousSummaryUsed") == null) return false;

    const segment = objectValue(details, "segment") orelse return false;
    if (!isRecord(segment)) return false;
    const sequence = objectInt(segment, "sequence") orelse return false;
    if (sequence < 1) return false;
    const summary = objectString(segment, "summary") orelse return false;
    if (std.mem.trim(u8, summary, " \t\r\n").len == 0) return false;
    const tokens_before = objectNumber(segment, "tokensBefore") orelse return false;
    if (!std.math.isFinite(tokens_before) or tokens_before < 0) return false;

    const chain_start = objectBool(details, "chainStart").?;
    if ((chain_start and sequence != 1) or (!chain_start and sequence == 1)) return false;

    const coverage = objectValue(segment, "coverage") orelse return false;
    if (!isRecord(coverage)) return false;
    const first_covered = objectString(coverage, "firstCoveredEntryId") orelse return false;
    if (first_covered.len == 0) return false;
    const last_covered = objectString(coverage, "lastCoveredEntryId") orelse return false;
    if (last_covered.len == 0) return false;
    if (objectString(coverage, "firstKeptEntryId") == null) return false;
    const coverage_count = objectInt(coverage, "sourceMessageCount") orelse return false;
    if (coverage_count < 1) return false;
    if (objectValue(coverage, "includesLegacySummary")) |legacy| {
        switch (legacy) {
            .bool => {},
            else => return false,
        }
    }
    if (objectValue(coverage, "rebasedFromCompactionId")) |rebased| {
        switch (rebased) {
            .string => |text| {
                if (text.len == 0) return false;
            },
            else => return false,
        }
    }
    return true;
}

/// The coverage of a segment, read from the package's details.
fn coverageOf(details: Value) ?Coverage {
    const segment = objectValue(details, "segment") orelse return null;
    const coverage = objectValue(segment, "coverage") orelse return null;
    const first = objectString(coverage, "firstCoveredEntryId") orelse return null;
    const last = objectString(coverage, "lastCoveredEntryId") orelse return null;
    const kept = objectString(coverage, "firstKeptEntryId") orelse return null;
    const count = objectInt(coverage, "sourceMessageCount") orelse return null;
    if (count < 1) return null;
    return .{
        .first_covered_entry_id = first,
        .last_covered_entry_id = last,
        .first_kept_entry_id = kept,
        .source_message_count = std.math.cast(u32, count) orelse return null,
        .includes_legacy_summary = objectBool(coverage, "includesLegacySummary") orelse false,
        .rebased_from_compaction_id = objectString(coverage, "rebasedFromCompactionId"),
    };
}

/// The segment of a compaction entry, read from the package's details.
fn segmentOf(details: Value) ?Segment {
    const segment = objectValue(details, "segment") orelse return null;
    const sequence = objectInt(segment, "sequence") orelse return null;
    const summary = objectString(segment, "summary") orelse return null;
    const tokens_before = objectNumber(segment, "tokensBefore") orelse return null;
    const coverage = coverageOf(details) orelse return null;
    return .{
        .sequence = std.math.cast(u32, sequence) orelse return null,
        .summary = summary,
        .coverage = coverage,
        .tokens_before = tokens_before,
    };
}

/// `renderSegmentCoverageMarker` (`src/core/compaction-chain.ts:428-443`): the
/// marker every segment summary carries.
pub fn renderSegmentCoverageMarker(alloc: Allocator, sequence: u32, coverage: Coverage) ![]u8 {
    const first_kept = if (coverage.first_kept_entry_id.len == 0) "<compact-all>" else coverage.first_kept_entry_id;
    const owned = if (coverage.includes_legacy_summary and coverage.rebased_from_compaction_id != null)
        try std.fmt.allocPrint(alloc, "; legacySummary=true; rebasedFrom={s}", .{coverage.rebased_from_compaction_id.?})
    else
        null;
    defer if (owned) |suffix| alloc.free(suffix);
    const legacy: []const u8 = owned orelse if (coverage.includes_legacy_summary) "; legacySummary=true" else "";
    return std.fmt.allocPrint(alloc,
        "[Blackhole Append Segment {d}]\n" ++
            "Coverage: {s}..{s}; firstKept={s}; sourceMessages={d}{s}\n" ++
            "Read segments in sequence. Later segments override earlier conflicting state.",
        .{ sequence, coverage.first_covered_entry_id, coverage.last_covered_entry_id, first_kept, coverage.source_message_count, legacy },
    );
}

// ---------------------------------------------------------------------------
// The chain: `src/core/compaction-chain.ts`.
// ---------------------------------------------------------------------------

/// Why the chain is not usable (`ActiveSegmentChain`'s reasons,
/// `src/core/compaction-chain.ts:30-38`).
pub const ChainReason = enum {
    no_compaction,
    latest_not_append,
    invalid_chain_entry,
    invalid_sequence,
    missing_chain_start,
};

/// The active append chain of a branch.
pub const Chain = union(enum) {
    /// The segments, in chain order.
    ok: []const Segment,
    /// Why the chain is not usable. The package fails closed here.
    failed: ChainReason,
};

/// `findLatestCompactionEntry` (`src/core/compaction-chain.ts:296-305`).
pub fn findLatestCompaction(entries: []const pi.Entry) ?*const pi.Entry {
    var i = entries.len;
    while (i > 0) {
        i -= 1;
        if (entries[i].kind == .compaction) return &entries[i];
    }
    return null;
}

/// `collectActiveSegments` (`src/core/compaction-chain.ts:300-345`): the
/// append chain of the branch, or the reason there is none.
pub fn collectActiveSegments(alloc: Allocator, entries: []const pi.Entry) !Chain {
    const latest = findLatestCompaction(entries) orelse return .{ .failed = .no_compaction };
    const latest_details = latest.field("details") orelse return .{ .failed = .latest_not_append };
    if (!isAppendDetails(latest_details)) return .{ .failed = .latest_not_append };
    const latest_segment = segmentOf(latest_details) orelse return .{ .failed = .latest_not_append };
    var expected_sequence = latest_segment.sequence;

    var reversed: std.ArrayList(Segment) = .empty;
    // A broken chain returns a union value. Release partial segments on all exits.
    defer reversed.deinit(alloc);
    var i = entries.len;
    while (i > 0) {
        i -= 1;
        const entry = &entries[i];
        if (entry.kind != .compaction) continue;
        const details = entry.field("details") orelse return .{ .failed = .invalid_chain_entry };
        if (!isAppendDetails(details)) return .{ .failed = .invalid_chain_entry };
        const segment = segmentOf(details) orelse return .{ .failed = .invalid_chain_entry };
        if (segment.sequence != expected_sequence) return .{ .failed = .invalid_sequence };
        try reversed.append(alloc, segment);
        const chain_start = objectBool(details, "chainStart").?;
        if (chain_start) {
            if (segment.sequence != 1) return .{ .failed = .invalid_sequence };
            std.mem.reverse(Segment, reversed.items);
            return .{ .ok = try reversed.toOwnedSlice(alloc) };
        }
        if (expected_sequence == 0) return .{ .failed = .invalid_sequence };
        expected_sequence -= 1;
    }
    return .{ .failed = .missing_chain_start };
}

/// The projection of a branch: the summaries the provider context carries
/// instead of the one fallback summary.
pub const BranchProjection = struct {
    /// The id of the compaction entry the projection belongs to.
    entry_id: []const u8,
    /// The segments, in chain order.
    segments: []const Segment,
    /// The trailing summary the compaction kept. Empty when there is none.
    trailing: []const u8,

    pub fn deinit(self: *BranchProjection, alloc: Allocator) void {
        alloc.free(self.segments);
    }
};

/// The projection of the branch's latest compaction, when it is an append
/// chain. Null when the branch has no projection to apply.
pub fn branchProjection(alloc: Allocator, entries: []const pi.Entry) !?BranchProjection {
    const latest = findLatestCompaction(entries) orelse return null;
    const details = latest.field("details") orelse return null;
    if (!isAppendDetails(details)) return null;
    const chain = try collectActiveSegments(alloc, entries);
    const segments = switch (chain) {
        .ok => |list| list,
        .failed => return null,
    };
    errdefer alloc.free(segments);
    const trailing = std.mem.trim(u8, objectString(details, "trailingSummary") orelse "", " \t\r\n");
    return .{
        .entry_id = latest.id() orelse "",
        .segments = segments,
        .trailing = trailing,
    };
}

/// `projectAppendOnlyContext` (`src/core/compaction-chain.ts:560-606`): the
/// provider context with the fallback summary replaced by the chain's
/// segments and the trailing note.
pub fn projectAppendOnlyContext(alloc: Allocator, messages: []const pc.Message, entries: []const pi.Entry) ![]pc.Message {
    const latest = findLatestCompaction(entries) orelse return alloc.dupe(pc.Message, messages);
    const details = latest.field("details") orelse return alloc.dupe(pc.Message, messages);
    if (!isAppendDetails(details)) return alloc.dupe(pc.Message, messages);
    const summary = latest.compactionSummary() orelse return alloc.dupe(pc.Message, messages);
    const chain = try collectActiveSegments(alloc, entries);
    const segments = switch (chain) {
        .ok => |list| list,
        .failed => return alloc.dupe(pc.Message, messages),
    };
    defer alloc.free(segments);

    // The one message the fallback summary contributes.
    var fallback: ?usize = null;
    for (messages, 0..) |message, i| {
        switch (message) {
            .compaction_summary => |text| {
                if (!std.mem.eql(u8, text, summary)) continue;
                if (fallback != null) return alloc.dupe(pc.Message, messages);
                fallback = i;
            },
            else => {},
        }
    }
    const index = fallback orelse return alloc.dupe(pc.Message, messages);

    var out: std.ArrayList(pc.Message) = .empty;
    errdefer out.deinit(alloc);
    try out.appendSlice(alloc, messages[0..index]);
    for (segments) |segment| {
        try out.append(alloc, .{ .compaction_summary = segment.summary });
    }
    const trailing = std.mem.trim(u8, objectString(details, "trailingSummary") orelse "", " \t\r\n");
    if (trailing.len != 0) {
        try out.append(alloc, .{ .custom = .{ .string = trailing } });
    }
    try out.appendSlice(alloc, messages[index + 1 ..]);
    return out.toOwnedSlice(alloc);
}

// ---------------------------------------------------------------------------
// The retained tool output projection: `src/core/tool-output-budget.ts`.
// ---------------------------------------------------------------------------

/// `RetainedToolOutputProjection` (`src/core/tool-output-budget.ts:12-18`).
pub const RetainedProjection = struct {
    /// One omitted tool output.
    pub const Omission = struct {
        /// The id of the entry whose output was omitted.
        entry_id: []const u8,
        /// The marker that replaced the output.
        marker: []const u8,
    };
    omissions: []const Omission = &.{},
};

/// The marker of a tool output that names no entry
/// (`omissionMarker`, `src/core/tool-output-budget.ts:33-34`).
pub const omission_marker = "[Tool output text omitted from active context; use recall.]";

/// `omissionMarker` (`src/core/tool-output-budget.ts:33-34`). Caller frees.
pub fn omissionMarker(alloc: Allocator, recall_index: ?usize) ![]u8 {
    const index = recall_index orelse return alloc.dupe(u8, omission_marker);
    return std.fmt.allocPrint(alloc, "[Tool output text omitted from active context; recall #{d}.]", .{index});
}

/// `isRetainedToolOutputProjection` (`src/core/tool-output-budget.ts:54-81`).
pub fn isRetainedProjection(value: ?Value) bool {
    const obj = switch (value orelse return false) {
        .object => |o| o,
        else => return false,
    };
    if (obj.get("version")) |version| {
        const number = numberValue(version) orelse return false;
        if (number != 1) return false;
    } else return false;
    inline for (.{ "retainedTokens", "omittedTokens", "pendingCount" }) |key| {
        const count = objectNumber(value, key) orelse return false;
        if (!std.math.isFinite(count) or count < 0) return false;
        if (std.mem.eql(u8, key, "pendingCount") and count != @floor(count)) return false;
    }
    const omissions = obj.get("omissions") orelse return false;
    const items = switch (omissions) {
        .array => |array| array.items,
        else => return false,
    };
    for (items) |item| {
        const omission = switch (item) {
            .object => |o| o,
            else => return false,
        };
        const entry_id = omission.get("entryId") orelse return false;
        switch (entry_id) {
            .string => |text| {
                if (text.len == 0) return false;
            },
            else => return false,
        }
        const marker = omission.get("marker") orelse return false;
        switch (marker) {
            .string => |text| {
                if (text.len == 0) return false;
            },
            else => return false,
        }
    }
    return true;
}

/// `applyRetainedToolOutputProjection` (`src/core/tool-output-budget.ts:159-183`):
/// the marker that replaces the tool output of an entry, when the compaction
/// dropped it.
pub fn omissionFor(projection: RetainedProjection, entry_id: []const u8) ?[]const u8 {
    // The hook applies persisted replacements in order, including duplicates.
    var i = projection.omissions.len;
    while (i > 0) {
        i -= 1;
        const omission = projection.omissions[i];
        if (!std.mem.eql(u8, omission.entry_id, entry_id)) continue;
        return omission.marker;
    }
    return null;
}

/// The retained tool output projection a compaction's details carry
/// (`retainedToolOutputProjection`, `src/details.ts:44-55`). The omissions
/// borrow the details' strings; the slice is owned by the caller.
pub fn retainedProjectionOf(alloc: Allocator, details: ?Value) !?RetainedProjection {
    const value = objectValue(details, "retainedToolOutputProjection") orelse return null;
    if (!isRetainedProjection(value)) return null;
    // The validator above checked every field. Propagate allocation errors so
    // a failed projection cannot silently put omitted text back in a request.
    const items = value.object.get("omissions").?.array.items;
    const out = try alloc.alloc(RetainedProjection.Omission, items.len);
    for (out, items) |*saved, item| {
        saved.* = .{
            .entry_id = item.object.get("entryId").?.string,
            .marker = item.object.get("marker").?.string,
        };
    }
    return .{ .omissions = out };
}
