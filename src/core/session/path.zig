//! Session ID to filesystem path mapping.
const std = @import("std");
const iog = @import("iog");
const pi = @import("pi_format.zig");

pub fn sidJsonlAlloc(alloc: std.mem.Allocator, sid: []const u8) ![]u8 {
    return sidExtAlloc(alloc, sid, ".jsonl");
}

/// The key of a session: the name of its file without the extension.
///
/// pi names the file of a session `<timestamp>_<session-id>.jsonl`, so the key
/// carries the session's creation time and its id, and the file of a session is
/// found without an index: `<key>.jsonl`.
pub fn sessionKeyAlloc(alloc: std.mem.Allocator, timestamp_iso: []const u8, id: []const u8) ![]u8 {
    const name = try pi.sessionFileNameAlloc(alloc, timestamp_iso, id);
    defer alloc.free(name);
    return alloc.dupe(u8, name[0 .. name.len - ".jsonl".len]);
}

/// The session id a session key carries.
///
/// A key that starts with pi's file timestamp holds the id after the first
/// `_`; the older pz key is the id itself, and its own `_` characters belong
/// to the id.
pub fn sessionIdOf(key: []const u8) []const u8 {
    const at = std.mem.indexOfScalar(u8, key, '_') orelse return key;
    if (at + 1 >= key.len) return key;
    if (!isFileTimestamp(key[0..at])) return key;
    return key[at + 1 ..];
}

/// UUIDv7 prefixes encode time. Display the random end so sessions started
/// together can be distinguished in the terminal.
pub fn uuidShortId(id: []const u8) ?[]const u8 {
    if (id.len != 36 or id[14] != '7' or std.mem.indexOfScalar(u8, "89abAB", id[19]) == null) return null;
    for (id, 0..) |c, i| switch (i) {
        8, 13, 18, 23 => if (c != '-') return null,
        else => if (!std.ascii.isHex(c)) return null,
    };
    return id[id.len - 8 ..];
}

/// The time a session key carries, in milliseconds, or null when the key has
/// no timestamp.
pub fn sessionKeyTimestampMs(key: []const u8) ?i64 {
    const at = std.mem.indexOfScalar(u8, key, '_') orelse return null;
    const ts = key[0..at];
    if (!isFileTimestamp(ts)) return null;
    var iso: [24]u8 = undefined;
    @memcpy(iso[0..], ts);
    iso[13] = ':';
    iso[16] = ':';
    iso[19] = '.';
    return pi.isoToUnixMs(&iso);
}

/// True when the text is the timestamp of a session file name:
/// `2026-08-16T00-04-12-696Z`, which is pi's ISO timestamp with `:` and `.`
/// replaced by `-`.
fn isFileTimestamp(text: []const u8) bool {
    if (text.len != 24) return false;
    if (text[10] != 'T' or text[23] != 'Z') return false;
    if (text[13] != '-' or text[16] != '-' or text[19] != '-') return false;
    return text[4] == '-' and text[7] == '-';
}

/// The session id a session file name carries.
///
/// Pi's name is `<timestamp>_<session-id>.jsonl`; the timestamp holds no
/// underscore, so the id is everything after the first one. The older pz
/// name `<session-id>.jsonl` is read as well: its id is the whole stem.
pub fn fileSessionId(name: []const u8) ?[]const u8 {
    if (!std.mem.endsWith(u8, name, ".jsonl")) return null;
    const stem = name[0 .. name.len - ".jsonl".len];
    if (stem.len == 0) return null;
    const at = std.mem.indexOfScalar(u8, stem, '_') orelse return stem;
    if (at + 1 >= stem.len) return null;
    if (!isFileTimestamp(stem[0..at])) return stem;
    return stem[at + 1 ..];
}

/// True when a session file name holds the session with this id.
///
/// Both names are accepted: pi's `<timestamp>_<session-id>.jsonl` and the
/// older `<session-id>.jsonl`.
pub fn fileHoldsSession(name: []const u8, sid: []const u8) bool {
    if (!std.mem.endsWith(u8, name, ".jsonl")) return false;
    const stem = name[0 .. name.len - ".jsonl".len];
    if (std.mem.eql(u8, stem, sid)) return true;
    const id = fileSessionId(name) orelse return false;
    return std.mem.eql(u8, id, sid);
}

/// True when the directory holds the file of the session with this id.
pub fn dirHoldsSession(dir: std.Io.Dir, sid: []const u8) !bool {
    var it = dir.iterate();
    while (try it.next(iog.get())) |ent| {
        if (ent.kind != .file) continue;
        if (fileHoldsSession(ent.name, sid)) return true;
    }
    return false;
}

/// The file of the session with this id, if the directory holds one.
///
/// The directory is walked once: the name of the file is pi's
/// `<timestamp>_<session-id>.jsonl`, so the id is in the name and not in a
/// separate index.
pub fn findSessionFileAlloc(alloc: std.mem.Allocator, dir: std.Io.Dir, sid: []const u8) !?[]u8 {
    var it = dir.iterate();
    while (try it.next(iog.get())) |ent| {
        if (ent.kind != .file) continue;
        if (!fileHoldsSession(ent.name, sid)) continue;
        return try alloc.dupe(u8, ent.name);
    }
    return null;
}

pub fn sidExtAlloc(
    alloc: std.mem.Allocator,
    sid: []const u8,
    ext: []const u8,
) ![]u8 {
    try validateSid(sid);
    if (ext.len == 0) return error.InvalidExtension;
    return std.fmt.allocPrint(alloc, "{s}{s}", .{ sid, ext });
}

/// The session id rule of pi: `^[A-Za-z0-9](?:[A-Za-z0-9._-]*[A-Za-z0-9])?$`.
///
/// A single alphanumeric character is a valid id. An id that starts or ends
/// with a non-alphanumeric character is refused, and so is an id that holds a
/// character outside `[A-Za-z0-9._-]`.
pub fn validateSessionId(id: []const u8) !void {
    if (id.len == 0) return error.InvalidSessionId;
    if (!isAlnum(id[0])) return error.InvalidSessionId;
    if (!isAlnum(id[id.len - 1])) return error.InvalidSessionId;
    if (id.len > 2) {
        for (id[1 .. id.len - 1]) |ch| {
            if (!isAlnum(ch) and ch != '.' and ch != '_' and ch != '-') return error.InvalidSessionId;
        }
    }
}

/// True for the letters and the digits.
fn isAlnum(ch: u8) bool {
    return (ch >= '0' and ch <= '9') or (ch >= 'a' and ch <= 'z') or (ch >= 'A' and ch <= 'Z');
}

pub fn validateSid(sid: []const u8) !void {
    if (sid.len == 0) return error.InvalidSessionId;
    for (sid) |ch| {
        if (ch == '/' or ch == '\\' or ch == 0) return error.InvalidSessionId;
    }
}

/// True when a session argument names a file rather than a session id.
///
/// This is pi's rule (`resolveSessionPath` in pi's main.js): an argument that
/// holds a path separator or ends in `.jsonl` is a path; anything else is a
/// session id, matched exactly first and then by prefix.
pub fn looksLikePath(raw: []const u8) bool {
    if (std.mem.endsWith(u8, raw, ".jsonl")) return true;
    if (std.mem.indexOfScalar(u8, raw, '/')) |_| return true;
    if (std.mem.indexOfScalar(u8, raw, '\\')) |_| return true;
    return false;
}

test "sid path helpers validate ids and extension" {
    const good = try sidJsonlAlloc(std.testing.allocator, "s1");
    defer std.testing.allocator.free(good);
    try std.testing.expectEqualStrings("s1.jsonl", good);

    try std.testing.expectError(error.InvalidSessionId, sidJsonlAlloc(std.testing.allocator, ""));
    try std.testing.expectError(error.InvalidSessionId, sidJsonlAlloc(std.testing.allocator, "a/b"));
    try std.testing.expectError(error.InvalidExtension, sidExtAlloc(std.testing.allocator, "s1", ""));
}
