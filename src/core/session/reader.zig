//! Selected-branch replay from the canonical Pi JSONL document.
const std = @import("std");
const iog = @import("iog");
const schema = @import("schema.zig");
const path = @import("path.zig");
const secure = @import("../fs_secure.zig");
const pi = @import("pi_format.zig");
const interop = @import("pi_interop.zig");
const display = @import("display.zig");

pub const Event = schema.Event;
pub const Diagnostic = pi.Diagnostic;
pub const Opts = struct {
    max_line_bytes: usize = 16 * 1024 * 1024,
    /// Attach complete Pi assistant carriers on replay. Only Pi-profile runs
    /// enable this; the native default replays exactly the pre-carrier events.
    pi_carriers: bool = false,
};

pub const ReplayReader = struct {
    alloc: std.mem.Allocator,
    events: []Event,
    pos: usize = 0,
    line_no: usize = 0,

    pub fn init(alloc: std.mem.Allocator, dir: std.Io.Dir, sid: []const u8, opts: Opts) !ReplayReader {
        var diagnostic: Diagnostic = .{};
        return initDiagnostic(alloc, dir, sid, opts, &diagnostic);
    }

    pub fn initDiagnostic(alloc: std.mem.Allocator, dir: std.Io.Dir, sid: []const u8, opts: Opts, diagnostic: *Diagnostic) !ReplayReader {
        return readModel(alloc, .{ .file = alloc, .document = alloc }, dir, sid, opts, diagnostic);
    }

    /// Store reads run on every turn. Release the file before projection
    /// and the decoded document before returning the owned events.
    pub fn initForStore(alloc: std.mem.Allocator, work: std.mem.Allocator, dir: std.Io.Dir, sid: []const u8, opts: Opts) !ReplayReader {
        var diagnostic: Diagnostic = .{};
        var arena = std.heap.ArenaAllocator.init(work);
        defer arena.deinit();
        return readModel(alloc, .{ .file = work, .document = arena.allocator() }, dir, sid, opts, &diagnostic);
    }

    const Scratch = struct { file: std.mem.Allocator, document: std.mem.Allocator };

    fn readModel(alloc: std.mem.Allocator, scratch: Scratch, dir: std.Io.Dir, sid: []const u8, opts: Opts, diagnostic: *Diagnostic) !ReplayReader {
        diagnostic.* = .{};
        if (opts.max_line_bytes == 0) return error.InvalidMaxLineBytes;
        const name = try path.sidJsonlAlloc(alloc, sid);
        defer alloc.free(name);
        const file = try secure.openConfined(dir, name, .{ .mode = .read_only });
        defer file.close(iog.get());
        var line_no: usize = 0;
        var doc = read: {
            const bytes = try iog.readFileAllocHandle(scratch.file, file, pi.max_session_bytes);
            defer scratch.file.free(bytes);
            var lines = std.mem.splitScalar(u8, bytes, '\n');
            while (lines.next()) |raw| {
                line_no += 1;
                if (raw.len > opts.max_line_bytes) {
                    diagnostic.line = line_no;
                    return error.ReplayLineTooLong;
                }
            }
            // A valid document ends in LF. The last split is the empty tail.
            line_no -= 1;
            break :read try pi.parseReplay(scratch.document, bytes, diagnostic);
        };
        defer doc.deinit();
        const events = try interop.importEventsDiagnosticOpts(alloc, &doc, diagnostic, .{ .pi_carriers = opts.pi_carriers });
        return .{ .alloc = alloc, .events = events, .line_no = line_no };
    }

    /// The replay for a view: the document comes from `display.load`, so a
    /// tool result too big to show is shortened and nothing holds it. The
    /// model's history is `init`.
    pub fn initView(alloc: std.mem.Allocator, dir: std.Io.Dir, sid: []const u8, opts: Opts) !ReplayReader {
        var diagnostic: Diagnostic = .{};
        var doc = try display.load(alloc, dir, sid, .{}, null);
        defer doc.deinit();
        const events = try interop.importEventsDiagnosticOpts(alloc, &doc, &diagnostic, .{ .pi_carriers = opts.pi_carriers });
        return .{ .alloc = alloc, .events = events, .line_no = doc.entries.items.len + 1 };
    }

    /// Borrowed storage remains valid until deinit, including later next calls.
    pub fn next(self: *ReplayReader) !?Event {
        if (self.pos == self.events.len) return null;
        const event = self.events[self.pos];
        self.pos += 1;
        return event;
    }

    pub fn nextDup(self: *ReplayReader, alloc: std.mem.Allocator) !?Event {
        const event = (try self.next()) orelse return null;
        return try event.dupe(alloc);
    }

    pub fn line(self: *const ReplayReader) usize {
        return self.line_no;
    }

    pub fn deinit(self: *ReplayReader) void {
        interop.freeEvents(self.alloc, self.events);
        self.* = undefined;
    }
};

const fixture = @embedFile("fixtures/pi_session_v3.jsonl");

test "canonical replay opens the real Pi fixture" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "pi.jsonl", .data = fixture });
    var rdr = try ReplayReader.init(std.testing.allocator, tmp.dir, "pi", .{});
    defer rdr.deinit();
    const first = (try rdr.next()) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("the user said hello", first.data.prompt.text);
    var n: usize = 1;
    while (try rdr.next()) |_| n += 1;
    try std.testing.expectEqual(@as(usize, 13), n);
    try std.testing.expectEqual(@as(usize, 13), rdr.line());
}

test "canonical replay follows a cursor and keeps an abandoned branch" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const raw =
        "{\"type\":\"session\",\"version\":3,\"id\":\"s\",\"timestamp\":\"t\",\"cwd\":\"/\"}\n" ++
        "{\"type\":\"message\",\"id\":\"a\",\"parentId\":null,\"message\":{\"role\":\"user\",\"content\":\"kept\"}}\n" ++
        "{\"type\":\"message\",\"id\":\"b\",\"parentId\":\"a\",\"message\":{\"role\":\"assistant\",\"content\":[{\"type\":\"text\",\"text\":\"abandoned\"}]}}\n" ++
        "{\"type\":\"custom\",\"id\":\"c\",\"parentId\":\"a\",\"customType\":\"pz.cursor\",\"data\":{\"version\":1}}\n";
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "s.jsonl", .data = raw });
    var rdr = try ReplayReader.init(alloc, tmp.dir, "s", .{});
    defer rdr.deinit();
    try std.testing.expectEqualStrings("kept", (try rdr.next()).?.data.prompt.text);
    const marker = (try rdr.next()) orelse return error.TestUnexpectedResult;
    try expectCursorMetadata(alloc, marker);
    try std.testing.expect((try rdr.next()) == null);
    const bytes = try tmp.dir.readFileAlloc(iog.get(), "s.jsonl", alloc, .limited(4096));
    defer alloc.free(bytes);
    try std.testing.expectEqualStrings(raw, bytes);
}

test "canonical replay root cursor is an empty branch" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const raw =
        "{\"type\":\"session\",\"version\":3,\"id\":\"s\"}\n" ++
        "{\"type\":\"message\",\"id\":\"a\",\"parentId\":null,\"message\":{\"role\":\"user\",\"content\":\"old\"}}\n" ++
        "{\"type\":\"custom\",\"id\":\"c\",\"parentId\":null,\"customType\":\"pz.cursor\",\"data\":{\"version\":1}}\n";
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "s.jsonl", .data = raw });
    var rdr = try ReplayReader.init(std.testing.allocator, tmp.dir, "s", .{});
    defer rdr.deinit();
    const marker = (try rdr.next()) orelse return error.TestUnexpectedResult;
    try expectCursorMetadata(std.testing.allocator, marker);
    try std.testing.expect((try rdr.next()) == null);
}

fn expectCursorMetadata(alloc: std.mem.Allocator, event: Event) !void {
    try std.testing.expect(event.data == .noop);
    const custom = event.custom orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(usize, 1), custom.len);
    const metadata = try std.fmt.allocPrint(alloc, "{s}:{s}", .{ custom[0].custom_type, custom[0].data_json });
    defer alloc.free(metadata);
    try @import("../../test/helpers.zig").expectSnapText(@src(), "pz.cursor:{\"version\":1}", metadata);
}

test "canonical replay rejects malformed and native v1 without fallback" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const header = "{\"type\":\"session\",\"version\":3,\"id\":\"s\"}\n";
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "bad.jsonl", .data = header ++ "not json\n" });
    var diagnostic: Diagnostic = .{};
    try std.testing.expectError(error.MalformedSessionLine, ReplayReader.initDiagnostic(std.testing.allocator, tmp.dir, "bad", .{}, &diagnostic));
    try std.testing.expectEqual(@as(usize, 2), diagnostic.line);
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "bad.jsonl", .data = "{\"version\":1,\"at_ms\":0,\"data\":{\"noop\":{}}}\n" });
    try std.testing.expectError(error.LegacySessionFormat, ReplayReader.init(std.testing.allocator, tmp.dir, "bad", .{}));
}

test "canonical replay refuses a torn append and bounds each physical line" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "s.jsonl", .data = "{\"type\":\"session\",\"id\":\"s\"}" });
    try std.testing.expectError(error.TornSessionLine, ReplayReader.init(std.testing.allocator, tmp.dir, "s", .{}));
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "s.jsonl", .data = fixture });
    try std.testing.expectError(error.ReplayLineTooLong, ReplayReader.init(std.testing.allocator, tmp.dir, "s", .{ .max_line_bytes = 100 }));
    try std.testing.expectError(error.InvalidMaxLineBytes, ReplayReader.init(std.testing.allocator, tmp.dir, "s", .{ .max_line_bytes = 0 }));
    try std.testing.expectError(error.InvalidSessionId, ReplayReader.init(std.testing.allocator, tmp.dir, "a/b", .{}));
}

test "canonical nextDup survives later calls and reader destruction" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "s.jsonl", .data = fixture });
    var rdr = try ReplayReader.init(alloc, tmp.dir, "s", .{});
    const event = (try rdr.nextDup(alloc)).?;
    defer event.free(alloc);
    while (try rdr.next()) |_| {}
    rdr.deinit();
    try std.testing.expectEqualStrings("the user said hello", event.data.prompt.text);
}

test "fuzz canonical reader survives arbitrary JSONL without modifying source" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) !void {
            const bytes = smith.in orelse "";
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            try tmp.dir.writeFile(iog.get(), .{ .sub_path = "s.jsonl", .data = bytes });
            var rdr = ReplayReader.init(std.testing.allocator, tmp.dir, "s", .{}) catch return;
            defer rdr.deinit();
            while (try rdr.next()) |_| {}
        }
    }.run, .{ .corpus = &.{ fixture, "\xff\xfe\x00\x01\n", "{}\n", "{\"version\":1,\"data\":{}}\n" } });
}

test "READER-VIEW a view replay shortens a big tool result and gives every other event as the replay does" {
    const alloc = std.testing.allocator;
    var raw: std.ArrayList(u8) = .empty;
    defer raw.deinit(alloc);
    try raw.appendSlice(alloc, "{\"type\":\"session\",\"version\":3,\"id\":\"v\",\"timestamp\":\"2026-01-01T00:00:00.000Z\",\"cwd\":\"/w\"}\n");
    try raw.appendSlice(alloc, "{\"type\":\"message\",\"id\":\"u0\",\"parentId\":null,\"timestamp\":\"2026-01-01T00:00:01.000Z\",\"message\":{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":\"run it\"}],\"timestamp\":1767225601000}}\n");
    try raw.appendSlice(alloc, "{\"type\":\"message\",\"id\":\"t0\",\"parentId\":\"u0\",\"timestamp\":\"2026-01-01T00:00:02.000Z\",\"message\":{\"role\":\"toolResult\",\"toolCallId\":\"c0\",\"toolName\":\"bash\",\"content\":[{\"type\":\"text\",\"text\":\"");
    try raw.appendNTimes(alloc, 'x', 300 * 1024);
    try raw.appendSlice(alloc, "\"}],\"isError\":false,\"timestamp\":1767225602000}}\n");
    try raw.appendSlice(alloc, "{\"type\":\"message\",\"id\":\"u1\",\"parentId\":\"t0\",\"timestamp\":\"2026-01-01T00:00:03.000Z\",\"message\":{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":\"and now\"}],\"timestamp\":1767225603000}}\n");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "v.jsonl", .data = raw.items });

    var whole = try ReplayReader.init(alloc, tmp.dir, "v", .{});
    defer whole.deinit();
    var view = try ReplayReader.initView(alloc, tmp.dir, "v", .{});
    defer view.deinit();
    try std.testing.expectEqual(whole.events.len, view.events.len);
    var shortened: usize = 0;
    for (whole.events, view.events) |a, b| {
        try std.testing.expectEqual(std.meta.activeTag(a.data), std.meta.activeTag(b.data));
        if (a.data == .tool_result) {
            try std.testing.expect(a.data.tool_result.output.len >= 300 * 1024);
            try std.testing.expect(b.data.tool_result.output.len < 10 * 1024);
            shortened += 1;
        } else {
            const x = try schema.encodeAlloc(alloc, a);
            defer alloc.free(x);
            const y = try schema.encodeAlloc(alloc, b);
            defer alloc.free(y);
            try std.testing.expectEqualStrings(x, y);
        }
    }
    try std.testing.expectEqual(@as(usize, 1), shortened);
}
