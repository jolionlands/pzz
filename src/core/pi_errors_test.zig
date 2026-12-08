//! CORE-06 CE1/CE2/CE3: replay of the frozen Pi 0.85.1 error-classification vectors.
//!
//! The fixture `providers/core06_vectors_reference.json` is the frozen CORE-06 oracle
//! output (schema `core06-oracle-fixture-v1`, 194 vectors: F-RETRY 100, F-OVERFLOW 71,
//! F-DELAY 23). F-RETRY/F-OVERFLOW invoke installed Pi 0.85.1 (Node 25.9.0, ICU
//! 78.2, V8 14.1.146.11, OpenAI 6.40.0); F-DELAY is source arithmetic only, not
//! observed AgentSession/provider retry or sleep. Its SHA is pinned, so a regenerated fixture
//! cannot be absorbed silently.
//!
//! Pi sources replayed here (byte-for-byte copies under `.parity-notes/pi/pi-ai/dist/utils/`):
//!   retry.js           9e344f7662b334de0cbc7e7eccf0faa5f3c645a50b5fd8383495df700841f81e
//!   overflow.js        5537cdf670ea8592a46a48a61c847f47a72dd9cab8505165b8e3abc9cba978d3
//!   provider-retry.js  f14a8cfb9a99901a7cde6d588fad11aa8030e409d760d76050e580b6dba5c3f5
//!
//! The vectors drive the pure helpers of `pi_errors.zig`; the stop-reason and
//! non-empty-text gates of `isRetryableAssistantError` stay at the integration edge,
//! exactly as the brief puts them (core-06-brief.md 4.2).
//!
//! The 71 F-OVERFLOW vectors are the Pi 0.85.1 answers, and Pi 1.4.0 reclassifies
//! two of them (P-04): `prompt (?:is )?too long` now matches without "is", and the
//! bodyless 400/413 pattern belongs to Cerebras alone. The Pi 1.4.0 oracle fixture
//! `providers/core06_overflow_140_reference.json` records the answer of Pi 1.4.0
//! for every one of the 71 vectors and names the two reclassified ids; the frozen
//! 0.85.1 answer still gates the 69 vectors Pi 1.4.0 leaves alone.
const std = @import("std");
const pi_errors = @import("pi_errors.zig");
const OhSnap = @import("ohsnap");
const oh = OhSnap{};

const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const Object = std.json.ObjectMap;

const reference = @embedFile("providers/core06_vectors_reference.json");

/// The Pi 1.4.0 overflow oracle (`providers/core06_overflow_140_reference.json`).
/// Pi 1.4.0 reclassifies two of the 71 frozen Pi 0.85.1 overflow vectors: the
/// "prompt (?:is )?too long" pattern now matches without "is", and the bodyless
/// 400/413 pattern belongs to Cerebras alone. The fixture records the answer of
/// Pi 1.4.0 for every one of the 71 vectors and names the reclassified ids.
const overflow_140_reference = @embedFile("providers/core06_overflow_140_reference.json");

/// Pinned: a regenerated oracle with another case count must be reviewed, not absorbed.
const reference_sha256 = "c0dcaedd249e99f6fcffe1b860b2583492ba0c7656f8181cb97971db73deec22";
const case_count: usize = 194;
const retry_cases: usize = 100;
const overflow_cases: usize = 71;
const delay_cases: usize = 23;
const retry_positives: usize = 45;

fn str(obj: Object, key: []const u8) ?[]const u8 {
    const value = obj.get(key) orelse return null;
    return switch (value) {
        .string => |s| s,
        else => null,
    };
}

fn num(obj: Object, key: []const u8) ?u64 {
    const value = obj.get(key) orelse return null;
    return switch (value) {
        .integer => |i| if (i < 0) null else @intCast(i),
        .float => |f| if (f < 0 or f != @trunc(f)) null else @intFromFloat(f),
        else => null,
    };
}

fn float(obj: Object, key: []const u8) ?f64 {
    const value = obj.get(key) orelse return null;
    return switch (value) {
        .integer => |i| @floatFromInt(i),
        .float => |f| f,
        else => null,
    };
}

fn flag(obj: Object, key: []const u8) ?bool {
    const value = obj.get(key) orelse return null;
    return switch (value) {
        .bool => |b| b,
        else => null,
    };
}

/// A missing or malformed fixture field is a test failure, never a panic.
fn needStr(obj: Object, key: []const u8) ![]const u8 {
    return str(obj, key) orelse error.TestUnexpectedResult;
}

fn needNum(obj: Object, key: []const u8) !u64 {
    return num(obj, key) orelse error.TestUnexpectedResult;
}

fn needFloat(obj: Object, key: []const u8) !f64 {
    return float(obj, key) orelse error.TestUnexpectedResult;
}

fn needFlag(obj: Object, key: []const u8) !bool {
    return flag(obj, key) orelse error.TestUnexpectedResult;
}

fn boolText(value: bool) []const u8 {
    return if (value) "true" else "false";
}

fn fixtureRoot(alloc: Allocator) !std.json.Parsed(Value) {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(reference, &digest, .{});
    const hex = std.fmt.bytesToHex(digest, .lower);
    try std.testing.expectEqualStrings(reference_sha256, &hex);
    return std.json.parseFromSlice(Value, alloc, reference, .{});
}

fn fixtureCases(root: Value) ![]const Value {
    const cases = root.object.get("cases") orelse return error.TestUnexpectedResult;
    return cases.array.items;
}

/// One record line per vector, plus a summary line: the ohsnap value of a group.
const Record = struct {
    lines: std.ArrayList(u8) = .empty,
    summary: std.ArrayList(u8) = .empty,

    fn deinit(self: *Record, alloc: Allocator) void {
        self.lines.deinit(alloc);
        self.summary.deinit(alloc);
    }

    fn add(self: *Record, alloc: Allocator, line: []const u8) !void {
        try self.lines.appendSlice(alloc, line);
        try self.lines.append(alloc, '\n');
    }

    /// The snapshot value: the summary line, then one line per vector.
    fn finish(self: *Record, alloc: Allocator) ![]u8 {
        const out = try alloc.alloc(u8, self.summary.items.len + self.lines.items.len);
        @memcpy(out[0..self.summary.items.len], self.summary.items);
        @memcpy(out[self.summary.items.len..], self.lines.items);
        return out;
    }
};

test "core-06 CE1 F-RETRY: 100 Pi retry-classification vectors are reproduced" {
    const alloc = std.testing.allocator;
    var parsed = try fixtureRoot(alloc);
    defer parsed.deinit();
    try std.testing.expectEqual(case_count, (try fixtureCases(parsed.value)).len);

    var record = Record{};
    defer record.deinit(alloc);
    var checked: usize = 0;
    var positives: usize = 0;
    var mismatches: usize = 0;
    var first_bad: ?[]const u8 = null;

    for (try fixtureCases(parsed.value)) |item| {
        const case = item.object;
        if (!std.mem.eql(u8, try needStr(case, "group"), "F-RETRY")) continue;
        const id = try needStr(case, "id");
        const input = (case.get("input") orelse return error.TestUnexpectedResult).object;
        const message = (input.get("message") orelse return error.TestUnexpectedResult).object;
        const stop = try needStr(message, "stopReason");
        const text = str(message, "errorMessage") orelse "";
        const want = try needFlag((case.get("output") orelse return error.TestUnexpectedResult).object, "isRetryableAssistantError");

        // pi-ai utils/retry.js:167-174 - an error stop with a non-empty text, not a
        // quota/billing exclusion, and one of the 41 transient patterns.
        const got = std.mem.eql(u8, stop, pi_errors.stop_error) and text.len > 0 and pi_errors.isRetryable(text);

        checked += 1;
        if (want) positives += 1;
        const line = try std.fmt.allocPrint(alloc, "{s}|isRetryableAssistantError={s}", .{ id, boolText(got) });
        defer alloc.free(line);
        const expected_line = try std.fmt.allocPrint(alloc, "{s}|isRetryableAssistantError={s}", .{ id, boolText(want) });
        defer alloc.free(expected_line);
        if (!std.mem.eql(u8, line, expected_line)) {
            mismatches += 1;
            if (first_bad == null) {
                first_bad = id;
                std.debug.print("F-RETRY {s}: expected {s}, got {s}\n", .{ id, expected_line, line });
            }
        }
        try record.add(alloc, line);
    }

    try std.testing.expectEqual(retry_cases, checked);
    try std.testing.expectEqual(retry_positives, positives);
    const summary = try std.fmt.allocPrint(alloc, "F-RETRY|cases={d}|isRetryableAssistantError=true:{d}|false:{d}", .{ checked, positives, checked - positives });
    defer alloc.free(summary);
    try record.summary.appendSlice(alloc, summary);
    if (mismatches != 0) {
        std.debug.print("F-RETRY: {d} of {d} vectors differ from the Pi oracle (first: {s})\n", .{ mismatches, checked, first_bad orelse "none" });
        return error.TestUnexpectedResult;
    }
    const value = try record.finish(alloc);
    defer alloc.free(value);
    try oh.snap(@src(),
        \\[]u8
        \\  "F-RETRY|cases=100|isRetryableAssistantError=true:45|false:55F-RETRY-001|isRetryableAssistantError=true
        \\F-RETRY-002|isRetryableAssistantError=false
        \\F-RETRY-003|isRetryableAssistantError=true
        \\F-RETRY-004|isRetryableAssistantError=false
        \\F-RETRY-005|isRetryableAssistantError=true
        \\F-RETRY-006|isRetryableAssistantError=false
        \\F-RETRY-007|isRetryableAssistantError=true
        \\F-RETRY-008|isRetryableAssistantError=false
        \\F-RETRY-009|isRetryableAssistantError=true
        \\F-RETRY-010|isRetryableAssistantError=false
        \\F-RETRY-011|isRetryableAssistantError=true
        \\F-RETRY-012|isRetryableAssistantError=false
        \\F-RETRY-013|isRetryableAssistantError=true
        \\F-RETRY-014|isRetryableAssistantError=false
        \\F-RETRY-015|isRetryableAssistantError=true
        \\F-RETRY-016|isRetryableAssistantError=false
        \\F-RETRY-017|isRetryableAssistantError=true
        \\F-RETRY-018|isRetryableAssistantError=false
        \\F-RETRY-019|isRetryableAssistantError=true
        \\F-RETRY-020|isRetryableAssistantError=false
        \\F-RETRY-021|isRetryableAssistantError=true
        \\F-RETRY-022|isRetryableAssistantError=false
        \\F-RETRY-023|isRetryableAssistantError=true
        \\F-RETRY-024|isRetryableAssistantError=false
        \\F-RETRY-025|isRetryableAssistantError=true
        \\F-RETRY-026|isRetryableAssistantError=false
        \\F-RETRY-027|isRetryableAssistantError=true
        \\F-RETRY-028|isRetryableAssistantError=false
        \\F-RETRY-029|isRetryableAssistantError=true
        \\F-RETRY-030|isRetryableAssistantError=false
        \\F-RETRY-031|isRetryableAssistantError=true
        \\F-RETRY-032|isRetryableAssistantError=false
        \\F-RETRY-033|isRetryableAssistantError=true
        \\F-RETRY-034|isRetryableAssistantError=false
        \\F-RETRY-035|isRetryableAssistantError=true
        \\F-RETRY-036|isRetryableAssistantError=false
        \\F-RETRY-037|isRetryableAssistantError=true
        \\F-RETRY-038|isRetryableAssistantError=false
        \\F-RETRY-039|isRetryableAssistantError=true
        \\F-RETRY-040|isRetryableAssistantError=false
        \\F-RETRY-041|isRetryableAssistantError=true
        \\F-RETRY-042|isRetryableAssistantError=false
        \\F-RETRY-043|isRetryableAssistantError=true
        \\F-RETRY-044|isRetryableAssistantError=false
        \\F-RETRY-045|isRetryableAssistantError=true
        \\F-RETRY-046|isRetryableAssistantError=false
        \\F-RETRY-047|isRetryableAssistantError=true
        \\F-RETRY-048|isRetryableAssistantError=false
        \\F-RETRY-049|isRetryableAssistantError=true
        \\F-RETRY-050|isRetryableAssistantError=false
        \\F-RETRY-051|isRetryableAssistantError=true
        \\F-RETRY-052|isRetryableAssistantError=false
        \\F-RETRY-053|isRetryableAssistantError=true
        \\F-RETRY-054|isRetryableAssistantError=false
        \\F-RETRY-055|isRetryableAssistantError=true
        \\F-RETRY-056|isRetryableAssistantError=false
        \\F-RETRY-057|isRetryableAssistantError=true
        \\F-RETRY-058|isRetryableAssistantError=false
        \\F-RETRY-059|isRetryableAssistantError=true
        \\F-RETRY-060|isRetryableAssistantError=false
        \\F-RETRY-061|isRetryableAssistantError=true
        \\F-RETRY-062|isRetryableAssistantError=false
        \\F-RETRY-063|isRetryableAssistantError=true
        \\F-RETRY-064|isRetryableAssistantError=false
        \\F-RETRY-065|isRetryableAssistantError=true
        \\F-RETRY-066|isRetryableAssistantError=false
        \\F-RETRY-067|isRetryableAssistantError=true
        \\F-RETRY-068|isRetryableAssistantError=false
        \\F-RETRY-069|isRetryableAssistantError=true
        \\F-RETRY-070|isRetryableAssistantError=false
        \\F-RETRY-071|isRetryableAssistantError=true
        \\F-RETRY-072|isRetryableAssistantError=false
        \\F-RETRY-073|isRetryableAssistantError=true
        \\F-RETRY-074|isRetryableAssistantError=false
        \\F-RETRY-075|isRetryableAssistantError=true
        \\F-RETRY-076|isRetryableAssistantError=false
        \\F-RETRY-077|isRetryableAssistantError=true
        \\F-RETRY-078|isRetryableAssistantError=false
        \\F-RETRY-079|isRetryableAssistantError=true
        \\F-RETRY-080|isRetryableAssistantError=false
        \\F-RETRY-081|isRetryableAssistantError=true
        \\F-RETRY-082|isRetryableAssistantError=false
        \\F-RETRY-083|isRetryableAssistantError=false
        \\F-RETRY-084|isRetryableAssistantError=false
        \\F-RETRY-085|isRetryableAssistantError=false
        \\F-RETRY-086|isRetryableAssistantError=false
        \\F-RETRY-087|isRetryableAssistantError=false
        \\F-RETRY-088|isRetryableAssistantError=false
        \\F-RETRY-089|isRetryableAssistantError=false
        \\F-RETRY-090|isRetryableAssistantError=false
        \\F-RETRY-091|isRetryableAssistantError=false
        \\F-RETRY-092|isRetryableAssistantError=false
        \\F-RETRY-093|isRetryableAssistantError=true
        \\F-RETRY-094|isRetryableAssistantError=false
        \\F-RETRY-095|isRetryableAssistantError=false
        \\F-RETRY-096|isRetryableAssistantError=false
        \\F-RETRY-097|isRetryableAssistantError=true
        \\F-RETRY-098|isRetryableAssistantError=true
        \\F-RETRY-099|isRetryableAssistantError=false
        \\F-RETRY-100|isRetryableAssistantError=true
        \\"
    ).expectEqual(value);
}

test "core-06 CE2 F-OVERFLOW: 71 Pi overflow-classification vectors are reproduced" {
    const alloc = std.testing.allocator;
    var parsed = try fixtureRoot(alloc);
    defer parsed.deinit();

    // The answer of Pi 1.4.0 for every one of the 71 vectors, and the ids it
    // reclassifies. The frozen 0.85.1 output still gates the 69 vectors Pi 1.4.0
    // leaves alone.
    var parsed140 = try std.json.parseFromSlice(Value, alloc, overflow_140_reference, .{});
    defer parsed140.deinit();
    var answers = std.StringHashMap(bool).init(alloc);
    defer answers.deinit();
    var reclassified = std.StringHashMap(void).init(alloc);
    defer reclassified.deinit();
    const root140 = parsed140.value.object;
    for ((root140.get("reclassified") orelse return error.TestUnexpectedResult).array.items) |row| {
        try reclassified.put(row.string, {});
    }
    for ((root140.get("cases") orelse return error.TestUnexpectedResult).array.items) |row| {
        const case140 = row.object;
        if (!std.mem.eql(u8, try needStr(case140, "group"), "F-OVERFLOW-140")) continue;
        const output140 = (case140.get("output") orelse return error.TestUnexpectedResult).object;
        try answers.put(try needStr(case140, "id"), try needFlag(output140, "isContextOverflow"));
    }
    try std.testing.expectEqual(@as(usize, 2), reclassified.count());

    var record = Record{};
    defer record.deinit(alloc);
    var checked: usize = 0;
    var overflow_true: usize = 0;
    var overflow_false: usize = 0;
    var recoverable_true: usize = 0;
    var mismatches: usize = 0;
    var first_bad: ?[]const u8 = null;

    for (try fixtureCases(parsed.value)) |item| {
        const case = item.object;
        if (!std.mem.eql(u8, try needStr(case, "group"), "F-OVERFLOW")) continue;
        const id = try needStr(case, "id");
        const input = (case.get("input") orelse return error.TestUnexpectedResult).object;
        const message = (input.get("message") orelse return error.TestUnexpectedResult).object;
        const stop = try needStr(message, "stopReason");
        const text = str(message, "errorMessage") orelse "";
        const usage = (message.get("usage") orelse return error.TestUnexpectedResult).object;
        const input_tokens = try needNum(usage, "input");
        const cache_read = try needNum(usage, "cacheRead");
        const output_tokens = try needNum(usage, "output");
        const context_window = num(input, "contextWindow") orelse 0;
        const desired_max_output = num(input, "desiredMaxOutput") orelse 0;
        const output = (case.get("output") orelse return error.TestUnexpectedResult).object;
        const want_0851 = try needFlag(output, "isContextOverflow");
        const want_recoverable = try needFlag(output, "isRecoverableLength");
        // Pi 1.4.0 is the ported behaviour: its answer is the expectation, and
        // it must still agree with the frozen 0.85.1 answer everywhere Pi 1.4.0
        // did not reclassify the vector.
        const want_overflow = answers.get(id) orelse return error.TestUnexpectedResult;
        if (!reclassified.contains(id)) try std.testing.expectEqual(want_0851, want_overflow);

        // pi-ai utils/overflow.js:118-152 - error text, silent overflow (stop) and
        // length-stop overflow; isRecoverableLength is overflow.js:163-165.
        const got_overflow = pi_errors.isContextOverflow(stop, text, input_tokens, cache_read, output_tokens, context_window);
        const got_recoverable = pi_errors.isRecoverableLength(stop, output_tokens, desired_max_output);

        checked += 1;
        if (want_overflow) overflow_true += 1 else overflow_false += 1;
        if (want_recoverable) recoverable_true += 1;
        const line = try std.fmt.allocPrint(alloc, "{s}|isContextOverflow={s}|isRecoverableLength={s}", .{ id, boolText(got_overflow), boolText(got_recoverable) });
        defer alloc.free(line);
        const expected_line = try std.fmt.allocPrint(alloc, "{s}|isContextOverflow={s}|isRecoverableLength={s}", .{ id, boolText(want_overflow), boolText(want_recoverable) });
        defer alloc.free(expected_line);
        if (!std.mem.eql(u8, line, expected_line)) {
            mismatches += 1;
            if (first_bad == null) {
                first_bad = id;
                std.debug.print("F-OVERFLOW {s}: expected {s}, got {s}\n", .{ id, expected_line, line });
            }
        }
        try record.add(alloc, line);
    }

    try std.testing.expectEqual(overflow_cases, checked);
    try std.testing.expectEqual(@as(usize, 30), overflow_true);
    try std.testing.expectEqual(@as(usize, 41), overflow_false);
    try std.testing.expectEqual(@as(usize, 1), recoverable_true);
    const summary = try std.fmt.allocPrint(alloc, "F-OVERFLOW|cases={d}|isContextOverflow=true:{d}|false:{d}|isRecoverableLength=true:{d}|false:{d}", .{ checked, overflow_true, overflow_false, recoverable_true, checked - recoverable_true });
    defer alloc.free(summary);
    try record.summary.appendSlice(alloc, summary);
    if (mismatches != 0) {
        std.debug.print("F-OVERFLOW: {d} of {d} vectors differ from the Pi oracle (first: {s})\n", .{ mismatches, checked, first_bad orelse "none" });
        return error.TestUnexpectedResult;
    }
    const value = try record.finish(alloc);
    defer alloc.free(value);
    try oh.snap(@src(),
        \\[]u8
        \\  "F-OVERFLOW|cases=71|isContextOverflow=true:30|false:41|isRecoverableLength=true:1|false:70F-OVERFLOW-001|isContextOverflow=true|isRecoverableLength=false
        \\F-OVERFLOW-002|isContextOverflow=false|isRecoverableLength=false
        \\F-OVERFLOW-003|isContextOverflow=true|isRecoverableLength=false
        \\F-OVERFLOW-004|isContextOverflow=false|isRecoverableLength=false
        \\F-OVERFLOW-005|isContextOverflow=true|isRecoverableLength=false
        \\F-OVERFLOW-006|isContextOverflow=false|isRecoverableLength=false
        \\F-OVERFLOW-007|isContextOverflow=true|isRecoverableLength=false
        \\F-OVERFLOW-008|isContextOverflow=false|isRecoverableLength=false
        \\F-OVERFLOW-009|isContextOverflow=true|isRecoverableLength=false
        \\F-OVERFLOW-010|isContextOverflow=false|isRecoverableLength=false
        \\F-OVERFLOW-011|isContextOverflow=true|isRecoverableLength=false
        \\F-OVERFLOW-012|isContextOverflow=false|isRecoverableLength=false
        \\F-OVERFLOW-013|isContextOverflow=true|isRecoverableLength=false
        \\F-OVERFLOW-014|isContextOverflow=false|isRecoverableLength=false
        \\F-OVERFLOW-015|isContextOverflow=true|isRecoverableLength=false
        \\F-OVERFLOW-016|isContextOverflow=false|isRecoverableLength=false
        \\F-OVERFLOW-017|isContextOverflow=true|isRecoverableLength=false
        \\F-OVERFLOW-018|isContextOverflow=false|isRecoverableLength=false
        \\F-OVERFLOW-019|isContextOverflow=true|isRecoverableLength=false
        \\F-OVERFLOW-020|isContextOverflow=false|isRecoverableLength=false
        \\F-OVERFLOW-021|isContextOverflow=true|isRecoverableLength=false
        \\F-OVERFLOW-022|isContextOverflow=false|isRecoverableLength=false
        \\F-OVERFLOW-023|isContextOverflow=true|isRecoverableLength=false
        \\F-OVERFLOW-024|isContextOverflow=false|isRecoverableLength=false
        \\F-OVERFLOW-025|isContextOverflow=true|isRecoverableLength=false
        \\F-OVERFLOW-026|isContextOverflow=false|isRecoverableLength=false
        \\F-OVERFLOW-027|isContextOverflow=true|isRecoverableLength=false
        \\F-OVERFLOW-028|isContextOverflow=false|isRecoverableLength=false
        \\F-OVERFLOW-029|isContextOverflow=true|isRecoverableLength=false
        \\F-OVERFLOW-030|isContextOverflow=false|isRecoverableLength=false
        \\F-OVERFLOW-031|isContextOverflow=true|isRecoverableLength=false
        \\F-OVERFLOW-032|isContextOverflow=false|isRecoverableLength=false
        \\F-OVERFLOW-033|isContextOverflow=true|isRecoverableLength=false
        \\F-OVERFLOW-034|isContextOverflow=false|isRecoverableLength=false
        \\F-OVERFLOW-035|isContextOverflow=true|isRecoverableLength=false
        \\F-OVERFLOW-036|isContextOverflow=false|isRecoverableLength=false
        \\F-OVERFLOW-037|isContextOverflow=true|isRecoverableLength=false
        \\F-OVERFLOW-038|isContextOverflow=false|isRecoverableLength=false
        \\F-OVERFLOW-039|isContextOverflow=true|isRecoverableLength=false
        \\F-OVERFLOW-040|isContextOverflow=true|isRecoverableLength=false
        \\F-OVERFLOW-041|isContextOverflow=true|isRecoverableLength=false
        \\F-OVERFLOW-042|isContextOverflow=false|isRecoverableLength=false
        \\F-OVERFLOW-043|isContextOverflow=true|isRecoverableLength=false
        \\F-OVERFLOW-044|isContextOverflow=false|isRecoverableLength=false
        \\F-OVERFLOW-045|isContextOverflow=true|isRecoverableLength=false
        \\F-OVERFLOW-046|isContextOverflow=false|isRecoverableLength=false
        \\F-OVERFLOW-047|isContextOverflow=true|isRecoverableLength=false
        \\F-OVERFLOW-048|isContextOverflow=false|isRecoverableLength=false
        \\F-OVERFLOW-049|isContextOverflow=false|isRecoverableLength=false
        \\F-OVERFLOW-050|isContextOverflow=false|isRecoverableLength=false
        \\F-OVERFLOW-051|isContextOverflow=false|isRecoverableLength=false
        \\F-OVERFLOW-052|isContextOverflow=false|isRecoverableLength=false
        \\F-OVERFLOW-053|isContextOverflow=false|isRecoverableLength=false
        \\F-OVERFLOW-054|isContextOverflow=false|isRecoverableLength=false
        \\F-OVERFLOW-055|isContextOverflow=false|isRecoverableLength=false
        \\F-OVERFLOW-056|isContextOverflow=true|isRecoverableLength=false
        \\F-OVERFLOW-057|isContextOverflow=true|isRecoverableLength=false
        \\F-OVERFLOW-058|isContextOverflow=false|isRecoverableLength=false
        \\F-OVERFLOW-059|isContextOverflow=false|isRecoverableLength=false
        \\F-OVERFLOW-060|isContextOverflow=false|isRecoverableLength=false
        \\F-OVERFLOW-061|isContextOverflow=true|isRecoverableLength=false
        \\F-OVERFLOW-062|isContextOverflow=true|isRecoverableLength=false
        \\F-OVERFLOW-063|isContextOverflow=true|isRecoverableLength=false
        \\F-OVERFLOW-064|isContextOverflow=false|isRecoverableLength=false
        \\F-OVERFLOW-065|isContextOverflow=false|isRecoverableLength=false
        \\F-OVERFLOW-066|isContextOverflow=false|isRecoverableLength=true
        \\F-OVERFLOW-067|isContextOverflow=false|isRecoverableLength=false
        \\F-OVERFLOW-068|isContextOverflow=false|isRecoverableLength=false
        \\F-OVERFLOW-069|isContextOverflow=false|isRecoverableLength=false
        \\F-OVERFLOW-070|isContextOverflow=false|isRecoverableLength=false
        \\F-OVERFLOW-071|isContextOverflow=false|isRecoverableLength=false
        \\"
    ).expectEqual(value);
}

test "core-06 CE3 F-DELAY: 23 Pi delay-arithmetic vectors are reproduced" {
    const alloc = std.testing.allocator;
    var parsed = try fixtureRoot(alloc);
    defer parsed.deinit();

    var record = Record{};
    defer record.deinit(alloc);
    var checked: usize = 0;
    var agent_delays: usize = 0;
    var provider_delays: usize = 0;
    var mismatches: usize = 0;
    var first_bad: ?[]const u8 = null;

    for (try fixtureCases(parsed.value)) |item| {
        const case = item.object;
        if (!std.mem.eql(u8, try needStr(case, "group"), "F-DELAY")) continue;
        const id = try needStr(case, "id");
        const input = (case.get("input") orelse return error.TestUnexpectedResult).object;
        const output = (case.get("output") orelse return error.TestUnexpectedResult).object;

        var line: []u8 = undefined;
        var expected_line: []u8 = undefined;
        if (input.get("attempt") != null) {
            // Pi 1.4.0 source arithmetic: `retryDelayMs(policy, attempt)` of
            // pi-ai/dist/utils/retry.js:108-112, with the default 60000 ms ceiling.
            const attempt = try needNum(input, "attempt");
            const base = try needNum(input, "baseDelayMs");
            const want = try needNum(output, "delayMs");
            const got = pi_errors.retryDelayMs(.{ .base_delay_ms = @floatFromInt(base) }, @intCast(attempt));
            line = try std.fmt.allocPrint(alloc, "{s}|delayMs={d}", .{ id, got });
            expected_line = try std.fmt.allocPrint(alloc, "{s}|delayMs={d}", .{ id, want });
            agent_delays += 1;
        } else {
            // Provider level: min(0.5 * 2 ** retryIndex, 8) * 1000 with a jitter of
            // (1 - random * 0.25) (pi-ai utils/provider-retry.js:39-42).
            const retry_index = try needNum(input, "retryIndex");
            const want = try needNum(output, "ceilingMs");
            const jitter = (output.get("jitterFactor") orelse return error.TestUnexpectedResult).object;
            const want_lower = try needFloat(jitter, "lowerExclusive");
            const want_upper = try needFloat(jitter, "upperInclusive");
            const got = pi_errors.providerDelayCeilingMs(@intCast(retry_index));
            if (pi_errors.provider_jitter_lower_exclusive != want_lower or pi_errors.provider_jitter_upper_inclusive != want_upper) {
                mismatches += 1;
                if (first_bad == null) {
                    first_bad = id;
                    std.debug.print("F-DELAY {s}: jitter bounds differ\n", .{id});
                }
            }
            line = try std.fmt.allocPrint(alloc, "{s}|ceilingMs={d}|jitterFactor={d}..{d}", .{ id, got, pi_errors.provider_jitter_lower_exclusive, pi_errors.provider_jitter_upper_inclusive });
            expected_line = try std.fmt.allocPrint(alloc, "{s}|ceilingMs={d}|jitterFactor={d}..{d}", .{ id, want, want_lower, want_upper });
            provider_delays += 1;
        }
        defer alloc.free(line);
        defer alloc.free(expected_line);

        checked += 1;
        if (!std.mem.eql(u8, line, expected_line)) {
            mismatches += 1;
            if (first_bad == null) {
                first_bad = id;
                std.debug.print("F-DELAY {s}: expected {s}, got {s}\n", .{ id, expected_line, line });
            }
        }
        try record.add(alloc, line);
    }

    try std.testing.expectEqual(delay_cases, checked);
    try std.testing.expectEqual(@as(usize, 16), agent_delays);
    try std.testing.expectEqual(@as(usize, 7), provider_delays);
    const summary = try std.fmt.allocPrint(alloc, "F-DELAY|cases={d}|delayMs:{d}|ceilingMs:{d}", .{ checked, agent_delays, provider_delays });
    defer alloc.free(summary);
    try record.summary.appendSlice(alloc, summary);
    if (mismatches != 0) {
        std.debug.print("F-DELAY: {d} of {d} vectors differ from the Pi oracle (first: {s})\n", .{ mismatches, checked, first_bad orelse "none" });
        return error.TestUnexpectedResult;
    }
    const value = try record.finish(alloc);
    defer alloc.free(value);
    try oh.snap(@src(),
        \\[]u8
        \\  "F-DELAY|cases=23|delayMs:16|ceilingMs:7F-DELAY-001|delayMs=1
        \\F-DELAY-002|delayMs=2
        \\F-DELAY-003|delayMs=4
        \\F-DELAY-004|delayMs=8
        \\F-DELAY-005|delayMs=500
        \\F-DELAY-006|delayMs=1000
        \\F-DELAY-007|delayMs=2000
        \\F-DELAY-008|delayMs=4000
        \\F-DELAY-009|delayMs=2000
        \\F-DELAY-010|delayMs=4000
        \\F-DELAY-011|delayMs=8000
        \\F-DELAY-012|delayMs=16000
        \\F-DELAY-013|delayMs=3000
        \\F-DELAY-014|delayMs=6000
        \\F-DELAY-015|delayMs=12000
        \\F-DELAY-016|delayMs=24000
        \\F-DELAY-017|ceilingMs=500|jitterFactor=0.75..1
        \\F-DELAY-018|ceilingMs=1000|jitterFactor=0.75..1
        \\F-DELAY-019|ceilingMs=2000|jitterFactor=0.75..1
        \\F-DELAY-020|ceilingMs=4000|jitterFactor=0.75..1
        \\F-DELAY-021|ceilingMs=8000|jitterFactor=0.75..1
        \\F-DELAY-022|ceilingMs=8000|jitterFactor=0.75..1
        \\F-DELAY-023|ceilingMs=8000|jitterFactor=0.75..1
        \\"
    ).expectEqual(value);
}

test "core-06 CE3 texts: the exact Pi error texts are byte-identical" {
    var length_buf: [256]u8 = undefined;
    var reason_buf: [64]u8 = undefined;
    const length_text = try pi_errors.length_failure("read", &length_buf);
    const reason_text = try pi_errors.finish_reason_error("content_filter", &reason_buf);
    const record = try std.fmt.allocPrint(std.testing.allocator, "lengthFailure={s}\nstreamEndedWithoutFinish={s}\nfinishReasonError={s}", .{ length_text, pi_errors.stream_ended_without_finish, reason_text });
    defer std.testing.allocator.free(record);
    try oh.snap(@src(),
        \\[]u8
        \\  "lengthFailure=Tool call "read" was not executed: the response hit the output token limit, so its arguments may be truncated. Re-issue the tool call with complete arguments.
        \\streamEndedWithoutFinish=Stream ended without finish_reason
        \\finishReasonError=Provider finish_reason: content_filter"
    ).expectEqual(record);
}

// Extra boundary coverage supplements, and does not replace, the pinned vectors.
test "core-06 CE1 UTF16 optional units and malformed UTF8 are bounded" {
    var text = [_]u8{ 'r', 'a', 't', 'e', 0, 'l', 'i', 'm', 'i', 't' };
    for (0..256) |byte| {
        text[4] = @intCast(byte);
        try std.testing.expectEqual(byte != '\n' and byte != '\r', pi_errors.isRetryable(&text));
    }
    try std.testing.expect(pi_errors.isRetryable("rate\xc3\xa9limit"));
    try std.testing.expect(!pi_errors.isRetryable("rate\xf0\x9f\x98\x80limit"));
    try std.testing.expect(!pi_errors.isRetryable("rate\xe2\x80\xa8limit"));
    try std.testing.expect(!pi_errors.isRetryable("rate\xe2\x80\xa9limit"));
    try std.testing.expect(!pi_errors.isRetryable("503 BILLING exhausted"));
}

test "core-06 CE2 anchors whitespace exclusions and JS token arithmetic" {
    try std.testing.expect(pi_errors.isOverflowText("413\xef\xbb\xbfstatus code\xe2\x80\xa8(no body)"));
    try std.testing.expect(!pi_errors.isOverflowText("prefix 413 (no body)"));
    try std.testing.expect(pi_errors.isOverflowText("request_too_large"));
    try std.testing.expect(!pi_errors.isOverflowText("Service unavailable: request_too_large"));
    try std.testing.expect(!pi_errors.isOverflowText("request_too_large rate limit"));
    try std.testing.expect(!pi_errors.isOverflowText("input token count\nexceeds the maximum"));
    try std.testing.expect(!pi_errors.isOverflowText("maximum prompt length is \xd9\xa1"));
    try std.testing.expect(pi_errors.isContextOverflow("stop", "", std.math.maxInt(u64), std.math.maxInt(u64), 0, std.math.maxInt(u64)));
    try std.testing.expect(!pi_errors.isContextOverflow("stop", "", 9_007_199_254_740_992, 1, 0, 9_007_199_254_740_992));
    try std.testing.expect(!pi_errors.isRecoverableLength("length", 9_007_199_254_740_992, 9_007_199_254_740_993));
    try std.testing.expect(!pi_errors.isContextOverflow("toolUse", "prompt is too long", 200, 0, 0, 100));
    try std.testing.expect(!pi_errors.isContextOverflow("stop", "", 200, 0, 0, 0));
}

test "core-06 CE3 arithmetic preserves JS results before scheduler conversion" {
    // Pi 1.4.0 `retryDelayMs` (pi-ai/dist/utils/retry.js:108-112): the exponential
    // delay, the safe-integer guard and the `maxAgentDelayMs` ceiling (60000 ms).
    try std.testing.expectEqual(@as(f64, 60000), pi_errors.retryDelayMs(.{ .base_delay_ms = 2.5 }, 0));
    try std.testing.expectEqual(@as(f64, 3), pi_errors.retryDelayMs(.{ .base_delay_ms = 1.5 }, 2));
    try std.testing.expectEqual(@as(f64, -8), pi_errors.retryDelayMs(.{ .base_delay_ms = -2 }, 3));
    try std.testing.expectEqual(@as(f64, 0), pi_errors.retryDelayMs(.{ .base_delay_ms = 0 }, 64));
    try std.testing.expectEqual(@as(f64, 60000), pi_errors.retryDelayMs(.{ .base_delay_ms = 2 }, 1024));
    try std.testing.expectEqual(@as(f64, 60000), pi_errors.retryDelayMs(.{ .base_delay_ms = 1 }, std.math.maxInt(u32)));
    try std.testing.expectEqual(@as(f64, 60000), pi_errors.retryDelayMs(.{ .base_delay_ms = 0 }, 1025));
    try std.testing.expectEqual(@as(f64, 60000), pi_errors.retryDelayMs(.{ .base_delay_ms = std.math.nan(f64) }, 1));
    try std.testing.expectEqual(@as(u64, 8000), pi_errors.providerDelayCeilingMs(std.math.maxInt(u32)));
}

test "core-06 CE3 bounded caller buffers report insufficient space" {
    var small: [4]u8 = undefined;
    try std.testing.expectError(error.NoSpaceLeft, pi_errors.length_failure("read", &small));
    try std.testing.expectError(error.NoSpaceLeft, pi_errors.finish_reason_error("error", &small));
    var empty: [0]u8 = .{};
    try std.testing.expectError(error.NoSpaceLeft, pi_errors.finish_reason_error("", &empty));
}
