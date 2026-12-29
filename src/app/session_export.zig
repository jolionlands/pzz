//! `--export <session file> [output.html]`: render a session as HTML.
//!
//! The renderer lives in `core/session/export_html.zig`; this module reads
//! the session file, turns its events into the messages the renderer takes,
//! and writes the result out.
const std = @import("std");
const builtin = @import("builtin");
const iog = @import("iog");
const secure = @import("../core/fs_secure.zig");
const session_snapshot = @import("session_snapshot.zig");
const pi = @import("../core/session/pi_format.zig");
const interop = @import("../core/session/pi_interop.zig");
const export_html = @import("../core/session/export_html.zig");

/// The errors the export raises.
pub const Error = error{
    /// The session file cannot be read.
    SessionUnreadable,
    /// The session file is not a session: a line is not a session event.
    InvalidSessionFile,
    /// The HTML file cannot be written.
    OutputUnwritable,
    OutOfMemory,
};

/// The maximum size of a session file that is exported.
pub const max_session_bytes: usize = 64 * 1024 * 1024;

/// What to export, and where to put it.
pub const Request = struct {
    /// The session file to read.
    session_path: []const u8,
    /// The HTML file to write. Null means "next to the session file", with
    /// the `.jsonl` extension replaced by `.html`.
    out_path: ?[]const u8 = null,
};

/// A parser location and cause retained across the public export error mapping.
pub const Diagnostic = struct {
    line: usize = 0,
    cause: ?anyerror = null,

    pub fn formatAlloc(self: Diagnostic, alloc: std.mem.Allocator, req: Request, err: anyerror) ![]u8 {
        const cause = self.cause orelse err;
        if (err == error.OutputUnwritable) {
            const output = try resolveOutPath(alloc, req);
            defer alloc.free(output);
            return std.fmt.allocPrint(alloc, "error: export session: {s}: {s}\n", .{ output, @errorName(cause) });
        }
        if (self.line > 0) return std.fmt.allocPrint(alloc, "error: export session: {s}:{d}: {s}\n", .{ req.session_path, self.line, @errorName(cause) });
        return std.fmt.allocPrint(alloc, "error: export session: {s}: {s}\n", .{ req.session_path, @errorName(cause) });
    }
};

/// Export the session and return the path that was written.
///
/// The returned path is owned by the caller.
pub fn exportSession(alloc: std.mem.Allocator, req: Request) Error![]u8 {
    var diagnostic: Diagnostic = .{};
    return exportSessionDiagnostic(alloc, req, &diagnostic);
}

pub fn exportSessionDiagnostic(alloc: std.mem.Allocator, req: Request, diagnostic: *Diagnostic) Error![]u8 {
    diagnostic.* = .{};
    const raw = session_snapshot.readPath(alloc, req.session_path, max_session_bytes) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            diagnostic.cause = err;
            if (err == error.AccessDenied) {
                const path = try resolveOutPath(alloc, req);
                defer alloc.free(path);
                const aliased = hardlinkAlias(req.session_path, path) catch return error.SessionUnreadable;
                if (aliased) return error.OutputUnwritable;
            }
            return error.SessionUnreadable;
        },
    };
    defer alloc.free(raw);

    const messages = try messagesFromSession(alloc, raw, diagnostic);
    defer {
        for (messages) |m| {
            if (m.text.len > 0) alloc.free(m.text);
            if (m.tool_name) |name| alloc.free(name);
        }
        alloc.free(messages);
    }

    const html = try export_html.renderAlloc(alloc, messages);
    defer alloc.free(html);

    const out_path = try resolveOutPath(alloc, req);
    // The path belongs to the caller, so it may only be freed on the error
    // path here.
    errdefer alloc.free(out_path);

    writeFile(alloc, req.session_path, out_path, html) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            diagnostic.cause = err;
            return error.OutputUnwritable;
        },
    };
    return out_path;
}

/// The path the HTML is written to.
fn resolveOutPath(alloc: std.mem.Allocator, req: Request) ![]u8 {
    if (req.out_path) |p| return try alloc.dupe(u8, p);
    if (std.mem.endsWith(u8, req.session_path, ".jsonl")) {
        return try std.fmt.allocPrint(alloc, "{s}.html", .{req.session_path[0 .. req.session_path.len - ".jsonl".len]});
    }
    return try std.fmt.allocPrint(alloc, "{s}.html", .{req.session_path});
}

/// Turn the lines of a session file into the messages the renderer takes.
fn messagesFromSession(alloc: std.mem.Allocator, raw: []u8, diagnostic: *Diagnostic) Error![]export_html.Message {
    var messages: std.ArrayListUnmanaged(export_html.Message) = .empty;
    errdefer {
        for (messages.items) |m| {
            if (m.text.len > 0) alloc.free(m.text);
            if (m.tool_name) |name| alloc.free(name);
        }
        messages.deinit(alloc);
    }

    var parsed: pi.Diagnostic = .{};
    var doc = pi.parseSessionWithDiagnostic(alloc, raw, &parsed) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            diagnostic.line = if (parsed.line > 0) parsed.line else 1;
            diagnostic.cause = err;
            return error.InvalidSessionFile;
        },
    };
    defer doc.deinit();
    var projected: pi.Diagnostic = .{};
    const events = interop.importEventsDiagnostic(alloc, &doc, &projected) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            diagnostic.line = projected.line;
            diagnostic.cause = err;
            return error.InvalidSessionFile;
        },
    };
    defer {
        for (events) |event| event.free(alloc);
        alloc.free(events);
    }
    for (events) |event| {
        const text = switch (event.data) {
            .prompt => |t| t.text,
            .text => |t| t.text,
            .err => |t| t.text,
            .tool_call => |tc| tc.args,
            .tool_result => |tr| tr.output,
            else => continue,
        };
        const role: export_html.Role = switch (event.data) {
            .prompt => .user,
            .tool_call, .tool_result => .tool,
            else => .assistant,
        };
        const tool_name: ?[]const u8 = switch (event.data) {
            .tool_call => |tc| tc.name,
            else => null,
        };

        const owned = try alloc.dupe(u8, text);
        errdefer alloc.free(owned);
        const owned_name = if (tool_name) |name| try alloc.dupe(u8, name) else null;
        errdefer if (owned_name) |name| alloc.free(name);
        try messages.append(alloc, .{ .role = role, .text = owned, .tool_name = owned_name });
    }

    return try messages.toOwnedSlice(alloc);
}

/// A hardlinked output prevents even the confined input open. Attribute the
/// refusal to the output only when the two names identify the same file.
/// This is diagnostic only. No path is allowed to proceed on a failed open.
fn hardlinkAlias(source: []const u8, path: []const u8) !bool {
    const src = try iog.cwd().statFile(iog.get(), source, .{ .follow_symlinks = false });
    if (src.kind != .file or src.nlink < 2) return false;
    const dst = try iog.cwd().statFile(iog.get(), path, .{ .follow_symlinks = false });
    return dst.kind == .file and dst.nlink == src.nlink and dst.inode == src.inode;
}

/// Atomically publish HTML after checking both names the writer can replace.
fn writeFile(alloc: std.mem.Allocator, source: []const u8, path: []const u8, data: []const u8) !void {
    const real_source = try iog.realpathAlloc(alloc, iog.cwd(), source);
    defer alloc.free(real_source);
    var dir = try iog.cwd().openDir(iog.get(), std.fs.path.dirname(path) orelse ".", .{});
    defer dir.close(iog.get());
    const name = std.fs.path.basename(path);
    try @import("../core/session/export.zig").rejectSourceAlias(alloc, real_source, dir, name);
    try secure.atomicWriteAt(dir, name, data);
}


test "session depth: HTML export preserves argument text and diagnoses deep disk JSON" {
    const alloc = std.testing.allocator;
    const fixture = @import("../core/session/depth_fixture.zig");
    const document = @import("../core/session/document.zig");
    for (fixture.levels) |levels| {
        const args = try fixture.nested(alloc, levels);
        defer alloc.free(args);
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var doc = try document.init(alloc, "s");
        defer doc.deinit();
        try document.appendEvents(&doc, &.{.{ .data = .{ .tool_call = .{ .id = "tc", .name = "bash", .args = args } } }});
        try document.save(alloc, tmp.dir, "s", &doc);
        const root = try iog.realpathAlloc(alloc, tmp.dir, ".");
        defer alloc.free(root);
        const source = try std.fs.path.join(alloc, &.{ root, "s.jsonl" });
        defer alloc.free(source);
        const output = try std.fs.path.join(alloc, &.{ root, "out.html" });
        defer alloc.free(output);
        const req = Request{ .session_path = source, .out_path = output };
        const rendered = try exportSession(alloc, req);
        defer alloc.free(rendered);
        const html = try tmp.dir.readFileAlloc(iog.get(), "out.html", alloc, .limited(8 * 1024 * 1024));
        defer alloc.free(html);
        // Match the complete payload, not just a document-length lower bound.
        const escaped = try std.mem.replaceOwned(u8, alloc, args, "\"", "&quot;");
        defer alloc.free(escaped);
        try std.testing.expect(std.mem.indexOf(u8, html, escaped) != null);
        const raw = try fixture.disk(alloc, args);
        defer alloc.free(raw);
        try tmp.dir.writeFile(iog.get(), .{ .sub_path = "s.jsonl", .data = raw });
        var diagnostic: Diagnostic = .{};
        try std.testing.expectError(error.InvalidSessionFile, exportSessionDiagnostic(alloc, req, &diagnostic));
        try std.testing.expectEqual(error.SessionJsonDepthExceeded, diagnostic.cause.?);
        try std.testing.expectEqual(@as(usize, 2), diagnostic.line);
        const after = try tmp.dir.readFileAlloc(iog.get(), "out.html", alloc, .limited(8 * 1024 * 1024));
        defer alloc.free(after);
        try std.testing.expect(std.mem.eql(u8, html, after));
    }
}

test "IO-29 standalone HTML export reports a pending source as busy" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try iog.writeFile(tmp.dir, "s.jsonl", "torn");
    const source = try iog.realpathAlloc(a, tmp.dir, "s.jsonl");
    defer a.free(source);
    var diagnostic: Diagnostic = .{};
    {
        const writer = try tmp.dir.openFile(iog.get(), "s.jsonl", .{ .mode = .read_write });
        defer writer.close(iog.get());
        try writer.lock(iog.get(), .exclusive);
        try std.testing.expectError(error.SessionUnreadable, exportSessionDiagnostic(a, .{ .session_path = source }, &diagnostic));
        try std.testing.expectEqual(error.SessionBusy, diagnostic.cause.?);
    }
    try iog.writeFile(tmp.dir, "s.jsonl.lock", "pending");
    try std.testing.expectError(error.SessionUnreadable, exportSessionDiagnostic(a, .{ .session_path = source }, &diagnostic));
    try std.testing.expectEqual(error.SessionBusy, diagnostic.cause.?);
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(iog.get(), "s.html", .{}));
}

test "export renders a session file to html" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(iog.get(), .{
        .sub_path = "s1.jsonl",
        .data =
        \\{"type":"session","version":3,"id":"s1","timestamp":"2026-10-20T00:00:00.000Z","cwd":"C:/tmp"}
        \\{"type":"message","id":"u1","parentId":null,"timestamp":"2026-10-20T00:00:00.000Z","message":{"role":"user","content":"hello","timestamp":1}}
        \\{"type":"message","id":"a1","parentId":"u1","timestamp":"2026-10-20T00:00:00.000Z","message":{"role":"assistant","content":[{"type":"text","text":"world"}],"timestamp":2,"stopReason":"stop"}}
        \\
        ,
    });

    const base = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(base);
    const session_path = try std.fmt.allocPrint(alloc, "{s}{c}s1.jsonl", .{ base, std.fs.path.sep });
    defer alloc.free(session_path);

    const out = try exportSession(alloc, .{ .session_path = session_path });
    defer alloc.free(out);
    const expected = try std.fmt.allocPrint(alloc, "{s}{c}s1.html", .{ base, std.fs.path.sep });
    defer alloc.free(expected);
    try std.testing.expectEqualStrings(expected, out);

    const html = try tmp.dir.readFileAlloc(iog.get(), "s1.html", alloc, .limited(64 * 1024));
    defer alloc.free(html);
    try std.testing.expect(std.mem.indexOf(u8, html, "hello") != null);
    try std.testing.expect(std.mem.indexOf(u8, html, "world") != null);

    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "s1.html", .data = "previous export" });
    const replaced = try exportSession(alloc, .{ .session_path = session_path });
    defer alloc.free(replaced);
    const replacement = try tmp.dir.readFileAlloc(iog.get(), "s1.html", alloc, .limited(64 * 1024));
    defer alloc.free(replacement);
    try std.testing.expectEqualStrings(html, replacement);
}

test "session-undo: HTML export diagnostics retain source lines without changing files" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(base);
    const source = try std.fs.path.join(alloc, &.{ base, "bad.jsonl" });
    defer alloc.free(source);
    const output = try std.fs.path.join(alloc, &.{ base, "absent.html" });
    defer alloc.free(output);
    const header = "{\"type\":\"session\",\"version\":3,\"id\":\"s\",\"timestamp\":\"t\",\"cwd\":\"/\"}\n";
    const cases = [_]struct { raw: []const u8, line: usize, cause: anyerror }{
        .{ .raw = header ++ "\n \t\r\nbroken\n", .line = 4, .cause = error.MalformedSessionLine },
        .{ .raw = "\n{\"type\":\"session\",\"version\":4,\"id\":\"s\",\"timestamp\":\"t\",\"cwd\":\"/\"}\n", .line = 2, .cause = error.UnsupportedVersion },
        .{ .raw = header ++ "\n{\"type\":\"message\"", .line = 3, .cause = error.TornSessionLine },
        .{ .raw = header ++ "{\"type\":\"message\",\"id\":\"u\",\"parentId\":null,\"message\":{\"role\":\"user\",\"content\":[{\"type\":\"image\",\"mimeType\":\"image/png\"}]}}\n", .line = 2, .cause = error.MalformedImage },
        .{ .raw = header ++ "\n{\"type\":\"custom\",\"id\":\"c\",\"parentId\":null,\"customType\":\"pz.events\",\"data\":{\"version\":1,\"entryIds\":[],\"events\":{}}}\n", .line = 3, .cause = error.MalformedSessionMetadata },
        .{ .raw = header ++ "{\"type\":\"custom\",\"id\":\"c\",\"parentId\":null,\"customType\":\"pz.events\",\"data\":{\"version\":2,\"entryIds\":[],\"events\":[]}}\n", .line = 2, .cause = error.UnsupportedSessionMetadata },
    };
    for (cases) |case| {
        try tmp.dir.writeFile(iog.get(), .{ .sub_path = "bad.jsonl", .data = case.raw });
        var before: [32]u8 = undefined;
        std.crypto.hash.Blake3.hash(case.raw, &before, .{});
        var diagnostic: Diagnostic = .{};
        const req = Request{ .session_path = source, .out_path = output };
        try std.testing.expectError(error.InvalidSessionFile, exportSessionDiagnostic(alloc, req, &diagnostic));
        try std.testing.expectEqual(case.line, diagnostic.line);
        try std.testing.expectEqual(case.cause, diagnostic.cause.?);
        const text = try diagnostic.formatAlloc(alloc, req, error.InvalidSessionFile);
        defer alloc.free(text);
        const expected = try std.fmt.allocPrint(alloc, "error: export session: {s}:{d}: {s}\n", .{ source, case.line, @errorName(case.cause) });
        defer alloc.free(expected);
        try std.testing.expectEqualStrings(expected, text);
        try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(iog.get(), "absent.html", .{}));
        const unchanged = try tmp.dir.readFileAlloc(iog.get(), "bad.jsonl", alloc, .limited(4096));
        defer alloc.free(unchanged);
        var after: [32]u8 = undefined;
        std.crypto.hash.Blake3.hash(unchanged, &after, .{});
        try std.testing.expectEqualSlices(u8, &before, &after);
    }
}

test "session-undo: HTML export diagnostic formatting names output failures" {
    const alloc = std.testing.allocator;
    const diagnostic: Diagnostic = .{};
    const text = try diagnostic.formatAlloc(alloc, .{ .session_path = "source.jsonl" }, error.OutputUnwritable);
    defer alloc.free(text);
    try std.testing.expectEqualStrings("error: export session: source.html: OutputUnwritable\n", text);
}

test "session-undo: HTML export refuses source and hardlink output aliases" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const raw = "{\"type\":\"session\",\"version\":3,\"id\":\"s\",\"timestamp\":\"t\",\"cwd\":\"/\"}\n" ++
        "{\"type\":\"message\",\"id\":\"a\",\"parentId\":null,\"message\":{\"role\":\"assistant\",\"content\":[{\"type\":\"text\",\"text\":\"kept\"}]}}\n";
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "source.jsonl", .data = raw });
    const base = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(base);
    const source = try std.fs.path.join(alloc, &.{ base, "source.jsonl" });
    defer alloc.free(source);
    const alias = try std.fmt.allocPrint(alloc, "{s}{c}.{c}source.jsonl", .{ base, std.fs.path.sep, std.fs.path.sep });
    defer alloc.free(alias);
    for ([_][]const u8{ source, alias }) |output| {
        var diagnostic: Diagnostic = .{};
        try std.testing.expectError(error.OutputUnwritable, exportSessionDiagnostic(alloc, .{ .session_path = source, .out_path = output }, &diagnostic));
        try std.testing.expectEqual(error.OutputAliasesSource, diagnostic.cause.?);
        const unchanged = try tmp.dir.readFileAlloc(iog.get(), "source.jsonl", alloc, .limited(4096));
        defer alloc.free(unchanged);
        try std.testing.expectEqualStrings(raw, unchanged);
    }
    if (builtin.os.tag == .windows) {
        try @import("../core/tools/path_guard_win.zig").makeHardLink(alloc, tmp.dir, "source.jsonl", "source.html");
    } else {
        try tmp.dir.hardLink("source.jsonl", tmp.dir, "source.html", iog.get(), .{});
    }
    const hardlink = try std.fs.path.join(alloc, &.{ base, "source.html" });
    defer alloc.free(hardlink);
    var diagnostic: Diagnostic = .{};
    try std.testing.expectError(error.OutputUnwritable, exportSessionDiagnostic(alloc, .{ .session_path = source, .out_path = hardlink }, &diagnostic));
    try std.testing.expectEqual(error.AccessDenied, diagnostic.cause.?);
    try std.testing.expectError(error.OutputUnwritable, exportSessionDiagnostic(alloc, .{ .session_path = source }, &diagnostic));
    try std.testing.expectEqual(error.AccessDenied, diagnostic.cause.?);
    const other = try std.fs.path.join(alloc, &.{ base, "other.html" });
    defer alloc.free(other);
    try std.testing.expectError(error.SessionUnreadable, exportSessionDiagnostic(alloc, .{ .session_path = source, .out_path = other }, &diagnostic));
    try std.testing.expectEqual(error.AccessDenied, diagnostic.cause.?);
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(iog.get(), "other.html", .{}));
    for ([_][]const u8{ "source.jsonl", "source.html" }) |name| {
        const unchanged = try tmp.dir.readFileAlloc(iog.get(), name, alloc, .limited(4096));
        defer alloc.free(unchanged);
        try std.testing.expectEqualStrings(raw, unchanged);
    }
}

test "session-undo: HTML export preserves a source with the old temporary filename" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const raw = "{\"type\":\"session\",\"version\":3,\"id\":\"s\",\"timestamp\":\"t\",\"cwd\":\"/\"}\n";
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = ".out.html.tmp", .data = raw });
    const base = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(base);
    const source = try std.fs.path.join(alloc, &.{ base, ".out.html.tmp" });
    defer alloc.free(source);
    const output = try std.fs.path.join(alloc, &.{ base, "out.html" });
    defer alloc.free(output);
    var diagnostic: Diagnostic = .{};
    const written = try exportSessionDiagnostic(alloc, .{ .session_path = source, .out_path = output }, &diagnostic);
    defer alloc.free(written);
    try std.testing.expectEqualStrings(output, written);
    const unchanged = try tmp.dir.readFileAlloc(iog.get(), ".out.html.tmp", alloc, .limited(4096));
    defer alloc.free(unchanged);
    try std.testing.expectEqualStrings(raw, unchanged);
    const exported = try tmp.dir.readFileAlloc(iog.get(), "out.html", alloc, .limited(64 * 1024));
    defer alloc.free(exported);
    try std.testing.expect(std.mem.indexOf(u8, exported, "<html") != null);
}
