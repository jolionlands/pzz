//! Explicit migration of retired pz-v1 event logs into Pi session documents.
const std = @import("std");
const iog = @import("iog");
const pi = @import("../core/session/pi_format.zig");
const schema = @import("../core/session/schema.zig");
const document = @import("../core/session/document.zig");
const secure = @import("../core/fs_secure.zig");

pub const usage = "usage: pz session import --from pz-v1 <source.jsonl> <destination.jsonl>\n";

pub const Request = struct { source: []const u8, destination: []const u8 };

/// Locations borrow the request paths; line zero denotes a file operation.
pub const Diagnostic = struct {
    path: ?[]const u8 = null,
    line: usize = 0,
    cause: ?anyerror = null,

    pub fn formatAlloc(self: Diagnostic, alloc: std.mem.Allocator, err: anyerror) ![]u8 {
        const cause = self.cause orelse err;
        if (self.path) |path| {
            if (self.line > 0) return std.fmt.allocPrint(alloc, "error: session import: {s}:{d}: {s}\n{s}", .{ path, self.line, @errorName(cause), usage });
            return std.fmt.allocPrint(alloc, "error: session import: {s}: {s}\n{s}", .{ path, @errorName(cause), usage });
        }
        return std.fmt.allocPrint(alloc, "error: session import: {s}\n{s}", .{ @errorName(cause), usage });
    }
};

pub fn parse(argv: []const []const u8) !Request {
    if (argv.len != 5 or !std.mem.eql(u8, argv[0], "import") or
        !std.mem.eql(u8, argv[1], "--from") or !std.mem.eql(u8, argv[2], "pz-v1") or
        argv[3].len == 0 or argv[4].len == 0) return error.InvalidSessionCommand;
    return .{ .source = argv[3], .destination = argv[4] };
}

pub fn importV1(alloc: std.mem.Allocator, source_dir: std.Io.Dir, source: []const u8, dest_dir: std.Io.Dir, dest_sid: []const u8) !void {
    var diagnostic: Diagnostic = .{};
    return importDiagnostic(alloc, source_dir, source, dest_dir, dest_sid, .{ .source = source, .destination = dest_sid }, &diagnostic);
}

const Limits = struct { bytes: usize = pi.max_session_bytes, line_bytes: usize = 1024 * 1024 };

fn readLegacy(alloc: std.mem.Allocator, file: std.Io.File, limits: Limits, diagnostic: *Diagnostic) ![]u8 {
    var raw: std.ArrayList(u8) = .empty;
    errdefer raw.deinit(alloc);
    var buffer: [8192]u8 = undefined;
    var line: usize = 1;
    var line_bytes: usize = 0;
    var total: usize = 0;
    while (true) {
        const n = iog.fileRead(file, &buffer) catch |err| switch (err) {
            error.EndOfStream => break,
            else => return err,
        };
        if (n == 0) break;
        for (buffer[0..n]) |byte| {
            if (total == limits.bytes) {
                diagnostic.line = line;
                diagnostic.cause = error.SessionTooLarge;
                return error.InvalidLegacySession;
            }
            total += 1;
            if (byte == '\n') {
                line += 1;
                line_bytes = 0;
            } else {
                line_bytes += 1;
                if (line_bytes > limits.line_bytes) {
                    diagnostic.line = line;
                    diagnostic.cause = error.SessionLineTooLong;
                    return error.InvalidLegacySession;
                }
            }
        }
        try raw.appendSlice(alloc, buffer[0..n]);
    }
    return raw.toOwnedSlice(alloc);
}

fn importDiagnostic(alloc: std.mem.Allocator, source_dir: std.Io.Dir, source: []const u8, dest_dir: std.Io.Dir, dest_sid: []const u8, paths: Request, diagnostic: *Diagnostic) !void {
    diagnostic.* = .{ .path = paths.source };
    const file = try secure.openConfined(source_dir, source, .{});
    const raw = blk: {
        defer file.close(iog.get());
        break :blk try readLegacy(alloc, file, .{}, diagnostic);
    };
    defer alloc.free(raw);
    if (raw.len == 0) {
        diagnostic.line = 1;
        diagnostic.cause = error.EmptySessionFile;
        return error.InvalidLegacySession;
    }
    if (raw[raw.len - 1] != '\n') {
        diagnostic.line = std.mem.count(u8, raw, "\n") + 1;
        diagnostic.cause = error.TornSessionLine;
        return error.InvalidLegacySession;
    }
    var events: std.ArrayList(schema.Event) = .empty;
    defer {
        for (events.items) |event| event.free(alloc);
        events.deinit(alloc);
    }
    var lines = std.mem.splitScalar(u8, raw, '\n');
    while (lines.next()) |line| {
        diagnostic.line += 1;
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (trimmed.len == 0) continue;
        var syntax_cause: ?anyerror = null;
        @import("../core/session/json_depth.zig").checkRawDiagnostic(trimmed, 0, &syntax_cause) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => {
                diagnostic.cause = syntax_cause orelse err;
                return error.InvalidLegacySession;
            },
        };
        var decoded = schema.decodeSlice(alloc, trimmed) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => {
                diagnostic.cause = err;
                return error.InvalidLegacySession;
            },
        };
        defer decoded.deinit();
        @import("../core/session/pi_interop.zig").validateEventJson(decoded.value) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => {
                diagnostic.cause = err;
                return error.InvalidLegacySession;
            },
        };
        const event = try decoded.value.dupe(alloc);
        errdefer event.free(alloc);
        try events.append(alloc, event);
    }
    if (events.items.len == 0) {
        diagnostic.line = 1;
        diagnostic.cause = error.EmptySessionFile;
        return error.InvalidLegacySession;
    }
    diagnostic.line = 0;
    const cwd = try iog.realpathAlloc(alloc, iog.cwd(), ".");
    defer alloc.free(cwd);
    const timestamp = pi.isoFromUnixMs(events.items[0].at_ms);
    var doc = try pi.initSession(alloc, .{ .id = dest_sid, .version = 3, .parent_session = null, .timestamp = &timestamp, .cwd = cwd });
    defer doc.deinit();
    try document.appendEvents(&doc, events.items);
    diagnostic.* = .{ .path = paths.destination };
    try document.saveExclusive(alloc, dest_dir, dest_sid, &doc);
}

test "session depth: legacy import preserves raw arguments and rejects deep unknown fields" {
    const alloc = std.testing.allocator;
    const depth_fixture = @import("../core/session/depth_fixture.zig");
    for (depth_fixture.levels) |levels| {
        const args = try depth_fixture.nested(alloc, levels);
        defer alloc.free(args);
        const encoded = try schema.encodeAlloc(alloc, .{ .data = .{ .tool_call = .{ .id = "tc", .name = "bash", .args = args } } });
        defer alloc.free(encoded);
        const raw = try std.mem.concat(alloc, u8, &.{ encoded, "\n" });
        defer alloc.free(raw);
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try tmp.dir.writeFile(iog.get(), .{ .sub_path = "old.jsonl", .data = raw });
        try importV1(alloc, tmp.dir, "old.jsonl", tmp.dir, "s");
        var doc = try document.load(alloc, tmp.dir, "s");
        defer doc.deinit();
        const events = try @import("../core/session/pi_interop.zig").importEvents(alloc, &doc);
        defer @import("../core/session/pi_interop.zig").freeEvents(alloc, events);
        try std.testing.expect(std.mem.eql(u8, args, events[0].data.tool_call.args));
        const shallow = try schema.encodeAlloc(alloc, .{ .data = .{ .text = .{ .text = "answer" } } });
        defer alloc.free(shallow);
        const invalid = try std.mem.concat(alloc, u8, &.{ shallow[0 .. shallow.len - 1], ",\"future\":", args, "}\n" });
        defer alloc.free(invalid);
        try tmp.dir.writeFile(iog.get(), .{ .sub_path = "bad.jsonl", .data = invalid });
        var diagnostic: Diagnostic = .{};
        try std.testing.expectError(error.InvalidLegacySession, importDiagnostic(alloc, tmp.dir, "bad.jsonl", tmp.dir, "refused", .{ .source = "bad.jsonl", .destination = "refused.jsonl" }, &diagnostic));
        try std.testing.expectEqual(error.SessionJsonDepthExceeded, diagnostic.cause.?);
        try std.testing.expectEqual(@as(usize, 1), diagnostic.line);
        try std.testing.expectError(error.FileNotFound, tmp.dir.openFile(iog.get(), "refused.jsonl", .{}));
    }
}

test "session depth: legacy embedded JSON errors retain their source line" {
    const alloc = std.testing.allocator;
    const depth_fixture = @import("../core/session/depth_fixture.zig");
    for (depth_fixture.levels) |levels| {
        const deep = try depth_fixture.nested(alloc, levels);
        defer alloc.free(deep);
        for ([_]schema.Event{
            .{ .custom = &.{.{ .custom_type = "plugin", .data_json = deep }} },
            .{ .data = .{ .tool_result = .{ .id = "tc", .output = "ok", .details_json = deep } } },
        }) |event| {
            const first = try schema.encodeAlloc(alloc, .{ .data = .{ .text = .{ .text = "answer" } } });
            defer alloc.free(first);
            const second = try schema.encodeAlloc(alloc, event);
            defer alloc.free(second);
            const raw = try std.mem.concat(alloc, u8, &.{ first, "\n", second, "\n" });
            defer alloc.free(raw);
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            try tmp.dir.writeFile(iog.get(), .{ .sub_path = "old.jsonl", .data = raw });
            var diagnostic: Diagnostic = .{};
            try std.testing.expectError(error.InvalidLegacySession, importDiagnostic(alloc, tmp.dir, "old.jsonl", tmp.dir, "refused", .{ .source = "old.jsonl", .destination = "refused.jsonl" }, &diagnostic));
            const state = try std.fmt.allocPrint(alloc, "line={d} cause={s}", .{ diagnostic.line, @errorName(diagnostic.cause orelse return error.TestUnexpectedResult) });
            defer alloc.free(state);
            try (@import("ohsnap"){}).snap(@src(),
                \\[]u8
                \\  "line=2 cause=SessionJsonDepthExceeded"
            ).expectEqual(state);
            try std.testing.expectError(error.FileNotFound, tmp.dir.openFile(iog.get(), "refused.jsonl", .{}));
        }
    }
}

pub fn run(alloc: std.mem.Allocator, argv: []const []const u8) ![]u8 {
    var diagnostic: Diagnostic = .{};
    return runDiagnostic(alloc, argv, &diagnostic);
}

pub fn runDiagnostic(alloc: std.mem.Allocator, argv: []const []const u8, diagnostic: *Diagnostic) ![]u8 {
    diagnostic.* = .{};
    const req = try parse(argv);
    const dest_name = std.fs.path.basename(req.destination);
    diagnostic.path = req.destination;
    if (!std.mem.endsWith(u8, dest_name, ".jsonl")) return error.InvalidSessionCommand;
    diagnostic.path = req.source;
    var source_dir = try iog.cwd().openDir(iog.get(), std.fs.path.dirname(req.source) orelse ".", .{});
    defer source_dir.close(iog.get());
    diagnostic.path = req.destination;
    var dest_dir = try iog.cwd().openDir(iog.get(), std.fs.path.dirname(req.destination) orelse ".", .{});
    defer dest_dir.close(iog.get());
    try importDiagnostic(alloc, source_dir, std.fs.path.basename(req.source), dest_dir, dest_name[0 .. dest_name.len - ".jsonl".len], req, diagnostic);
    return std.fmt.allocPrint(alloc, "imported session: {s}\n", .{req.destination});
}

const fixture =
    \\{"version":1,"at_ms":1,"data":{"prompt":{"text":"keep this"}}}
    \\{"version":1,"at_ms":2,"data":{"text":{"text":"kept"}}}
    \\{"version":1,"at_ms":3,"data":{"stop":{"reason":"done"}}}
    \\
;

test "session-undo: explicit import parses its entire grammar" {
    const req = try parse(&.{ "import", "--from", "pz-v1", "old.jsonl", "new.jsonl" });
    try std.testing.expectEqualStrings("old.jsonl", req.source);
    try std.testing.expectEqualStrings("new.jsonl", req.destination);
    try std.testing.expectError(error.InvalidSessionCommand, parse(&.{ "import", "--from", "guess", "old.jsonl", "new.jsonl" }));
    try std.testing.expectError(error.InvalidSessionCommand, parse(&.{ "import", "--from", "pz-v1", "old.jsonl", "new.jsonl", "extra" }));
}

test "session-undo: explicit import writes canonical Pi without changing source" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "old.jsonl", .data = fixture });
    try importV1(alloc, tmp.dir, "old.jsonl", tmp.dir, "converted");
    var doc = try pi.readSessionFile(alloc, tmp.dir, "converted.jsonl");
    defer doc.deinit();
    try std.testing.expectEqual(@as(u32, 3), doc.header.version);
    try std.testing.expectEqualStrings("converted", doc.header.id);
    try std.testing.expect(pi.hasAssistant(&doc));
    const original = try readTest(alloc, tmp.dir, "old.jsonl");
    defer alloc.free(original);
    try std.testing.expectEqualStrings(fixture, original);
    try std.testing.expectError(error.PathAlreadyExists, importV1(alloc, tmp.dir, "old.jsonl", tmp.dir, "converted"));
}

test "session-undo: malformed or torn import never publishes a destination" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const bad = [_][]const u8{ fixture[0 .. fixture.len - 1], fixture ++ "oops\n" };
    for (bad) |raw| {
        try tmp.dir.writeFile(iog.get(), .{ .sub_path = "bad.jsonl", .data = raw });
        try std.testing.expectError(error.InvalidLegacySession, importV1(alloc, tmp.dir, "bad.jsonl", tmp.dir, "absent"));
        try std.testing.expectError(error.FileNotFound, tmp.dir.openFile(iog.get(), "absent.jsonl", .{}));
        const unchanged = try readTest(alloc, tmp.dir, "bad.jsonl");
        defer alloc.free(unchanged);
        try std.testing.expectEqualStrings(raw, unchanged);
    }
}

test "session-undo: import diagnostics name the source and physical error line" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const source = try std.fs.path.join(alloc, &.{ root, "bad.jsonl" });
    defer alloc.free(source);
    const destination = try std.fs.path.join(alloc, &.{ root, "absent.jsonl" });
    defer alloc.free(destination);
    const cases = [_]struct { raw: []const u8, line: usize, cause: anyerror }{
        .{ .raw = fixture ++ "\n \t\r\noops\n", .line = 6, .cause = error.SyntaxError },
        .{ .raw = fixture[0 .. fixture.len - 1], .line = 3, .cause = error.TornSessionLine },
        .{ .raw = "\n{\"version\":2,\"at_ms\":1,\"data\":{\"prompt\":{\"text\":\"unsupported\"}}}\n", .line = 2, .cause = error.UnsupportedVersion },
        .{ .raw = "", .line = 1, .cause = error.EmptySessionFile },
    };
    for (cases) |case| {
        try tmp.dir.writeFile(iog.get(), .{ .sub_path = "bad.jsonl", .data = case.raw });
        var diagnostic: Diagnostic = .{};
        try std.testing.expectError(error.InvalidLegacySession, runDiagnostic(alloc, &.{ "import", "--from", "pz-v1", source, destination }, &diagnostic));
        try std.testing.expectEqualStrings(source, diagnostic.path.?);
        try std.testing.expectEqual(case.line, diagnostic.line);
        try std.testing.expectEqual(case.cause, diagnostic.cause.?);
        const text = try diagnostic.formatAlloc(alloc, error.InvalidLegacySession);
        defer alloc.free(text);
        const location = try std.fmt.allocPrint(alloc, "{s}:{d}: {s}", .{ source, case.line, @errorName(case.cause) });
        defer alloc.free(location);
        try std.testing.expect(std.mem.indexOf(u8, text, location) != null);
        try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(iog.get(), "absent.jsonl", .{}));
        const unchanged = try readTest(alloc, tmp.dir, "bad.jsonl");
        defer alloc.free(unchanged);
        try std.testing.expectEqualStrings(case.raw, unchanged);
    }
}

test "session-undo: oversized imports report the physical source line" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "large.jsonl", .data = "ok\n12345\n" });
    const cases = [_]struct { limits: Limits, cause: anyerror }{
        .{ .limits = .{ .bytes = 7, .line_bytes = 32 }, .cause = error.SessionTooLarge },
        .{ .limits = .{ .bytes = 32, .line_bytes = 4 }, .cause = error.SessionLineTooLong },
    };
    for (cases) |case| {
        const file = try tmp.dir.openFile(iog.get(), "large.jsonl", .{});
        defer file.close(iog.get());
        var diagnostic: Diagnostic = .{ .path = "large.jsonl" };
        try std.testing.expectError(error.InvalidLegacySession, readLegacy(alloc, file, case.limits, &diagnostic));
        try std.testing.expectEqualStrings("large.jsonl", diagnostic.path.?);
        try std.testing.expectEqual(@as(usize, 2), diagnostic.line);
        try std.testing.expectEqual(case.cause, diagnostic.cause.?);
    }
}

test "session-undo: publication diagnostics name the destination and preserve both files" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "old.jsonl", .data = fixture });
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "kept.jsonl", .data = "keep destination" });
    const root = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const source = try std.fs.path.join(alloc, &.{ root, "old.jsonl" });
    defer alloc.free(source);
    const destination = try std.fs.path.join(alloc, &.{ root, "kept.jsonl" });
    defer alloc.free(destination);
    var diagnostic: Diagnostic = .{};
    try std.testing.expectError(error.PathAlreadyExists, runDiagnostic(alloc, &.{ "import", "--from", "pz-v1", source, destination }, &diagnostic));
    try std.testing.expectEqualStrings(destination, diagnostic.path.?);
    try std.testing.expectEqual(@as(usize, 0), diagnostic.line);
    const text = try diagnostic.formatAlloc(alloc, error.PathAlreadyExists);
    defer alloc.free(text);
    const location = try std.fmt.allocPrint(alloc, "{s}: PathAlreadyExists", .{destination});
    defer alloc.free(location);
    try std.testing.expect(std.mem.indexOf(u8, text, location) != null);
    const unchanged_source = try readTest(alloc, tmp.dir, "old.jsonl");
    defer alloc.free(unchanged_source);
    try std.testing.expectEqualStrings(fixture, unchanged_source);
    const unchanged_destination = try readTest(alloc, tmp.dir, "kept.jsonl");
    defer alloc.free(unchanged_destination);
    try std.testing.expectEqualStrings("keep destination", unchanged_destination);

    diagnostic = .{};
    try std.testing.expectError(error.PathAlreadyExists, runDiagnostic(alloc, &.{ "import", "--from", "pz-v1", source, source }, &diagnostic));
    try std.testing.expectEqualStrings(source, diagnostic.path.?);
    try std.testing.expectEqual(@as(usize, 0), diagnostic.line);
    const unchanged_self = try readTest(alloc, tmp.dir, "old.jsonl");
    defer alloc.free(unchanged_self);
    try std.testing.expectEqualStrings(fixture, unchanged_self);
}

fn readTest(alloc: std.mem.Allocator, dir: std.Io.Dir, name: []const u8) ![]u8 {
    const f = try dir.openFile(iog.get(), name, .{});
    defer f.close(iog.get());
    return iog.readFileAllocHandle(alloc, f, 1024 * 1024);
}
