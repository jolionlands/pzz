//! P17 final-review lesser REDs, part 2 (tests only, frozen before the fix).
//! Filter: `P17 review lesser2`. Pin: pi-blackhole 0.5.3.
//!
//! 1. `/blackhole-memory status` progress (`src/commands/memory.ts:174-177`,
//!    `src/om/ledger/progress.ts:55-198`, `src/om/tokens.ts:15-17,51-70`):
//!    source tokens after the latest valid coverage marker; compaction progress
//!    without usage counts every source entry.
//! 2. Manual mode (`isManualMode`, `src/core/unified-config.ts:939`;
//!    `migrateOldKnobs` `:637-666`): pending `coversUpToId` overrides progress,
//!    ` [manual]` replaces the trigger, and the pending block is shown
//!    (`src/commands/memory.ts:179-245`).
//! 3. Allocation failures propagate (no `catch` that turns OOM into a
//!    fallback): status parse, recall parse, compaction text and details.
//! 4. Cleanup (`src/om/cleanup.ts:44-60,154-200`): `-pending.stale.json` files
//!    are scanned, and `settings.json` `sessionDir` adds a session directory.
const std = @import("std");
const iog = @import("iog");
const bh = @import("../app/blackhole.zig");

const header = "{\"type\":\"session\",\"version\":3,\"id\":\"s1\",\"timestamp\":\"2026-11-03T09:00:00.000Z\",\"cwd\":\"/work\"}\n";

fn user(comptime id: []const u8, comptime chars: usize) []const u8 {
    return "{\"type\":\"message\",\"id\":\"" ++ id ++ "\",\"parentId\":null,\"timestamp\":\"2026-11-03T10:00:00.000Z\",\"message\":{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":\"" ++ @as([chars]u8, @splat('x')) ++ "\"}]}}\n";
}

const obs_cover_e0 = "{\"type\":\"custom\",\"id\":\"m1\",\"parentId\":null,\"timestamp\":\"2026-11-03T10:10:00.000Z\",\"customType\":\"om.observations.recorded\",\"data\":{\"observations\":[{\"id\":\"abcdef123456\",\"content\":\"c\",\"timestamp\":\"2026-11-03 10:10\",\"relevance\":\"high\",\"sourceEntryIds\":[\"e0\"],\"tokenCount\":1}],\"coversUpToId\":\"e0\"}}\n";
/// An empty observation batch is not valid coverage (`progress.ts:62`).
const empty_cover_e2 = "{\"type\":\"custom\",\"id\":\"m2\",\"parentId\":null,\"timestamp\":\"2026-11-03T10:11:00.000Z\",\"customType\":\"om.observations.recorded\",\"data\":{\"observations\":[],\"coversUpToId\":\"e2\"}}\n";

/// e0 = 100 tokens, e2 = 20 tokens (ceil(chars/4)).
const progress_session = header ++ user("e0", 400) ++ obs_cover_e0 ++ user("e2", 80) ++ empty_cover_e2;

fn has(text: []const u8, needle: []const u8) !void {
    if (std.mem.indexOf(u8, text, needle) == null) {
        std.debug.print("missing: {s}\n--- in ---\n{s}\n", .{ needle, text });
        return error.TestExpectedSubstring;
    }
}

test "P17 review lesser2 status progress counts source tokens since coverage" {
    const a = std.testing.allocator;
    const env: bh.Env = .{ .alloc = a, .session_bytes = progress_session };
    const status = try bh.run(env, "blackhole-memory", "status");
    defer a.free(status);
    try has(status, "Observer:       ~20 tokens (triggers at 15,000)");
    try has(status, "Reflector:      ~120 tokens (triggers at 25,000)");
    try has(status, "(120/25,000 new tokens)");
    try has(status, "Compaction:     ~120 tokens (triggers at ");
}

test "P17 review lesser2 status compaction progress starts at firstKeptEntryId" {
    const a = std.testing.allocator;
    const compaction = "{\"type\":\"compaction\",\"id\":\"c1\",\"parentId\":null,\"timestamp\":\"2026-11-03T10:20:00.000Z\",\"summary\":\"s\",\"firstKeptEntryId\":\"e2\",\"tokensBefore\":1}\n";
    const bytes = comptime (header ++ user("e0", 400) ++ user("e2", 80) ++ compaction ++ user("e3", 40));
    const env: bh.Env = .{ .alloc = a, .session_bytes = bytes };
    const status = try bh.run(env, "blackhole-memory", "status");
    defer a.free(status);
    // e2 (20) + e3 (10); the compaction entry is not a source entry.
    try has(status, "Compaction:     ~30 tokens (triggers at ");
}

fn manualStatus(config_json: []const u8, pending: ?[]const u8) ![]u8 {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try iog.makePath(tmp.dir, "pi-blackhole");
    if (pending) |raw| try iog.writeFile(tmp.dir, "pi-blackhole/s1-pending.json", raw);
    const agent = try iog.realpathAlloc(a, tmp.dir, ".");
    defer a.free(agent);
    var parsed = try bh.parseConfig(a, config_json);
    defer parsed.deinit();
    const env: bh.Env = .{ .alloc = a, .agent_dir = agent, .session_id = "s1", .session_bytes = progress_session, .config = parsed.cfg };
    return bh.run(env, "blackhole-memory", "status");
}

const pending_obs_e2 = "{\"observation\":{\"coversUpToId\":\"e2\",\"data\":{\"observations\":[{\"id\":\"p1\",\"content\":\"c\",\"timestamp\":\"?\",\"relevance\":\"low\",\"sourceEntryIds\":[\"e2\"],\"tokenCount\":1}],\"coversUpToId\":\"e2\"}}}";

test "P17 review lesser2 manual mode: pending coverage, [manual] and pending block" {
    const a = std.testing.allocator;
    const status = try manualStatus("{\"compaction\":\"manual\"}", pending_obs_e2);
    defer a.free(status);
    try has(status, "Observer:       ~0 tokens (triggers at 15,000)");
    try has(status, "Reflector:      ~120 tokens");
    try has(status, "Compaction:     ~120 tokens [manual]\n");
    try has(status, "\n\n── Pending (manual mode) ──\nObservation:  waiting in pending.json\nPreamble cap: 12,000 tokens for observations (30% of 40,000 chunk)\nRun /blackhole to flush and compact.");
    try std.testing.expect(std.mem.indexOf(u8, status, "Reflection:   waiting") == null);
}

test "P17 review lesser2 manual mode: noAutoCompact and explicit preamble cap" {
    const a = std.testing.allocator;
    const status = try manualStatus("{\"noAutoCompact\":true,\"observerPreambleMaxTokens\":5000}", pending_obs_e2);
    defer a.free(status);
    try has(status, " [manual]");
    try has(status, "Preamble cap: 5,000 tokens for observations\nRun /blackhole to flush and compact.");
}

test "P17 review lesser2 manual mode without pending data has no pending block" {
    const a = std.testing.allocator;
    const status = try manualStatus("{\"compaction\":\"manual\"}", null);
    defer a.free(status);
    try has(status, " [manual]");
    try std.testing.expect(std.mem.indexOf(u8, status, "Pending (manual mode)") == null);
}

fn statusAllocationCase(fail: std.mem.Allocator) !void {
    const env: bh.Env = .{ .alloc = fail, .session_bytes = progress_session };
    const text = try bh.run(env, "blackhole-memory", "status");
    fail.free(text);
}

test "P17 review lesser2 OOM: memory status propagates allocation failures" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, statusAllocationCase, .{});
}

fn recallAllocationCase(fail: std.mem.Allocator) !void {
    const env: bh.Env = .{ .alloc = fail, .session_bytes = progress_session };
    const text = try bh.run(env, "blackhole-recall", "xxxx");
    fail.free(text);
}

test "P17 review lesser2 OOM: recall query propagates allocation failures" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, recallAllocationCase, .{});
}

const compact_session = header ++
    "{\"type\":\"message\",\"id\":\"e0\",\"parentId\":null,\"timestamp\":\"2026-11-03T10:00:00.000Z\",\"message\":{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":\"please port the recall tool\"}]}}\n" ++
    "{\"type\":\"message\",\"id\":\"e1\",\"parentId\":null,\"timestamp\":\"2026-11-03T10:01:00.000Z\",\"message\":{\"role\":\"assistant\",\"content\":[{\"type\":\"text\",\"text\":\"reading the package\"}]}}\n" ++
    "{\"type\":\"message\",\"id\":\"e2\",\"parentId\":null,\"timestamp\":\"2026-11-03T10:02:00.000Z\",\"message\":{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":\"now write the ledger\"}]}}\n" ++
    "{\"type\":\"message\",\"id\":\"e3\",\"parentId\":null,\"timestamp\":\"2026-11-03T10:03:00.000Z\",\"message\":{\"role\":\"assistant\",\"content\":[{\"type\":\"text\",\"text\":\"ledger written\"}]}}\n";

fn compactAllocationCase(fail: std.mem.Allocator, dir: std.Io.Dir) !void {
    try iog.writeFile(dir, "s1.jsonl", compact_session);
    var cfg: bh.Config = .{};
    const text = (try bh.compactSession(fail, dir, "s1", 1_760_000_000_000, &cfg, null)) orelse return error.TestUnexpectedResult;
    fail.free(text);
}

test "P17 review lesser2 OOM: compaction (compile, kept text, details) propagates allocation failures" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try std.testing.checkAllAllocationFailures(std.testing.allocator, compactAllocationCase, .{tmp.dir});
}

const live_s1 = "{\"type\":\"session\",\"version\":3,\"id\":\"s1\",\"timestamp\":\"2026-11-03T09:00:00.000Z\",\"cwd\":\"/work\"}\n";
const live_s2 = "{\"type\":\"session\",\"version\":3,\"id\":\"s2\",\"timestamp\":\"2026-11-03T09:00:00.000Z\",\"cwd\":\"/work\"}\n";

test "P17 review lesser2 cleanup scans stale backups" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try iog.makePath(tmp.dir, "pi-blackhole");
    try iog.makePath(tmp.dir, "sessions");
    try iog.writeFile(tmp.dir, "sessions/live.jsonl", live_s1);
    try iog.writeFile(tmp.dir, "pi-blackhole/s1-pending.stale.json", "{}");
    try iog.writeFile(tmp.dir, "pi-blackhole/orphan33-pending.stale.json", "{}");
    const agent = try iog.realpathAlloc(a, tmp.dir, ".");
    defer a.free(agent);
    const env: bh.Env = .{ .alloc = a, .agent_dir = agent };
    const text = try bh.run(env, "blackhole", "cleanup");
    defer a.free(text);
    try std.testing.expect(std.mem.startsWith(u8, text, "Orphaned pending files: 1 ("));
    try has(text, "  orphan33… stale  ");
    try std.testing.expect(std.mem.indexOf(u8, text, "s1…") == null);
    try iog.access(tmp.dir, "pi-blackhole/orphan33-pending.stale.json");
}

test "P17 review lesser2 cleanup reads sessionDir from settings.json" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try iog.makePath(tmp.dir, "agent/pi-blackhole");
    try iog.makePath(tmp.dir, "agent/sessions");
    try iog.makePath(tmp.dir, "custom/nested");
    try iog.writeFile(tmp.dir, "agent/sessions/live.jsonl", live_s1);
    try iog.writeFile(tmp.dir, "custom/nested/other.jsonl", live_s2);
    try iog.writeFile(tmp.dir, "agent/pi-blackhole/s2-pending.json", "{}");
    try iog.writeFile(tmp.dir, "agent/pi-blackhole/orphan44-pending.json", "{}");
    const root = try iog.realpathAlloc(a, tmp.dir, ".");
    defer a.free(root);
    const custom = try std.fs.path.join(a, &.{ root, "custom" });
    defer a.free(custom);
    // The settings file has to be real JSON: on Windows `custom` holds `\`
    // separators, and interpolating them raw made an invalid document
    // (`\U`, `\A`, ... are escapes), so `readSettingsSessionDir` - like the
    // package's `JSON.parse` - saw no override and the custom session dir was
    // never scanned. Serializing the object escapes the path.
    var settings_obj: std.json.ObjectMap = .empty;
    defer settings_obj.deinit(a);
    try settings_obj.put(a, "sessionDir", .{ .string = custom });
    const settings = try std.json.Stringify.valueAlloc(a, std.json.Value{ .object = settings_obj }, .{});
    defer a.free(settings);
    try iog.writeFile(tmp.dir, "agent/settings.json", settings);
    const agent = try std.fs.path.join(a, &.{ root, "agent" });
    defer a.free(agent);
    const env: bh.Env = .{ .alloc = a, .agent_dir = agent };
    const text = try bh.run(env, "blackhole", "cleanup");
    defer a.free(text);
    try std.testing.expect(std.mem.startsWith(u8, text, "Orphaned pending files: 1 ("));
    try has(text, "  orphan44… pending  ");
    try std.testing.expect(std.mem.indexOf(u8, text, "s2…") == null);
}

// `sessionDir` `~` expansion, characterized against the pin
// (`src/om/cleanup.ts:165`: `join(process.env.HOME ?? "/home", dir.slice(2))`).
test "P17 review lesser2 cleanup sessionDir tilde uses HOME, else /home" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const sep = std.fs.path.sep_str;
    try std.testing.expectEqualStrings("h" ++ sep ++ "s", try bh.expandSessionDir(a, "~/s", "h"));
    try std.testing.expectEqualStrings("/home" ++ sep ++ "s", try bh.expandSessionDir(a, "~/s", null));
    try std.testing.expectEqualStrings("plain/dir", try bh.expandSessionDir(a, "plain/dir", "h"));
}
