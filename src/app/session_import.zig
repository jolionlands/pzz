//! Import a read-only, user-selected Pi log into a fresh local session.
const std = @import("std");
const iog = @import("iog");
const core = @import("../core.zig");
const pi = core.session.pi_format;
const document = core.session.document;
const Allocator = std.mem.Allocator;

// Synchronous interactive import builds a parsed tree and a replacement view.
pub const max_bytes = 8 * 1024 * 1024;

pub fn localPath(a: Allocator, arg: []const u8, home: ?[]const u8) ![]u8 {
    var path = std.mem.trim(u8, arg, " \t");
    if (path.len > 1 and (path[0] == '"' or path[0] == '\'') and path[path.len - 1] == path[0])
        path = path[1 .. path.len - 1];
    if (!std.unicode.utf8ValidateSlice(path)) return error.InvalidImportPath;
    for (path) |c| if (c < 0x20 or c == 0x7f) return error.InvalidImportPath;
    if (!std.ascii.endsWithIgnoreCase(path, ".jsonl") or std.mem.indexOf(u8, path, "://") != null)
        return error.InvalidImportPath;
    if (path.len >= 2 and isSlash(path[0]) and isSlash(path[1])) return error.InvalidImportPath;
    if (path.len > 2 and path[0] == '~' and isSlash(path[1])) {
        const root = home orelse return error.MissingHome;
        return std.fs.path.join(a, &.{ root, path[2..] });
    }
    return a.dupe(u8, path);
}

fn isSlash(c: u8) bool {
    return c == '/' or c == '\\';
}

pub const Selection = struct {
    provider: []const u8,
    model: []const u8,
    thinking: []const u8,
};

pub fn read(a: Allocator, path: []const u8, next: []const u8, selected: Selection) !pi.Session {
    const base = std.fs.path.dirname(path) orelse ".";
    const name = std.fs.path.basename(path);
    var dir = try iog.cwd().openDir(iog.get(), base, .{});
    defer dir.close(iog.get());
    const stat = try dir.statFile(iog.get(), name, .{ .follow_symlinks = false });
    if (stat.kind != .file) return error.NotRegularFile;
    if (stat.size > max_bytes) return error.ImportTooLarge;
    const file = try core.fs_secure.openConfined(dir, name, .{ .mode = .read_only });
    defer file.close(iog.get());
    const bytes = try iog.readFileAllocHandle(a, file, max_bytes);
    defer a.free(bytes);
    var doc = try pi.parseSession(a, bytes);
    errdefer doc.deinit();
    const leaf = document.leaf(&doc) orelse return error.EmptySession;
    const arena = doc.allocator();
    const now = iog.unixMilli();
    const ts = pi.isoFromUnixMs(now);
    doc.header.id = try arena.dupe(u8, core.session.path.sessionIdOf(next));
    doc.header.timestamp = try arena.dupe(u8, &ts);
    doc.header.cwd = try iog.cwdAlloc(arena);
    doc.header.parent_session = try iog.realpathAlloc(arena, dir, name);

    // A log from another project cannot redirect the next request by
    // supplying a provider, model or thinking level in its history.
    const seed: u64 = @bitCast(now);
    const model_id = try document.nextId(&doc, seed);
    try pi.appendEntry(&doc, try pi.newModelChange(arena, model_id, leaf, doc.header.timestamp, try arena.dupe(u8, selected.provider), try arena.dupe(u8, selected.model)));
    const thinking_id = try document.nextId(&doc, seed +% 1);
    try pi.appendEntry(&doc, try pi.newThinkingLevelChange(arena, thinking_id, model_id, doc.header.timestamp, try arena.dupe(u8, selected.thinking)));
    try pi.validate(&doc);
    return doc;
}

pub fn publish(memory: ?*core.session.MemoryStore, path: ?[]const u8, next: []const u8, doc: *const pi.Session, pi_layout: bool) !void {
    // The transcript is a display projection. Validate with the same replay
    // options as a provider turn before changing either store.
    const a = if (memory) |history| history.alloc else doc.owner;
    const events = try core.session.pi_interop.importEventsOpts(a, doc, .{ .pi_carriers = pi_layout });
    if (memory) |history| {
        errdefer core.session.pi_interop.freeEvents(a, events);
        return history.adopt(next, events);
    }
    core.session.pi_interop.freeEvents(a, events);
    var dir = try iog.cwd().openDir(iog.get(), path orelse return error.SessionDisabled, .{});
    defer dir.close(iog.get());
    try document.startChild(doc.owner, dir, next, doc);
}

test "PZZ local slash import accepts quoted local paths and rejects remote or malformed paths" {
    const a = std.testing.allocator;
    const quoted = try localPath(a, "  \"saved sample.JSONL\"  ", null);
    defer a.free(quoted);
    try std.testing.expectEqualStrings("saved sample.JSONL", quoted);
    const expanded = try localPath(a, "~/session.jsonl", "home");
    defer a.free(expanded);
    try std.testing.expectEqualStrings("session.jsonl", std.fs.path.basename(expanded));
    try std.testing.expectError(error.MissingHome, localPath(a, "~/session.jsonl", null));
    for ([_][]const u8{ "", "example.txt", "https://example.invalid/history.jsonl", "\\\\remote\\history.jsonl", "//host/path.jsonl", "file\x1b.jsonl", "bad\nname.jsonl" }) |path|
        try std.testing.expectError(error.InvalidImportPath, localPath(a, path, null));
}

test "PZZ local slash import bounds local reads and refuses replacement" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try iog.realpathAlloc(a, tmp.dir, ".");
    defer a.free(dir);
    const path = try std.fs.path.join(a, &.{ dir, "source.jsonl" });
    defer a.free(path);
    const selected = Selection{ .provider = "local", .model = "active", .thinking = "off" };
    const file = try tmp.dir.createFile(iog.get(), "source.jsonl", .{});
    {
        defer file.close(iog.get());
        try file.setLength(iog.get(), max_bytes + 1);
    }
    try std.testing.expectError(error.ImportTooLarge, read(a, path, "next", selected));
    try iog.writeFile(tmp.dir, "source.jsonl", "{}");
    try std.testing.expectError(error.TornSessionLine, read(a, path, "next", selected));
    const data =
        \\{"type":"session","version":3,"id":"source","timestamp":"2026-01-01T00:00:00.000Z","cwd":"."}
        \\{"type":"message","id":"a","parentId":null,"message":{"role":"user","content":"unique"}}
        \\
    ;
    try iog.writeFile(tmp.dir, "source.jsonl", data);
    var doc = try read(a, path, "next", selected);
    defer doc.deinit();
    try iog.writeFile(tmp.dir, "next.jsonl", "existing\n");
    try std.testing.expectError(error.PathAlreadyExists, publish(null, dir, "next", &doc, true));
    const after = try tmp.dir.readFileAlloc(iog.get(), "next.jsonl", a, .limited(256));
    defer a.free(after);
    try std.testing.expectEqualStrings("existing\n", after);
    var memory = core.session.MemoryStore{ .alloc = a };
    defer memory.session_store.deinit();
    try publish(&memory, null, "next", &doc, true);
    try std.testing.expectError(error.SessionAlreadyExists, publish(&memory, null, "next", &doc, true));
    try std.testing.expectEqual(@as(usize, 1), memory.histories.count());
}

test "PZZ local slash import preflights Pi usage before publishing on disk or in memory" {
    const a = std.testing.allocator;
    const raw =
        \\{"type":"session","version":3,"id":"s","timestamp":"","cwd":"synthetic"}
        \\{"type":"message","id":"a","parentId":null,"message":{"role":"assistant","api":"openai-completions","provider":"p","model":"m","content":[{"type":"text","text":"answer"}],"usage":{"input":-1,"output":2},"stopReason":"stop"}}
        \\
    ;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try iog.realpathAlloc(a, tmp.dir, ".");
    defer a.free(dir);
    try iog.writeFile(tmp.dir, "bad.jsonl", raw);
    const path = try iog.realpathAlloc(a, tmp.dir, "bad.jsonl");
    defer a.free(path);
    var doc = try read(a, path, "next", .{ .provider = "p", .model = "m", .thinking = "off" });
    defer doc.deinit();
    var memory = core.session.MemoryStore{ .alloc = a };
    defer memory.session_store.deinit();
    try std.testing.expectError(error.InvalidUsage, publish(&memory, null, "next", &doc, true));
    try std.testing.expectEqual(@as(usize, 0), memory.histories.count());
    try std.testing.expectError(error.InvalidUsage, publish(null, dir, "next", &doc, true));
    try std.testing.expectError(error.FileNotFound, tmp.dir.openFile(iog.get(), "next.jsonl", .{}));
}

test "PZZ local slash import in memory keeps signed blocks and provider origin" {
    const a = std.testing.allocator;
    const raw =
        \\{"type":"session","version":3,"id":"s","timestamp":"","cwd":"synthetic"}
        \\{"type":"message","id":"a","parentId":null,"message":{"role":"assistant","api":"openai-completions","provider":"p","model":"m","content":[{"type":"thinking","thinking":"sample","thinkingSignature":"sig123"},{"type":"text","text":"answer"}],"stopReason":"stop"}}
        \\
    ;
    var doc = try pi.parseSession(a, raw);
    defer doc.deinit();
    var memory = core.session.MemoryStore{ .alloc = a };
    defer memory.session_store.deinit();
    try publish(&memory, null, "next", &doc, true);
    const events = memory.histories.get("next").?.items;
    var saved = try core.session.pi_interop.exportSession(a, events, .{ .session_id = "next", .cwd = ".", .timestamp = "" });
    defer saved.deinit();
    const message = saved.entries.items[0].messageObject() orelse return error.MessageLost;
    const block = message.get("content").?.array.items[0].object;
    try std.testing.expectEqualStrings("sig123", (block.get("thinkingSignature") orelse return error.SignatureLost).string);
    try std.testing.expectEqualStrings("p", (message.get("provider") orelse return error.OriginLost).string);
}
