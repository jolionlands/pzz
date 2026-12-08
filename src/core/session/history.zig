//! Branch navigation retains all original entries and publishes only a cursor.
const std = @import("std");
const iog = @import("iog");
const pi = @import("pi_format.zig");
const document = @import("document.zig");
const jstext = @import("../jstext.zig");

pub const Undo = struct { prompt: []u8, steps: usize };

/// Reports whether the user cancelled the navigation in progress.
pub const Cancel = struct {
    ctx: *anyopaque,
    check: *const fn (*anyopaque) anyerror!bool,
};

/// Why a multi-step rewind stopped.
pub const Stop = enum { complete, exhausted, canceled };

/// Told after a cursor is published: the active branch of session `sid` moved.
///
/// Pi emits `session_tree` when the tree is navigated (`agent-session.js:3406`)
/// and extensions react to it; the one observer is the `pi-web-access` package
/// port, which re-reads the branch's retained results (`index.ts:1814`). The
/// observer is process-wide, like the package's extension state, and null when
/// nothing listens.
pub const BranchObserver = struct {
    func: *const fn (sid: []const u8) void,
};
pub var branch_observer: ?BranchObserver = null;

fn branchPublished(sid: []const u8) void {
    if (branch_observer) |observer| observer.func(sid);
}

/// A rewind of `steps` user turns, prepared but not yet published.
pub const PreparedSteps = struct {
    doc: pi.Session,
    /// Text of the oldest user turn rewound to.
    prompt: []u8,
    /// What Pi leaves in the editor: each navigation fills it only while it is
    /// blank, so it holds the newest undone turn that had text.
    editor: []u8,
    steps: usize,
    stop: Stop,

    pub fn deinit(self: *PreparedSteps) void {
        self.doc.owner.free(self.prompt);
        self.doc.owner.free(self.editor);
        self.doc.deinit();
        self.* = undefined;
    }

    pub fn commit(self: *PreparedSteps, dir: std.Io.Dir, sid: []const u8) !void {
        try document.save(self.doc.owner, dir, sid, &self.doc);
        branchPublished(sid);
    }
};

pub const PreparedNavigation = struct {
    doc: pi.Session,

    pub fn deinit(self: *PreparedNavigation) void {
        self.doc.deinit();
        self.* = undefined;
    }

    pub fn commit(self: *PreparedNavigation, dir: std.Io.Dir, sid: []const u8) !void {
        try document.save(self.doc.owner, dir, sid, &self.doc);
        branchPublished(sid);
    }
};

pub fn undo(alloc: std.mem.Allocator, dir: std.Io.Dir, sid: []const u8, count: usize) !Undo {
    var prepared = try prepareUndo(alloc, dir, sid, count);
    defer prepared.deinit();
    try prepared.commit(dir, sid);
    const prompt = prepared.prompt;
    prepared.prompt = &.{};
    return .{ .prompt = prompt, .steps = prepared.steps };
}

/// Prepare the complete branch and prompt without publishing it. The caller can
/// allocate replacement UI/context state before committing and swapping state.
pub fn prepareUndo(alloc: std.mem.Allocator, dir: std.Io.Dir, sid: []const u8, count: usize) !PreparedSteps {
    return prepareUndoSteps(alloc, dir, sid, count, null);
}

/// Rewind like pi-undo: each step finds the last user message on the active
/// branch, then navigates to it, moving the leaf to its parent. A step that
/// finds no user message or whose navigation is cancelled stops the rewind;
/// every earlier step stays applied. Only a first step fails, with
/// NothingToUndo or Canceled.
pub fn prepareUndoSteps(alloc: std.mem.Allocator, dir: std.Io.Dir, sid: []const u8, steps: usize, cancel: ?Cancel) !PreparedSteps {
    if (steps == 0) return error.InvalidUndoCount;
    var session = document.load(alloc, dir, sid) catch |err| switch (err) {
        error.FileNotFound => return error.NothingToUndo,
        else => return err,
    };
    errdefer session.deinit();
    var index: std.StringHashMapUnmanaged(*const pi.Entry) = .empty;
    defer index.deinit(alloc);
    for (session.entries.items) |*entry| {
        try index.put(alloc, entry.id() orelse return error.InvalidSessionTree, entry);
    }

    var current = document.leaf(&session);
    var chosen: ?*const pi.Entry = null;
    var editor: []u8 = &.{};
    errdefer alloc.free(editor);
    var undone: usize = 0;
    var traversed: usize = 0;
    var stop: Stop = .complete;
    while (undone < steps) {
        const found = while (current) |id| {
            // The document validates graphs; retain a bound for in-memory callers.
            if (traversed >= session.entries.items.len) return error.InvalidSessionTree;
            traversed += 1;
            const entry = index.get(id) orelse return error.InvalidSessionTree;
            current = entry.parentId();
            const role = entry.messageRole() orelse continue;
            if (std.mem.eql(u8, role, "user")) break entry;
        } else null;
        const target = found orelse {
            stop = .exhausted;
            break;
        };
        if (cancel) |c| if (try c.check(c.ctx)) {
            if (undone == 0) return error.Canceled;
            stop = .canceled;
            break;
        };
        chosen = target;
        undone += 1;
        // Pi: `result.editorText && !editor.getText().trim()` before setText.
        if (jstext.trim(editor).len == 0) {
            // Pi: editorText joins the text blocks with no separator.
            const text = try promptText(alloc, target, "");
            if (text.len > 0) {
                alloc.free(editor);
                editor = text;
            } else alloc.free(text);
        }
    }
    const entry = chosen orelse return error.NothingToUndo;
    const prompt = try promptText(alloc, entry, "\n");
    errdefer alloc.free(prompt);
    try appendCursor(&session, entry.parentId());
    return .{ .doc = session, .prompt = prompt, .editor = editor, .steps = undone, .stop = stop };
}

pub fn navigate(alloc: std.mem.Allocator, dir: std.Io.Dir, sid: []const u8, target: ?[]const u8) !void {
    var prepared = try prepareNavigate(alloc, dir, sid, target);
    defer prepared.deinit();
    try prepared.commit(dir, sid);
}

pub fn prepareNavigate(alloc: std.mem.Allocator, dir: std.Io.Dir, sid: []const u8, target: ?[]const u8) !PreparedNavigation {
    var session = try document.load(alloc, dir, sid);
    errdefer session.deinit();
    try select(&session, target);
    return .{ .doc = session };
}

pub fn select(session: *pi.Session, target: ?[]const u8) !void {
    if (target) |id| {
        if (session.findEntry(id) == null) return error.InvalidNavigationTarget;
    }
    try appendCursor(session, target);
}

fn appendCursor(session: *pi.Session, target: ?[]const u8) !void {
    const arena = session.allocator();
    const now = iog.unixMilli();
    const stamp = pi.isoFromUnixMs(now);
    const id = try document.nextId(session, @bitCast(now));
    var payload = try pi.newObjectMap(arena);
    try payload.put(arena, "version", .{ .integer = 1 });
    try pi.appendEntry(session, try pi.newCustom(arena, id, target, try arena.dupe(u8, &stamp), "pz.cursor", .{ .object = payload }));
}

fn promptText(alloc: std.mem.Allocator, entry: *const pi.Entry, sep: []const u8) ![]u8 {
    const message = entry.messageObject() orelse return error.InvalidUserMessage;
    const content = message.get("content") orelse return alloc.dupe(u8, "");
    if (content == .string) return alloc.dupe(u8, content.string);
    if (content != .array) return error.InvalidUserMessage;
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    var first = true;
    for (content.array.items) |block| {
        if (block != .object) continue;
        const kind = block.object.get("type") orelse continue;
        if (kind != .string or !std.mem.eql(u8, kind.string, "text")) continue;
        const text = block.object.get("text") orelse return error.InvalidUserMessage;
        if (text != .string) return error.InvalidUserMessage;
        if (!first) try out.writer.writeAll(sep);
        try out.writer.writeAll(text.string);
        first = false;
    }
    return out.toOwnedSlice();
}

const fixture =
    \\{"type":"session","version":3,"id":"source","timestamp":"2026-10-20T00:00:00.000Z","cwd":"C:/work","pluginHeader":true}
    \\{"type":"message","id":"u1","parentId":null,"timestamp":"2026-10-20T00:00:00.000Z","message":{"role":"user","content":"first"}}
    \\{"type":"message","id":"a1","parentId":"u1","timestamp":"2026-10-20T00:00:00.000Z","message":{"role":"assistant","content":[{"type":"text","text":"answer one"}]}}
    \\{"type":"message","id":"abandoned","parentId":"u1","timestamp":"2026-10-20T00:00:00.000Z","message":{"role":"assistant","content":[{"type":"text","text":"other branch"}]},"unknown":true}
    \\{"type":"message","id":"u2","parentId":"a1","timestamp":"2026-10-20T00:00:00.000Z","message":{"role":"user","content":[{"type":"text","text":"second"},{"type":"image","data":"abc","mimeType":"image/png"},{"type":"text","text":"line"}]}}
    \\{"type":"message","id":"a2","parentId":"u2","timestamp":"2026-10-20T00:00:00.000Z","message":{"role":"assistant","content":[{"type":"text","text":"answer two"}]}}
    \\{"type":"compaction","id":"c1","parentId":"a2","timestamp":"2026-10-20T00:00:00.000Z","summary":"history compacted","firstKeptEntryId":"u2"}
    \\{"type":"custom","id":"p1","parentId":"c1","timestamp":"2026-10-20T00:00:00.000Z","customType":"plugin.state","data":{"value":17}}
    \\
;

test "undo follows full branch across compaction and preserves abandoned history" {
    const alloc = std.testing.allocator;
    const Case = struct { count: usize, prompt: []const u8, steps: usize, parent: ?[]const u8 };
    const cases = [_]Case{
        .{ .count = 1, .prompt = "second\nline", .steps = 1, .parent = "a1" },
        .{ .count = 2, .prompt = "first", .steps = 2, .parent = null },
        .{ .count = 9, .prompt = "first", .steps = 2, .parent = null },
    };
    for (cases) |case| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try tmp.dir.writeFile(iog.get(), .{ .sub_path = "source.jsonl", .data = fixture });
        const result = try undo(alloc, tmp.dir, "source", case.count);
        defer alloc.free(result.prompt);
        try std.testing.expectEqualStrings(case.prompt, result.prompt);
        try std.testing.expectEqual(case.steps, result.steps);
        var retained = try pi.readSessionFile(alloc, tmp.dir, "source.jsonl");
        defer retained.deinit();
        try std.testing.expectEqual(@as(usize, 8), retained.entries.items.len);
        const cursor = retained.entries.items[retained.entries.items.len - 1];
        try std.testing.expectEqualStrings("pz.cursor", cursor.customType().?);
        if (case.parent) |parent| {
            try std.testing.expectEqualStrings(parent, cursor.parentId().?);
        } else {
            try std.testing.expect(cursor.parentId() == null);
            try std.testing.expectError(error.NothingToUndo, undo(alloc, tmp.dir, "source", 1));
        }
        const original = try pi.writeSessionAlloc(alloc, &retained);
        defer alloc.free(original);
        try std.testing.expect(std.mem.indexOf(u8, original, "\"unknown\":true") != null);
        try std.testing.expect(std.mem.indexOf(u8, original, "\"pluginHeader\":true") != null);
        try std.testing.expectEqualStrings("u1", retained.findEntry("abandoned").?.parentId().?);
        try std.testing.expect(retained.findEntry("a2") != null);
    }
}

test "undo rejects zero without changing the session" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "source.jsonl", .data = fixture });
    try std.testing.expectError(error.InvalidUndoCount, undo(alloc, tmp.dir, "source", 0));
    const raw = try tmp.dir.readFileAlloc(iog.get(), "source.jsonl", alloc, .limited(8192));
    defer alloc.free(raw);
    try std.testing.expectEqualStrings(fixture, raw);
}

test "undo in a new withheld session has no prompt to undo" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try std.testing.expectError(error.NothingToUndo, undo(std.testing.allocator, tmp.dir, "new", 1));
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(iog.get(), "new.jsonl", .{}));
}

test "navigation validates targets before publishing and permits root" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "source.jsonl", .data = fixture });
    try std.testing.expectError(error.InvalidNavigationTarget, navigate(alloc, tmp.dir, "source", "missing"));
    const before = try tmp.dir.readFileAlloc(iog.get(), "source.jsonl", alloc, .limited(8192));
    defer alloc.free(before);
    try std.testing.expectEqualStrings(fixture, before);
    try navigate(alloc, tmp.dir, "source", "a1");
    const result = try undo(alloc, tmp.dir, "source", 1);
    defer alloc.free(result.prompt);
    try std.testing.expectEqualStrings("first", result.prompt);
    try navigate(alloc, tmp.dir, "source", null);
    try std.testing.expectError(error.NothingToUndo, undo(alloc, tmp.dir, "source", 1));
}

test "undo and navigation leave history unchanged when publication is locked" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "source.jsonl", .data = fixture });
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "source.jsonl.lock", .data = "locked" });
    try std.testing.expectError(error.SessionBusy, undo(alloc, tmp.dir, "source", 1));
    try std.testing.expectError(error.SessionBusy, navigate(alloc, tmp.dir, "source", "a1"));
    const raw = try tmp.dir.readFileAlloc(iog.get(), "source.jsonl", alloc, .limited(8192));
    defer alloc.free(raw);
    try std.testing.expectEqualStrings(fixture, raw);
}

const three_turns = fixture ++
    \\{"type":"message","id":"u3","parentId":"p1","timestamp":"2026-10-20T00:00:00.000Z","message":{"role":"user","content":"third"}}
    \\{"type":"message","id":"a3","parentId":"u3","timestamp":"2026-10-20T00:00:00.000Z","message":{"role":"assistant","content":"answer three"}}
    \\
;

fn readSource(alloc: std.mem.Allocator, dir: std.Io.Dir) ![]u8 {
    return dir.readFileAlloc(iog.get(), "source.jsonl", alloc, .limited(16384));
}

// pi-undo navigates one user turn per step and reports "no more on this
// branch" only when a step past the last user turn was requested.
test "P26 one user turn per step with installed stop reasons" {
    const alloc = std.testing.allocator;
    const Case = struct { steps: usize, undone: usize, stop: Stop, prompt: []const u8, parent: ?[]const u8 };
    // The editor keeps the newest undone turn: later steps find it non-blank.
    const cases = [_]Case{
        .{ .steps = 1, .undone = 1, .stop = .complete, .prompt = "third", .parent = "p1" },
        .{ .steps = 2, .undone = 2, .stop = .complete, .prompt = "second\nline", .parent = "a1" },
        .{ .steps = 3, .undone = 3, .stop = .complete, .prompt = "first", .parent = null },
        .{ .steps = 4, .undone = 3, .stop = .exhausted, .prompt = "first", .parent = null },
        .{ .steps = std.math.maxInt(usize), .undone = 3, .stop = .exhausted, .prompt = "first", .parent = null },
    };
    for (cases) |case| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try tmp.dir.writeFile(iog.get(), .{ .sub_path = "source.jsonl", .data = three_turns });
        var prepared = try prepareUndoSteps(alloc, tmp.dir, "source", case.steps, null);
        defer prepared.deinit();
        try std.testing.expectEqual(case.undone, prepared.steps);
        try std.testing.expectEqual(case.stop, prepared.stop);
        try std.testing.expectEqualStrings(case.prompt, prepared.prompt);
        try std.testing.expectEqualStrings("third", prepared.editor);
        const unpublished = try readSource(alloc, tmp.dir);
        defer alloc.free(unpublished);
        try std.testing.expectEqualStrings(three_turns, unpublished);
        try prepared.commit(tmp.dir, "source");
        var retained = try pi.readSessionFile(alloc, tmp.dir, "source.jsonl");
        defer retained.deinit();
        const cursor = retained.entries.items[retained.entries.items.len - 1];
        try std.testing.expectEqualStrings("pz.cursor", cursor.customType().?);
        if (case.parent) |parent| {
            try std.testing.expectEqualStrings(parent, cursor.parentId().?);
        } else {
            try std.testing.expect(cursor.parentId() == null);
            try std.testing.expectError(error.NothingToUndo, prepareUndoSteps(alloc, tmp.dir, "source", 1, null));
        }
    }
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try std.testing.expectError(error.NothingToUndo, prepareUndoSteps(alloc, tmp.dir, "new", 1, null));
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "source.jsonl", .data = three_turns });
    try std.testing.expectError(error.InvalidUndoCount, prepareUndoSteps(alloc, tmp.dir, "source", 0, null));
}

// Pi fills the editor only while it is blank after JS trim; an empty user
// turn leaves it blank, a white-space-only one fills it but stays blank.
test "P26 editor holds the newest undone turn that had text" {
    const alloc = std.testing.allocator;
    const Case = struct { third: []const u8, editor: []const u8 };
    for ([_]Case{
        .{ .third = "\"\"", .editor = "secondline" },
        .{ .third = "\"  \\u00a0\"", .editor = "secondline" },
        .{ .third = "\" newest \"", .editor = " newest " },
    }) |case| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const source = try std.mem.concat(alloc, u8, &.{
            fixture,
            "{\"type\":\"message\",\"id\":\"u3\",\"parentId\":\"p1\",\"timestamp\":\"2026-10-20T00:00:00.000Z\",\"message\":{\"role\":\"user\",\"content\":",
            case.third,
            "}}\n{\"type\":\"message\",\"id\":\"a3\",\"parentId\":\"u3\",\"timestamp\":\"2026-10-20T00:00:00.000Z\",\"message\":{\"role\":\"assistant\",\"content\":\"answer three\"}}\n",
        });
        defer alloc.free(source);
        try tmp.dir.writeFile(iog.get(), .{ .sub_path = "source.jsonl", .data = source });
        var prepared = try prepareUndoSteps(alloc, tmp.dir, "source", 2, null);
        defer prepared.deinit();
        try std.testing.expectEqualStrings(case.editor, prepared.editor);
        try std.testing.expectEqualStrings("second\nline", prepared.prompt);
    }
}

// A cancelled navigation stops the rewind; every earlier step stays applied.
test "P26 cancellation before a step keeps every completed step" {
    const alloc = std.testing.allocator;
    const CancelAt = struct {
        at: usize,
        calls: usize = 0,
        fn check(ctx: *anyopaque) anyerror!bool {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.calls += 1;
            return self.calls == self.at;
        }
    };
    {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try tmp.dir.writeFile(iog.get(), .{ .sub_path = "source.jsonl", .data = three_turns });
        var first = CancelAt{ .at = 1 };
        try std.testing.expectError(error.Canceled, prepareUndoSteps(alloc, tmp.dir, "source", 3, .{ .ctx = &first, .check = CancelAt.check }));
        try std.testing.expectEqual(@as(usize, 1), first.calls);
        const raw = try readSource(alloc, tmp.dir);
        defer alloc.free(raw);
        try std.testing.expectEqualStrings(three_turns, raw);
    }
    {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try tmp.dir.writeFile(iog.get(), .{ .sub_path = "source.jsonl", .data = three_turns });
        var second = CancelAt{ .at = 2 };
        var prepared = try prepareUndoSteps(alloc, tmp.dir, "source", 3, .{ .ctx = &second, .check = CancelAt.check });
        defer prepared.deinit();
        try std.testing.expectEqual(@as(usize, 2), second.calls);
        try std.testing.expectEqual(@as(usize, 1), prepared.steps);
        try std.testing.expectEqual(Stop.canceled, prepared.stop);
        try std.testing.expectEqualStrings("third", prepared.prompt);
        try prepared.commit(tmp.dir, "source");
        var retained = try pi.readSessionFile(alloc, tmp.dir, "source.jsonl");
        defer retained.deinit();
        try std.testing.expectEqualStrings("p1", retained.entries.items[retained.entries.items.len - 1].parentId().?);
    }
    {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try tmp.dir.writeFile(iog.get(), .{ .sub_path = "source.jsonl", .data = three_turns });
        var never = CancelAt{ .at = 4 };
        var prepared = try prepareUndoSteps(alloc, tmp.dir, "source", 3, .{ .ctx = &never, .check = CancelAt.check });
        defer prepared.deinit();
        try std.testing.expectEqual(@as(usize, 3), never.calls);
        try std.testing.expectEqual(@as(usize, 3), prepared.steps);
        try std.testing.expectEqual(Stop.complete, prepared.stop);
    }
}

test "prepared undo and navigation defer publication until explicit commit" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "source.jsonl", .data = fixture });
    {
        var cancelled = try prepareNavigate(alloc, tmp.dir, "source", null);
        defer cancelled.deinit();
    }
    var prepared = try prepareUndo(alloc, tmp.dir, "source", 1);
    defer prepared.deinit();
    const before = try tmp.dir.readFileAlloc(iog.get(), "source.jsonl", alloc, .limited(8192));
    defer alloc.free(before);
    try std.testing.expectEqualStrings(fixture, before);
    try std.testing.expectEqualStrings("second\nline", prepared.prompt);
    try std.testing.expectEqual(@as(usize, 1), prepared.steps);
    try std.testing.expectEqual(@as(usize, 8), prepared.doc.entries.items.len);
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "source.jsonl.lock", .data = "locked" });
    try std.testing.expectError(error.SessionBusy, prepared.commit(tmp.dir, "source"));
    try tmp.dir.deleteFile(iog.get(), "source.jsonl.lock");
    try prepared.commit(tmp.dir, "source");
    const next = try undo(alloc, tmp.dir, "source", 1);
    defer alloc.free(next.prompt);
    try std.testing.expectEqualStrings("first", next.prompt);
}
