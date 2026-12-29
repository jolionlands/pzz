//! The project memory corpus of the owner's `pi-blackhole` 0.5.3 package
//! (row P17, part D): what `/blackhole-export` ranks.
//!
//! `buildProjectMemoryCorpus` (`src/project-recall/corpus.ts:199-409`) walks the
//! project's past session files and the observer's pending buffers:
//!
//!   * every `*.jsonl` of the project's session directory is a session; the
//!     one being written is skipped (`:242`), a file without the substring
//!     `om.` is counted but not parsed (`:255`), and the rest are read line by
//!     line, a corrupt line being dropped (`:258-267`);
//!   * `extractFromEntries` (`:43-93`) takes the `custom` entries of the
//!     ledger's three types, with no validation beyond a non-blank `content`:
//!     an observation's own timestamp, else the entry's (`:67`); a reflection
//!     carries the entry's timestamp (`:80`); the dropper's ids go to a set;
//!   * the pending buffers (`<agent dir>/pi-blackhole/<sid>-pending.json`, the
//!     `.stale` copy only when the main file is absent) belong to a known
//!     session (`source: "pending"`) or to none that exists on disk
//!     (`"orphan"`); a session that exists under another project's scope is
//!     ignored (`:285-406`).
//!
//! The corpus keeps the package's order: files by name, entries by line.
const std = @import("std");
const iog = @import("iog");
const session_snapshot = @import("session_snapshot.zig");
const ex = @import("../core/tools/plugins/blackhole_export.zig");

const Allocator = std.mem.Allocator;
const Value = std.json.Value;

const pending_suffix = "-pending.json";
const stale_suffix = "-pending.stale.json";

pub const Options = struct {
    /// The launch directory (the scope of the project).
    cwd: []const u8,
    /// The enclosing git root, when it differs from `cwd`.
    git_root: ?[]const u8 = null,
    /// `<agent dir>`: the root of `sessions/` and of `pi-blackhole/`.
    agent_dir: ?[]const u8 = null,
    /// The project's own session directory (`<agent dir>/sessions/<scope of cwd>`).
    session_dir: ?[]const u8 = null,
    /// The id of the session being written; its file is skipped.
    active_session_id: ?[]const u8 = null,
};

/// `encodeScopeDir` (`corpus.ts:84-86`): `/home/u/proj` becomes `--home-u-proj--`.
pub fn encodeScopeDir(alloc: Allocator, cwd: []const u8) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    try out.appendSlice(alloc, "--");
    var start: usize = 0;
    if (cwd.len > 0 and (cwd[0] == '/' or cwd[0] == '\\')) start = 1;
    for (cwd[start..]) |c| {
        try out.append(alloc, if (c == '/' or c == '\\' or c == ':') '-' else c);
    }
    try out.appendSlice(alloc, "--");
    return out.toOwnedSlice(alloc);
}

fn str(v: ?Value) ?[]const u8 {
    const value = v orelse return null;
    return if (value == .string) value.string else null;
}

fn field(v: Value, key: []const u8) ?Value {
    return if (v == .object) v.object.get(key) else null;
}

fn isBlank(s: []const u8) bool {
    var i: usize = 0;
    while (i < s.len) {
        const len = std.unicode.utf8ByteSequenceLength(s[i]) catch return false;
        if (i + len > s.len) return false;
        const cp = std.unicode.utf8Decode(s[i .. i + len]) catch return false;
        if (!ex.isJsSpace(cp)) return false;
        i += len;
    }
    return true;
}

/// `normalizeRelevance` (`corpus.ts:98-102`): an unknown tier is "low".
fn normalizeRelevance(v: ?Value) ex.Relevance {
    const text = str(v) orelse return .low;
    return ex.Relevance.parse(text) orelse .low;
}

/// `parseTimestamp` (`corpus.ts:104-112`): a string `Date.parse` reads, or the
/// legacy `YYYY-MM-DD HH:MM` patched into `YYYY-MM-DDTHH:MM:00Z`.
fn parseTimestamp(arena: Allocator, v: ?Value) Allocator.Error!?[]const u8 {
    const text = str(v) orelse return null;
    if (text.len == 0) return null;
    if (ex.parseDateMs(text, .{}) != null) return text;
    const patched = try arena.alloc(u8, text.len + 4);
    @memcpy(patched[0..text.len], text);
    if (std.mem.indexOfScalar(u8, patched[0..text.len], ' ')) |at| patched[at] = 'T';
    @memcpy(patched[text.len..], ":00Z");
    return if (ex.parseDateMs(patched, .{}) != null) patched else null;
}

const Builder = struct {
    arena: Allocator,
    observations: std.ArrayList(ex.Item) = .empty,
    reflections: std.ArrayList(ex.Item) = .empty,
    dropped: std.StringArrayHashMapUnmanaged(void) = .empty,
    zone: ex.Zone = .{},

    fn observation(self: *Builder, o: Value, fallback_ts: ?[]const u8, session: []const u8, source: ex.Source, pending: bool) !void {
        const content = str(field(o, "content")) orelse return;
        if (isBlank(content)) return;
        const own = try parseTimestamp(self.arena, field(o, "timestamp"));
        try self.observations.append(self.arena, .{
            .id = str(field(o, "id")),
            .content = content,
            .relevance = normalizeRelevance(field(o, "relevance")),
            .timestamp = own orelse (if (pending) null else fallback_ts),
            .session_id = session,
            .source = source,
        });
    }

    fn reflection(self: *Builder, r: Value, ts: ?[]const u8, session: []const u8, source: ex.Source) !void {
        const content = str(field(r, "content")) orelse return;
        if (isBlank(content)) return;
        var ids: std.ArrayList([]const u8) = .empty;
        if (field(r, "supportingObservationIds")) |list| {
            if (list == .array) {
                for (list.array.items) |id| if (id == .string) try ids.append(self.arena, id.string);
            }
        }
        try self.reflections.append(self.arena, .{
            .content = content,
            .supporting_observation_ids = ids.items,
            .timestamp = ts,
            .session_id = session,
            .source = source,
        });
    }

    fn droppedIds(self: *Builder, data: Value) !void {
        const list = field(data, "observationIds") orelse return;
        if (list != .array) return;
        for (list.array.items) |id| if (id == .string) try self.dropped.put(self.arena, id.string, {});
    }

    /// `extractFromEntries` (`corpus.ts:43-93`).
    fn entries(self: *Builder, parsed: []const Value, session: []const u8) !void {
        for (parsed) |entry| {
            if (!std.mem.eql(u8, str(field(entry, "type")) orelse "", "custom")) continue;
            const custom = str(field(entry, "customType")) orelse continue;
            const data = field(entry, "data") orelse Value{ .null = {} };
            const entry_ts = try parseTimestamp(self.arena, field(entry, "timestamp"));
            const legacy = std.mem.eql(u8, custom, "om.observation");
            if (legacy or std.mem.eql(u8, custom, "om.observations.recorded")) {
                const list = field(data, if (legacy) "records" else "observations") orelse continue;
                if (list != .array) continue;
                for (list.array.items) |o| try self.observation(o, entry_ts, session, .branch, false);
            } else if (std.mem.eql(u8, custom, "om.reflections.recorded")) {
                const list = field(data, "reflections") orelse continue;
                if (list != .array) continue;
                for (list.array.items) |r| try self.reflection(r, entry_ts, session, .branch);
            } else if (std.mem.eql(u8, custom, "om.observations.dropped")) {
                try self.droppedIds(data);
            }
        }
    }

    /// The batches of one pending key: the batch array when it has rows, else
    /// the singular form (`corpus.ts:120-137`).
    fn batches(self: *Builder, state: Value, plural: []const u8, singular: []const u8) Allocator.Error![]const Value {
        if (field(state, plural)) |list| {
            if (list == .array and list.array.items.len > 0) return list.array.items;
        }
        if (field(state, singular)) |one| {
            if (one != .null) {
                const single = try self.arena.alloc(Value, 1);
                single[0] = one;
                return single;
            }
        }
        return &.{};
    }

    /// `extractFromPendingState` (`corpus.ts:108-190`).
    fn pendingState(self: *Builder, state: Value, session: []const u8, source: ex.Source) !void {
        const obs_batches = try self.batches(state, "observationBatches", "observation");
        const refl_batches = try self.batches(state, "reflectionBatches", "reflection");
        const drop_batches = try self.batches(state, "droppedBatches", "dropped");
        // Reflections in a pending file have no timestamp of their own: the
        // newest observation timestamp of the file stands in.
        var newest: ?i64 = null;
        for (obs_batches) |batch| {
            const data = field(batch, "data") orelse continue;
            const list = field(data, "observations") orelse continue;
            if (list != .array) continue;
            for (list.array.items) |o| {
                const ts = (try parseTimestamp(self.arena, field(o, "timestamp"))) orelse continue;
                const ms = ex.parseDateMs(ts, self.zone) orelse continue;
                if (newest == null or ms > newest.?) newest = ms;
            }
        }
        const refl_ts: ?[]const u8 = if (newest) |ms| blk: {
            const iso = @import("../core/session/pi_format.zig").isoFromUnixMs(ms);
            break :blk try self.arena.dupe(u8, &iso);
        } else null;
        for (obs_batches) |batch| {
            const data = field(batch, "data") orelse continue;
            const list = field(data, "observations") orelse continue;
            if (list != .array) continue;
            for (list.array.items) |o| try self.observation(o, null, session, source, true);
        }
        for (refl_batches) |batch| {
            const data = field(batch, "data") orelse continue;
            const list = field(data, "reflections") orelse continue;
            if (list != .array) continue;
            for (list.array.items) |r| try self.reflection(r, refl_ts, session, source);
        }
        for (drop_batches) |batch| {
            if (field(batch, "data")) |data| try self.droppedIds(data);
        }
    }
};

fn hasBatchesObject(state: Value) bool {
    for ([_][]const u8{ "observationBatches", "reflectionBatches", "droppedBatches" }) |key| {
        if (field(state, key)) |list| if (list == .array and list.array.items.len > 0) return true;
    }
    for ([_][]const u8{ "observation", "reflection", "dropped" }) |key| {
        if (field(state, key)) |one| if (one == .object) return true;
    }
    return false;
}

fn lessName(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

/// The names of the regular files of a directory, sorted.
fn listNames(arena: Allocator, dir_path: []const u8, suffix: []const u8) ![]const []const u8 {
    var dir = std.Io.Dir.cwd().openDir(iog.get(), dir_path, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return &.{},
        else => return err,
    };
    defer dir.close(iog.get());
    var names: std.ArrayList([]const u8) = .empty;
    var it = dir.iterate();
    while (try it.next(iog.get())) |entry| {
        if (entry.kind == .directory) continue;
        if (!std.mem.endsWith(u8, entry.name, suffix)) continue;
        try names.append(arena, try arena.dupe(u8, entry.name));
    }
    std.mem.sort([]const u8, names.items, {}, lessName);
    return names.items;
}

fn readAll(arena: Allocator, dir_path: []const u8, name: []const u8) !?[]u8 {
    var dir = std.Io.Dir.cwd().openDir(iog.get(), dir_path, .{}) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    defer dir.close(iog.get());
    const limit = 256 * 1024 * 1024;
    const raw = if (std.mem.endsWith(u8, name, ".jsonl"))
        session_snapshot.read(arena, dir, name, limit)
    else
        dir.readFileAlloc(iog.get(), name, arena, .limited(limit));
    return raw catch |err| switch (err) {
        error.FileNotFound => null,
        else => return err,
    };
}

// The package deliberately drops corrupt JSON rows (corpus.ts:397-405).
// Allocation failure is not corrupt input and must reach the caller.
fn parseRow(arena: Allocator, raw: []const u8) !?Value {
    return std.json.parseFromSliceLeaky(Value, arena, raw, .{}) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => null,
    };
}

/// The id of a session file: the header's `id` (`corpus.ts:11-23`).
fn headerId(arena: Allocator, raw: []const u8) !?[]const u8 {
    const end = std.mem.indexOfScalar(u8, raw, '\n') orelse raw.len;
    const line = raw[0..@min(end, 65536)];
    const parsed = (try parseRow(arena, line)) orelse return null;
    if (!std.mem.eql(u8, str(field(parsed, "type")) orelse "", "session")) return null;
    const id = str(field(parsed, "id")) orelse return "";
    return id;
}

/// `buildProjectMemoryCorpus` (`corpus.ts:199-409`). Everything the corpus
/// holds lives in `arena`.
pub fn build(arena: Allocator, opts: Options, zone: ex.Zone) !ex.Corpus {
    var b: Builder = .{ .arena = arena, .zone = zone };
    var corpus: ex.Corpus = .{};
    var known: std.StringArrayHashMapUnmanaged(void) = .empty;

    // The candidate directories: the project's own, then the git root's.
    var dirs: std.ArrayList([]const u8) = .empty;
    if (opts.session_dir) |dir| try dirs.append(arena, dir);
    var git_dir: ?[]const u8 = null;
    if (opts.agent_dir) |agent| if (opts.git_root) |root| {
        if (!std.mem.eql(u8, root, opts.cwd)) {
            const scope = try encodeScopeDir(arena, root);
            git_dir = try std.fs.path.join(arena, &.{ agent, "sessions", scope });
            if (opts.session_dir == null or !std.mem.eql(u8, git_dir.?, opts.session_dir.?)) try dirs.append(arena, git_dir.?);
        }
    };

    var seen_files: std.StringArrayHashMapUnmanaged(void) = .empty;
    for (dirs.items) |dir_path| {
        for (try listNames(arena, dir_path, ".jsonl")) |name| {
            if ((try seen_files.getOrPut(arena, name)).found_existing) continue;
            const raw = (try readAll(arena, dir_path, name)) orelse {
                // A file removed after listing is still a session considered.
                corpus.sessions_considered += 1;
                continue;
            };
            const file_id = name[0 .. name.len - ".jsonl".len];
            const header = try headerId(arena, raw);
            const session_id = if (header != null and header.?.len > 0) header.? else file_id;
            if (opts.active_session_id) |active| if (std.mem.eql(u8, active, session_id)) continue;
            corpus.sessions_considered += 1;
            try known.put(arena, session_id, {});
            if (std.mem.indexOf(u8, raw, "om.") == null) continue;
            corpus.files_with_markers += 1;
            var parsed: std.ArrayList(Value) = .empty;
            var lines = std.mem.splitScalar(u8, raw, '\n');
            while (lines.next()) |line| {
                const trimmed = std.mem.trim(u8, line, " \t\r");
                if (trimmed.len == 0) continue;
                const value = (try parseRow(arena, trimmed)) orelse continue;
                try parsed.append(arena, value);
            }
            try b.entries(parsed.items, session_id);
        }
    }

    // Phase 2b: the pending buffers (`corpus.ts:285-406`).
    if (opts.agent_dir) |agent| {
        const pending_dir = try std.fs.path.join(arena, &.{ agent, "pi-blackhole" });
        const files = try listNames(arena, pending_dir, ".json");
        var mains: std.StringArrayHashMapUnmanaged(void) = .empty;
        for (files) |file| if (std.mem.endsWith(u8, file, pending_suffix))
            try mains.put(arena, file[0 .. file.len - pending_suffix.len], {});
        var global: ?std.StringArrayHashMapUnmanaged(void) = null;
        for (files) |file| {
            const is_main = std.mem.endsWith(u8, file, pending_suffix);
            const is_stale = std.mem.endsWith(u8, file, stale_suffix);
            if (!is_main and !is_stale) continue;
            const session_id = if (is_main) file[0 .. file.len - pending_suffix.len] else file[0 .. file.len - stale_suffix.len];
            if (session_id.len == 0) continue;
            if (is_stale and mains.contains(session_id)) continue;
            const text = (try readAll(arena, pending_dir, file)) orelse continue;
            const state = (try parseRow(arena, text)) orelse continue;
            if (!hasBatchesObject(state)) continue;
            if (known.contains(session_id)) {
                try b.pendingState(state, session_id, .pending);
                continue;
            }
            // A session that exists under another project's scope is foreign.
            if (global == null) global = try globalSessionIds(arena, agent, &known, opts);
            if (global.?.contains(session_id)) continue;
            corpus.orphaned_sessions += 1;
            try b.pendingState(state, session_id, .orphan);
        }
    }

    corpus.observations = b.observations.items;
    corpus.reflections = b.reflections.items;
    corpus.dropped_ids = b.dropped.keys();
    return corpus;
}

/// `ensureGlobalIds` (`corpus.ts:303-346`): the ids of the sessions of every
/// other project's scope.
fn globalSessionIds(
    arena: Allocator,
    agent: []const u8,
    known: *const std.StringArrayHashMapUnmanaged(void),
    opts: Options,
) !std.StringArrayHashMapUnmanaged(void) {
    var ids: std.StringArrayHashMapUnmanaged(void) = .empty;
    for (known.keys()) |id| try ids.put(arena, id, {});
    // The package skips this project's scopes by comparing the *scope directory
    // name* with `encodeScopeDir(cwd)` / `encodeScopeDir(gitRoot)`
    // (`corpus.ts:327-333`). Comparing joined paths instead broke on Windows:
    // the caller's `sessionDir` arrives with `/` separators while `join` builds
    // `\` ones, the project's own scope was re-scanned, and the active session
    // (excluded from `known`) leaked in through the global index — its pending
    // buffer then looked foreign instead of orphaned.
    const own_cwd = try encodeScopeDir(arena, opts.cwd);
    var own_git: ?[]const u8 = null;
    if (opts.git_root) |root| {
        if (!std.mem.eql(u8, root, opts.cwd)) own_git = try encodeScopeDir(arena, root);
    }
    const root = try std.fs.path.join(arena, &.{ agent, "sessions" });
    var dir = std.Io.Dir.cwd().openDir(iog.get(), root, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return ids,
        else => return err,
    };
    defer dir.close(iog.get());
    var it = dir.iterate();
    while (try it.next(iog.get())) |entry| {
        if (entry.kind != .directory) continue;
        if (std.mem.eql(u8, own_cwd, entry.name)) continue;
        if (own_git) |own| if (std.mem.eql(u8, own, entry.name)) continue;
        const scope_path = try std.fs.path.join(arena, &.{ root, entry.name });
        for (try listNames(arena, scope_path, ".jsonl")) |name| {
            const raw = (try readAll(arena, scope_path, name)) orelse continue;
            const header = try headerId(arena, raw);
            const fallback = if (std.mem.lastIndexOfScalar(u8, name, '_')) |at| name[at + 1 .. name.len - ".jsonl".len] else name[0 .. name.len - ".jsonl".len];
            const id = if (header != null and header.?.len > 0) header.? else fallback;
            if (id.len > 0) try ids.put(arena, id, {});
        }
    }
    return ids;
}
