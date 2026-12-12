const std = @import("std");
const args = @import("args.zig");
const patterns = @import("model_patterns.zig");
const Entry = @import("list_models.zig").Entry;
const Allocator = std.mem.Allocator;
const Thinking = args.ThinkingLevel;
const eq = std.mem.eql;

pub const Choice = struct {
    entry: Entry,
    scoped: bool,
    level: ?Thinking = null,
};

pub fn matches(row: Entry, provider: []const u8, id: []const u8) bool {
    return eq(u8, provider, row.provider) and eq(u8, id, row.id);
}

pub fn find(rows: []const Entry, provider: []const u8, id: []const u8) ?Entry {
    for (rows) |row| if (matches(row, provider, id)) return row;
    return null;
}

const Identity = struct {
    pub fn hash(_: Identity, entry: Entry) u64 {
        var h = std.hash.Wyhash.init(entry.provider.len);
        h.update(entry.provider);
        h.update(entry.id);
        return h.final();
    }

    pub fn eql(_: Identity, left: Entry, right: Entry) bool {
        return matches(left, right.provider, right.id);
    }
};

/// The profile is listed first, so an override wins over the built-in row.
/// Compact in place while the owner retains the original allocation.
pub fn unique(a: Allocator, rows: []Entry) ![]const Entry {
    var seen: std.HashMapUnmanaged(Entry, void, Identity, std.hash_map.default_max_load_percentage) = .empty;
    defer seen.deinit(a);
    var len: usize = 0;
    for (rows) |row| {
        if ((try seen.getOrPut(a, row)).found_existing) continue;
        rows[len] = row;
        len += 1;
    }
    return rows[0..len];
}

test "PZZ RPC settings a profile model replaces the same built-in identity without hiding other providers" {
    var rows = [_]Entry{
        .{ .provider = "same", .id = "model", .name = "override" },
        .{ .provider = "same", .id = "model", .name = "built-in" },
        .{ .provider = "other", .id = "model", .name = "another provider" },
    };
    const list = try unique(std.testing.allocator, &rows);
    try std.testing.expectEqual(@as(usize, 2), list.len);
    try std.testing.expectEqualStrings("override", list[0].name);
    const next = (try cycle(std.testing.allocator, list, &.{}, "same", "model")).?;
    try std.testing.expectEqualStrings("other", next.entry.provider);
}

pub fn parseLevel(name: []const u8) ?Thinking {
    const level = std.meta.stringToEnum(Thinking, name) orelse return null;
    return if (level == .adaptive) null else level;
}

fn patternLevel(pat: patterns.Pattern) ?Thinking {
    if (pat.thinking == null) return null;
    const token = pat.raw[(std.mem.lastIndexOfScalar(u8, pat.raw, ':') orelse return null) + 1 ..];
    return parseLevel(token);
}

const Scope = struct {
    id: []const u8,
    provider: ?[]const u8 = null,
    level: ?Thinking = null,
    glob: bool = false,

    fn accepts(self: Scope, row: Entry) bool {
        if (self.glob) {
            if (pathGlob(self.id, row.id)) return true;
            const slash = std.mem.indexOfScalar(u8, self.id, '/') orelse return false;
            return pathGlob(self.id[0..slash], row.provider) and pathGlob(self.id[slash + 1 ..], row.id);
        }
        if (self.provider) |prov| if (!std.ascii.eqlIgnoreCase(prov, row.provider)) return false;
        return std.ascii.eqlIgnoreCase(self.id, row.id);
    }

    fn exact(rows: []const Entry, text: []const u8, level: ?Thinking) ?Scope {
        if (std.mem.indexOfScalar(u8, text, '/')) |slash| {
            const named: Scope = .{ .id = text[slash + 1 ..], .provider = text[0..slash], .level = level };
            for (rows) |row| if (named.accepts(row)) return named;
        }
        for (rows) |row| {
            if (std.ascii.eqlIgnoreCase(text, row.id)) return .{ .id = text, .level = level };
        }
        return null;
    }

    fn dated(id: []const u8) bool {
        if (id.len < 9 or id[id.len - 9] != '-') return false;
        for (id[id.len - 8 ..]) |c| if (!std.ascii.isDigit(c)) return false;
        return true;
    }

    fn resolve(rows: []const Entry, pat: patterns.Pattern) ?Scope {
        // A literal suffix can belong to the model ID. Split it only after
        // looking up the entire reference, then try fuzzy selection last.
        if (exact(rows, pat.raw, null)) |hit| return hit;
        const level = patternLevel(pat);
        if (pat.thinking != null) {
            if (exact(rows, pat.body, level)) |hit| return hit;
        }
        if (pat.glob or std.mem.indexOfScalar(u8, pat.body, '[') != null) return .{ .id = pat.body, .glob = true, .level = level };
        var best: ?Scope = null;
        for (rows) |row| {
            const named = if (pat.provider) |prov| std.ascii.eqlIgnoreCase(prov, row.provider) else false;
            const text = if (named) pat.id else pat.body;
            if (!patterns.containsIgnoreCase(row.id, text) and !patterns.containsIgnoreCase(row.name, text)) continue;
            if (best) |prev| {
                if (named != (prev.provider != null)) {
                    if (!named) continue;
                } else if (dated(row.id) != dated(prev.id)) {
                    if (dated(row.id)) continue;
                } else if (std.mem.order(u8, row.id, prev.id) != .gt) continue;
            }
            best = .{ .id = row.id, .provider = if (named) row.provider else null, .level = level };
        }
        return best;
    }
};

// Model paths use slash-separated globs. Match bracket ranges in addition
// to the ordinary single-character and star wildcards.
fn classWidth(pattern: []const u8, byte: u8) usize {
    if (pattern.len == 0) return 0;
    const ch = std.ascii.toLower(byte);
    if (pattern[0] == '?' or std.ascii.toLower(pattern[0]) == ch) return 1;
    if (pattern[0] != '[') return 0;
    const end = std.mem.indexOfScalar(u8, pattern, ']') orelse return 0;
    const invert = end > 1 and (pattern[1] == '!' or pattern[1] == '^');
    var i: usize = if (invert) 2 else 1;
    var found = false;
    while (i < end) : (i += 1) {
        const start = std.ascii.toLower(pattern[i]);
        if (i + 2 < end and pattern[i + 1] == '-') {
            found = found or (start <= ch and ch <= std.ascii.toLower(pattern[i + 2]));
            i += 2;
        } else found = found or start == ch;
    }
    return if (found != invert) end + 1 else 0;
}

fn segmentGlob(pattern: []const u8, id: []const u8) bool {
    if (std.mem.indexOfScalar(u8, pattern, '[') == null) return patterns.globMatch(pattern, id);
    var i: usize = 0;
    var j: usize = 0;
    var star: ?usize = null;
    var retry: usize = 0;
    while (j < id.len) {
        if (i < pattern.len and pattern[i] == '*') {
            i += 1;
            star = i;
            retry = j;
            continue;
        }
        const width = classWidth(pattern[i..], id[j]);
        if (width != 0) {
            i += width;
            j += 1;
        } else {
            i = star orelse return false;
            retry += 1;
            j = retry;
        }
    }
    return std.mem.trimStart(u8, pattern[i..], "*").len == 0;
}

fn part(text: []const u8) []const u8 {
    return text[0 .. std.mem.indexOfScalar(u8, text, '/') orelse text.len];
}

fn nextPart(text: []const u8) []const u8 {
    const slash = std.mem.indexOfScalar(u8, text, '/') orelse return "";
    return text[slash + 1 ..];
}

// A double star consumes zero or more complete segments. Keep one fallback
// position so a long user pattern never translates to recursive backtracking.
fn pathGlob(pattern: []const u8, id: []const u8) bool {
    var rest = pattern;
    var path = id;
    var repeat: ?[]const u8 = null;
    var retry = id;
    while (path.len != 0) {
        if (eq(u8, part(rest), "**")) {
            rest = nextPart(rest);
            repeat = rest;
            retry = path;
        } else if (rest.len != 0 and segmentGlob(part(rest), part(path))) {
            rest = nextPart(rest);
            path = nextPart(path);
        } else {
            rest = repeat orelse return false;
            retry = nextPart(retry);
            path = retry;
        }
    }
    while (eq(u8, part(rest), "**")) rest = nextPart(rest);
    return rest.len == 0;
}

/// Walk configured patterns in order. Match only authenticated rows, keep
/// distinct providers, and let the first match choose the thinking override.
pub fn cycle(a: Allocator, rows: []const Entry, scope: []const []const u8, provider: []const u8, id: []const u8) !?Choice {
    if (rows.len < 2) return null;
    var choices: std.ArrayList(Choice) = .empty;
    defer choices.deinit(a);
    if (scope.len != 0) {
        const included = try a.alloc(bool, rows.len);
        defer a.free(included);
        @memset(included, false);
        for (scope) |raw| {
            const pat = patterns.Pattern.parse(raw) catch |err| switch (err) {
                error.EmptyPattern, error.EmptyList => continue,
            };
            const resolved = Scope.resolve(rows, pat) orelse continue;
            for (rows, 0..) |row, i| {
                if (included[i] or !resolved.accepts(row)) continue;
                included[i] = true;
                try choices.append(a, .{ .entry = row, .scoped = true, .level = resolved.level });
            }
        }
    }
    if (choices.items.len == 0) {
        var current: usize = 0;
        for (rows, 0..) |row, i| {
            if (matches(row, provider, id)) {
                current = i;
                break;
            }
        }
        return .{ .entry = rows[(current + 1) % rows.len], .scoped = false };
    }
    if (choices.items.len == 1) return null;
    var current: usize = 0;
    for (choices.items, 0..) |choice, i| {
        if (matches(choice.entry, provider, id)) {
            current = i;
            break;
        }
    }
    return choices.items[(current + 1) % choices.items.len];
}

fn configured(map: ?std.json.Value, key: []const u8) ?Thinking {
    const table = map orelse return null;
    if (table != .object) return null;
    const value = table.object.get(key) orelse return null;
    return if (value == .string) parseLevel(value.string) else null;
}

/// The command's explicit level wins over project, global, selected
/// profile, default and current levels. Model IDs can contain slashes.
pub fn preferred(a: Allocator, run: anytype, choice: Choice, current: Thinking) !Thinking {
    if (choice.level) |level| return level;
    const key = try std.fmt.allocPrint(a, "{s}/{s}", .{ choice.entry.provider, choice.entry.id });
    defer a.free(key);
    for ([_]?std.json.Parsed(std.json.Value){ run.cfg.project_settings, run.cfg.global_settings }) |file| {
        const settings = (file orelse continue).value;
        if (settings != .object) continue;
        if (configured(settings.object.get("modelThinkingLevels"), key)) |level| return level;
    }
    if (run.profile) |profile| {
        if (configured(profile.model_thinking_levels, key)) |level| return level;
    }
    if (run.cfg.thinking) |level| return level;
    if (run.profile) |profile| {
        if (profile.default_thinking) |name| return parseLevel(name) orelse current;
    }
    return current;
}

test "PZZ RPC settings model cycles keep qualified IDs, scope order and per-pattern levels" {
    const rows = [_]Entry{
        .{ .provider = "a", .id = "one", .name = "A" },
        .{ .provider = "b", .id = "one", .name = "B" },
        .{ .provider = "a", .id = "group/model", .name = "C" },
    };
    const scoped = [_][]const u8{ "a/group/model:low", "b/one:max", "b/*:minimal" };
    const a = std.testing.allocator;
    const next = (try cycle(a, &rows, &scoped, "a", "group/model")).?;
    try std.testing.expect(next.scoped and matches(next.entry, "b", "one") and next.level == .max);
    const back = (try cycle(a, &rows, &scoped, "b", "one")).?;
    try std.testing.expect(back.scoped and matches(back.entry, "a", "group/model") and back.level == .low);
    try std.testing.expect(try cycle(a, &rows, &.{"a/one"}, "b", "one") == null);
    try std.testing.expect(try cycle(a, rows[0..1], &.{}, "a", "one") == null);
    const simple = (try cycle(a, &rows, &.{}, "a", "one")).?;
    try std.testing.expect(!simple.scoped and matches(simple.entry, "b", "one"));
    try std.testing.expect(find(&rows, "b", "group/model") == null);
}

test "PZZ RPC settings scoped references avoid fuzzy neighbors and keep literal IDs" {
    const rows = [_]Entry{
        .{ .provider = "p", .id = "one-plus", .name = "A" },
        .{ .provider = "p", .id = "one", .name = "B" },
        .{ .provider = "p", .id = "group/leaf", .name = "C" },
        .{ .provider = "p", .id = "one:high", .name = "D" },
        .{ .provider = "q", .id = "other", .name = "E" },
    };
    const a = std.testing.allocator;
    const next = (try cycle(a, &rows, &.{ "p/one:low", "q/other:high" }, "p", "one")).?;
    try std.testing.expect(matches(next.entry, "q", "other") and next.level == .high);
    const back = (try cycle(a, &rows, &.{ "p/one:low", "q/other:high" }, "q", "other")).?;
    try std.testing.expect(matches(back.entry, "p", "one") and back.level == .low);
    const literal = (try cycle(a, &rows, &.{ "p/one:high", "q/other" }, "q", "other")).?;
    try std.testing.expect(matches(literal.entry, "p", "one:high") and literal.level == null);
    for ([_][]const u8{ "group/leaf", "group/*", "p/group/l*", "p/group/l[ae]af", "p/**/leaf", "group/**/leaf" }) |pattern| {
        const slash = (try cycle(a, &rows, &.{ pattern, "q/other" }, "q", "other")).?;
        try std.testing.expect(matches(slash.entry, "p", "group/leaf"));
    }
    try std.testing.expect(try cycle(a, &rows, &.{"p/one"}, "p", "one") == null);
}

test "PZZ RPC settings globstar spans model namespaces and ordinary stars stay within a segment" {
    try std.testing.expect(pathGlob("**", "group/leaf"));
    try std.testing.expect(pathGlob("**/l[ae]af", "group/nested/leaf"));
    try std.testing.expect(pathGlob("group/**/nested/**/leaf", "group/nested/extra/leaf"));
    try std.testing.expect(!pathGlob("group/*", "group/nested/leaf"));
    try std.testing.expect(!pathGlob("**/l[!ae]af", "group/nested/leaf"));
    try std.testing.expect(!pathGlob("**/missing", "group/nested/leaf"));
}
