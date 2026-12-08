//! Native LSP stdio client for the subagent watchdog pre-pass.
//!
//! Spawns a matching language server on PATH (e.g. `zls`, `rust-analyzer`,
//! `basedpyright-langserver`, `pyright-langserver`,
//! `typescript-language-server`, `gopls`, `clangd`), runs a bounded
//! `initialize` -> `didOpen` -> pull/push diagnostics exchange within
//! `timeout_ms`, and cleanly terminates the server.
//!
//! When no language server is available for the changed files (or spawning /
//! handshaking fails), returns `null` so `subagent_watchdog.zig` falls back
//! to its zero-dependency built-in Zig AST / JSON diagnostic pass.
const std = @import("std");
const builtin = @import("builtin");
const iog = @import("iog");
const event_loop = @import("../core/event_loop.zig");
const watchdog = @import("subagent_watchdog.zig");

const Allocator = std.mem.Allocator;
const Json = std.json.Value;

const max_file_bytes: usize = 4 * 1024 * 1024;
const max_frame_bytes: usize = 4 * 1024 * 1024;
const max_files_per_pass: usize = 16;
const max_diag_lines: usize = 20;
const poll_slice_ms: i64 = 50;

pub const ServerSpec = struct {
    name: []const u8,
    argv: []const []const u8,
    language_id: []const u8,
};

const OpenedFile = struct {
    rel: []const u8,
    uri: []const u8,
    language_id: []const u8,
    text: []const u8,
    pull_id: i64 = 0,
    pull_done: bool = false,
    got_publish: bool = false,
};

pub const CollectedDiag = struct {
    rel: []const u8,
    line: u64,
    col: u64,
    severity: []const u8,
    message: []const u8,
};

/// Maps a file path's extension to candidate LSP server specs (in priority order).
pub fn candidateSpecsForPath(path: []const u8) []const ServerSpec {
    if (std.ascii.endsWithIgnoreCase(path, ".zig")) {
        return &.{.{ .name = "zls", .argv = &.{"zls"}, .language_id = "zig" }};
    }
    if (std.ascii.endsWithIgnoreCase(path, ".rs")) {
        return &.{.{ .name = "rust-analyzer", .argv = &.{"rust-analyzer"}, .language_id = "rust" }};
    }
    if (std.ascii.endsWithIgnoreCase(path, ".py")) {
        return &.{
            .{ .name = "basedpyright-langserver", .argv = &.{ "basedpyright-langserver", "--stdio" }, .language_id = "python" },
            .{ .name = "pyright-langserver", .argv = &.{ "pyright-langserver", "--stdio" }, .language_id = "python" },
        };
    }
    if (std.ascii.endsWithIgnoreCase(path, ".tsx")) {
        return &.{.{ .name = "typescript-language-server", .argv = &.{ "typescript-language-server", "--stdio" }, .language_id = "typescriptreact" }};
    }
    if (std.ascii.endsWithIgnoreCase(path, ".ts")) {
        return &.{.{ .name = "typescript-language-server", .argv = &.{ "typescript-language-server", "--stdio" }, .language_id = "typescript" }};
    }
    if (std.ascii.endsWithIgnoreCase(path, ".jsx")) {
        return &.{.{ .name = "typescript-language-server", .argv = &.{ "typescript-language-server", "--stdio" }, .language_id = "javascriptreact" }};
    }
    if (std.ascii.endsWithIgnoreCase(path, ".js")) {
        return &.{.{ .name = "typescript-language-server", .argv = &.{ "typescript-language-server", "--stdio" }, .language_id = "javascript" }};
    }
    if (std.ascii.endsWithIgnoreCase(path, ".go")) {
        return &.{.{ .name = "gopls", .argv = &.{"gopls"}, .language_id = "go" }};
    }
    if (std.ascii.endsWithIgnoreCase(path, ".c") or std.ascii.endsWithIgnoreCase(path, ".h")) {
        return &.{.{ .name = "clangd", .argv = &.{"clangd"}, .language_id = "c" }};
    }
    if (std.ascii.endsWithIgnoreCase(path, ".cc") or
        std.ascii.endsWithIgnoreCase(path, ".cpp") or
        std.ascii.endsWithIgnoreCase(path, ".cxx") or
        std.ascii.endsWithIgnoreCase(path, ".hpp"))
    {
        return &.{.{ .name = "clangd", .argv = &.{"clangd"}, .language_id = "cpp" }};
    }
    return &.{};
}

/// Converts an absolute POSIX or Windows path into a RFC 8089 `file://` URI.
pub fn pathToFileUri(a: Allocator, abs_path: []const u8) Allocator.Error![]u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(a);
    try out.appendSlice(a, "file://");
    const has_drive = abs_path.len >= 2 and std.ascii.isAlphabetic(abs_path[0]) and abs_path[1] == ':';
    if (has_drive or (abs_path.len > 0 and abs_path[0] != '/')) {
        try out.append(a, '/');
    }
    for (abs_path) |ch| {
        const c: u8 = if (ch == '\\') '/' else ch;
        const safe = std.ascii.isAlphanumeric(c) or
            c == '/' or c == '-' or c == '_' or c == '.' or c == '~' or c == ':';
        if (safe) {
            try out.append(a, c);
        } else {
            try out.print(a, "%{X:0>2}", .{c});
        }
    }
    return out.toOwnedSlice(a);
}

/// Attempts to extract one complete LSP `Content-Length` framed JSON payload
/// from `buf`. On success returns the slice pointing into `buf` along with the
/// total number of bytes to consume (`consumed`), or `null` if more bytes are
/// needed. Returns `error.FrameTooLarge` if `Content-Length` exceeds
/// `max_frame_bytes` or `error.MalformedHeader` if headers lack a valid length.
pub const ExtractedFrame = struct {
    payload: []const u8,
    consumed: usize,
};

pub fn tryExtractFrame(buf: []const u8) error{ MalformedHeader, FrameTooLarge }!?ExtractedFrame {
    var header_end: usize = 0;
    var sep_len: usize = 0;
    if (std.mem.indexOf(u8, buf, "\r\n\r\n")) |idx| {
        header_end = idx;
        sep_len = 4;
    } else if (std.mem.indexOf(u8, buf, "\n\n")) |idx| {
        header_end = idx;
        sep_len = 2;
    } else {
        if (buf.len > 8192) return error.MalformedHeader;
        return null;
    }

    const header_block = buf[0..header_end];
    var content_len: ?usize = null;
    var lines = std.mem.splitScalar(u8, header_block, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, " \t\r");
        if (line.len == 0) continue;
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        const name = std.mem.trim(u8, line[0..colon], " \t");
        if (std.ascii.eqlIgnoreCase(name, "content-length")) {
            const val = std.mem.trim(u8, line[colon + 1 ..], " \t");
            content_len = std.fmt.parseInt(usize, val, 10) catch return error.MalformedHeader;
        }
    }

    const len = content_len orelse return error.MalformedHeader;
    if (len > max_frame_bytes) return error.FrameTooLarge;

    const body_start = header_end + sep_len;
    if (buf.len - body_start < len) return null;
    return .{
        .payload = buf[body_start .. body_start + len],
        .consumed = body_start + len,
    };
}

/// Parses an LSP `Diagnostic[]` JSON array and appends errors/warnings
/// (severity 1 = error, 2 = warning, or omitted = error) to `out`.
pub fn parseDiagnosticsFromArray(
    a: Allocator,
    rel: []const u8,
    arr: Json,
    out: *std.ArrayListUnmanaged(CollectedDiag),
) Allocator.Error!void {
    if (arr != .array) return;
    for (arr.array.items) |item| {
        if (item != .object) continue;
        const sev_num: i64 = if (item.object.get("severity")) |s| switch (s) {
            .integer => |n| n,
            else => 1,
        } else 1;
        // Keep errors (1) and warnings (2); skip information (3) and hints (4).
        const sev_label: []const u8 = switch (sev_num) {
            1 => "error",
            2 => "warning",
            else => continue,
        };
        const raw_msg = if (item.object.get("message")) |m| switch (m) {
            .string => |s| s,
            else => continue,
        } else continue;
        if (raw_msg.len == 0) continue;

        var line: u64 = 1;
        var col: u64 = 1;
        if (item.object.get("range")) |r| if (r == .object) {
            if (r.object.get("start")) |st| if (st == .object) {
                if (st.object.get("line")) |l| if (l == .integer and l.integer >= 0) {
                    line = @as(u64, @intCast(l.integer)) + 1;
                };
                if (st.object.get("character")) |c| if (c == .integer and c.integer >= 0) {
                    col = @as(u64, @intCast(c.integer)) + 1;
                };
            };
        };

        // Flatten newlines in diagnostic messages to keep one line per finding.
        var flat: std.ArrayListUnmanaged(u8) = .empty;
        defer flat.deinit(a);
        for (raw_msg) |ch| {
            if (ch == '\r') continue;
            if (ch == '\n') {
                if (flat.items.len > 0 and flat.items[flat.items.len - 1] != ' ') {
                    try flat.append(a, ' ');
                }
            } else {
                try flat.append(a, ch);
            }
        }
        const msg_trimmed = std.mem.trim(u8, flat.items, " \t");
        if (msg_trimmed.len == 0) continue;
        try out.append(a, .{
            .rel = rel,
            .line = line,
            .col = col,
            .severity = sev_label,
            .message = try a.dupe(u8, msg_trimmed),
        });
    }
}

/// Formats collected diagnostics into a bounded multi-line message.
pub fn formatDiagnostics(a: Allocator, diags: []const CollectedDiag) Allocator.Error!?[]u8 {
    if (diags.len == 0) return null;
    var buf: std.ArrayListUnmanaged(u8) = .empty;
    var shown: usize = 0;
    for (diags) |d| {
        if (shown >= max_diag_lines) break;
        if (buf.items.len != 0) try buf.append(a, '\n');
        try buf.print(a, "{s}:{d}:{d}: [{s}] {s}", .{ d.rel, d.line, d.col, d.severity, d.message });
        shown += 1;
    }
    if (diags.len > shown) {
        try buf.print(a, "\n... {d} more diagnostics", .{diags.len - shown});
    }
    return try buf.toOwnedSlice(a);
}

/// Attempts to collect semantic LSP diagnostics for `changed_paths` under `root`
/// using an installed language server on PATH, within `timeout_ms`.
/// Returns `null` when no matching server could be started or initialized so
/// the caller can fall back to `collectBuiltinDiagnostics`.
pub fn collect(
    a: Allocator,
    root: []const u8,
    changed_paths: []const []const u8,
    timeout_ms: u64,
) ?watchdog.LspSnapshot {
    // Pick the first changed path with a known language server spec.
    var chosen_spec: ?ServerSpec = null;
    for (changed_paths) |rel| {
        const specs = candidateSpecsForPath(rel);
        if (specs.len > 0) {
            chosen_spec = specs[0];
            break;
        }
    }
    const primary = chosen_spec orelse return null;

    // Try all candidate specs for that language (e.g. basedpyright -> pyright).
    var candidates: []const ServerSpec = &.{primary};
    for (changed_paths) |rel| {
        const specs = candidateSpecsForPath(rel);
        if (specs.len > 0 and std.mem.eql(u8, specs[0].name, primary.name)) {
            candidates = specs;
            break;
        }
    }

    const effective_timeout_ms: u64 = @max(@min(timeout_ms, 8_000), 500);
    for (candidates) |spec| {
        if (collectWithSpec(a, root, changed_paths, spec, effective_timeout_ms)) |snap| {
            return snap;
        }
    }
    return null;
}

fn collectWithSpec(
    a: Allocator,
    root: []const u8,
    changed_paths: []const []const u8,
    spec: ServerSpec,
    timeout_ms: u64,
) ?watchdog.LspSnapshot {
    // Gather readable files matching this server.
    var opened: std.ArrayListUnmanaged(OpenedFile) = .empty;
    for (changed_paths) |rel| {
        if (opened.items.len >= max_files_per_pass) break;
        const specs = candidateSpecsForPath(rel);
        var lang_id: ?[]const u8 = null;
        for (specs) |s| {
            if (std.mem.eql(u8, s.name, spec.name)) {
                lang_id = s.language_id;
                break;
            }
        }
        const lid = lang_id orelse continue;

        const full = if (std.fs.path.isAbsolute(rel))
            rel
        else
            std.fs.path.join(a, &.{ root, rel }) catch continue;
        const file = iog.openFileAbsolute(full, .{ .mode = .read_only }) catch continue;
        defer iog.close(file);
        const bytes = iog.readFileAllocHandle(a, file, max_file_bytes) catch continue;
        const uri = pathToFileUri(a, full) catch continue;
        opened.append(a, .{
            .rel = rel,
            .uri = uri,
            .language_id = lid,
            .text = bytes,
        }) catch continue;
    }
    if (opened.items.len == 0) return null;

    var session = Session.spawn(a, spec.argv, root) catch return null;
    defer session.close();

    const deadline = monoMs() + @as(i64, @intCast(timeout_ms));
    const root_uri = pathToFileUri(a, root) catch return null;

    // 1. Send `initialize` (id = 1).
    const init_payload = std.json.Stringify.valueAlloc(a, .{
        .jsonrpc = "2.0",
        .id = @as(i64, 1),
        .method = "initialize",
        .params = .{
            .processId = @as(?i64, null),
            .rootUri = root_uri,
            .capabilities = .{
                .textDocument = .{
                    .publishDiagnostics = .{},
                    .diagnostic = .{},
                },
            },
        },
    }, .{}) catch return null;
    session.sendFrame(init_payload) catch return null;

    // Wait for initialize response (id = 1).
    var supports_pull = false;
    var init_ok = false;
    while (monoMs() < deadline) {
        const frame = (session.nextFrame(deadline) catch return null) orelse break;
        var parsed = std.json.parseFromSlice(Json, a, frame, .{}) catch continue;
        defer parsed.deinit();
        if (parsed.value != .object) continue;
        const obj = parsed.value.object;

        if (isServerRequest(obj)) {
            session.replyNull(a, obj.get("id").?) catch {};
            continue;
        }
        if (obj.get("id")) |id_val| {
            if (id_val == .integer and id_val.integer == 1) {
                if (obj.get("result")) |res| {
                    if (res == .object) {
                        if (res.object.get("capabilities")) |caps| {
                            if (caps == .object) {
                                if (caps.object.get("diagnosticProvider")) |dp| {
                                    if (dp != .null and !(dp == .bool and !dp.bool)) {
                                        supports_pull = true;
                                    }
                                }
                            }
                        }
                    }
                    init_ok = true;
                }
                break;
            }
        }
    }
    if (!init_ok) return null;

    // 2. Send `initialized`.
    session.sendFrame("{\"jsonrpc\":\"2.0\",\"method\":\"initialized\",\"params\":{}}") catch return null;

    // 3. Open each changed file and (if supported) issue pull diagnostic requests.
    var next_id: i64 = 2;
    for (opened.items) |*of| {
        const did_open = std.json.Stringify.valueAlloc(a, .{
            .jsonrpc = "2.0",
            .method = "textDocument/didOpen",
            .params = .{
                .textDocument = .{
                    .uri = of.uri,
                    .languageId = of.language_id,
                    .version = @as(i64, 1),
                    .text = of.text,
                },
            },
        }, .{}) catch continue;
        session.sendFrame(did_open) catch break;

        if (supports_pull) {
            of.pull_id = next_id;
            next_id += 1;
            const pull_req = std.json.Stringify.valueAlloc(a, .{
                .jsonrpc = "2.0",
                .id = of.pull_id,
                .method = "textDocument/diagnostic",
                .params = .{
                    .textDocument = .{ .uri = of.uri },
                },
            }, .{}) catch continue;
            session.sendFrame(pull_req) catch break;
        }
    }

    // 4. Collect diagnostics until all files report or deadline expires.
    var diags: std.ArrayListUnmanaged(CollectedDiag) = .empty;
    while (monoMs() < deadline) {
        if (allDone(opened.items, supports_pull)) break;
        const frame = (session.nextFrame(deadline) catch break) orelse break;
        var parsed = std.json.parseFromSlice(Json, a, frame, .{}) catch continue;
        defer parsed.deinit();
        if (parsed.value != .object) continue;
        const obj = parsed.value.object;

        if (isServerRequest(obj)) {
            session.replyNull(a, obj.get("id").?) catch {};
            continue;
        }

        // Push diagnostics notification: `textDocument/publishDiagnostics`.
        if (obj.get("method")) |m| if (m == .string and std.mem.eql(u8, m.string, "textDocument/publishDiagnostics")) {
            if (obj.get("params")) |p| if (p == .object) {
                const uri = if (p.object.get("uri")) |u| (if (u == .string) u.string else "") else "";
                if (findOpenedByUri(opened.items, uri)) |of| {
                    of.got_publish = true;
                    if (p.object.get("diagnostics")) |arr| {
                        parseDiagnosticsFromArray(a, of.rel, arr, &diags) catch {};
                    }
                }
            };
            continue;
        };

        // Pull diagnostics response: matches `of.pull_id`.
        if (obj.get("id")) |id_val| if (id_val == .integer) {
            if (findOpenedByPullId(opened.items, id_val.integer)) |of| {
                of.pull_done = true;
                if (obj.get("result")) |res| if (res == .object) {
                    if (res.object.get("items")) |items| {
                        parseDiagnosticsFromArray(a, of.rel, items, &diags) catch {};
                    }
                };
            }
        };
    }

    // Best-effort graceful shutdown.
    session.sendFrame("{\"jsonrpc\":\"2.0\",\"id\":999999,\"method\":\"shutdown\",\"params\":null}") catch {};
    session.sendFrame("{\"jsonrpc\":\"2.0\",\"method\":\"exit\",\"params\":null}") catch {};

    const formatted = formatDiagnostics(a, diags.items) catch null;
    return .{
        .enabled = true,
        .status = "ready",
        .provider = spec.name,
        .diagnostic_count = diags.items.len,
        .fresh_count = diags.items.len,
        .message = formatted,
    };
}

fn isServerRequest(obj: std.json.ObjectMap) bool {
    return obj.get("id") != null and obj.get("method") != null;
}

fn findOpenedByUri(items: []OpenedFile, uri: []const u8) ?*OpenedFile {
    for (items) |*of| {
        if (std.ascii.eqlIgnoreCase(of.uri, uri)) return of;
    }
    return null;
}

fn findOpenedByPullId(items: []OpenedFile, id: i64) ?*OpenedFile {
    for (items) |*of| {
        if (of.pull_id == id) return of;
    }
    return null;
}

fn allDone(items: []const OpenedFile, supports_pull: bool) bool {
    for (items) |of| {
        if (supports_pull) {
            if (!of.pull_done and !of.got_publish) return false;
        } else {
            if (!of.got_publish) return false;
        }
    }
    return true;
}

const Session = struct {
    alloc: Allocator,
    child: ?std.process.Child = null,
    stdin: ?std.Io.File = null,
    stdout: ?std.Io.File = null,
    el: ?event_loop.EventLoop = null,
    buf: std.ArrayListUnmanaged(u8) = .empty,
    exited: bool = false,

    fn spawn(a: Allocator, argv: []const []const u8, cwd: []const u8) !Session {
        var self = Session{ .alloc = a };
        errdefer self.close();

        var spawn_opts: std.process.SpawnOptions = .{
            .argv = argv,
            .stdin = .pipe,
            .stdout = .pipe,
            .stderr = .ignore,
            .cwd = .{ .path = cwd },
        };
        if (builtin.os.tag != .windows and builtin.os.tag != .wasi) spawn_opts.pgid = 0;

        self.child = try std.process.spawn(iog.get(), spawn_opts);
        const child = &self.child.?;
        self.stdin = child.stdin;
        child.stdin = null;
        const stdout = child.stdout orelse return error.SpawnFailed;
        child.stdout = null;
        self.stdout = stdout;
        if (builtin.os.tag != .windows) try setNonblock(stdout.handle);
        self.el = try event_loop.EventLoop.init();
        try (&self.el.?).register(stdout.handle, .read);
        return self;
    }

    fn sendFrame(self: *Session, json_bytes: []const u8) !void {
        const stdin = self.stdin orelse return error.ServerExited;
        var hdr_buf: [64]u8 = undefined;
        const hdr = std.fmt.bufPrint(&hdr_buf, "Content-Length: {d}\r\n\r\n", .{json_bytes.len}) catch return error.WriteFailed;
        iog.fileWriteAll(stdin, hdr) catch return error.WriteFailed;
        iog.fileWriteAll(stdin, json_bytes) catch return error.WriteFailed;
    }

    fn replyNull(self: *Session, a: Allocator, id_val: Json) !void {
        const msg = try std.json.Stringify.valueAlloc(a, .{
            .jsonrpc = "2.0",
            .id = id_val,
            .result = @as(?i64, null),
        }, .{});
        try self.sendFrame(msg);
    }

    fn nextFrame(self: *Session, deadline_ms: i64) !?[]u8 {
        while (true) {
            if (try tryExtractFrame(self.buf.items)) |frame| {
                const copy = try self.alloc.dupe(u8, frame.payload);
                const rest = self.buf.items.len - frame.consumed;
                std.mem.copyForwards(u8, self.buf.items[0..rest], self.buf.items[frame.consumed..]);
                self.buf.shrinkRetainingCapacity(rest);
                return copy;
            }
            if (self.exited) return null;
            const now = monoMs();
            if (now >= deadline_ms) return null;
            const slice = @min(deadline_ms - now, poll_slice_ms);
            var ev_buf: [event_loop.max_events]event_loop.Event = undefined;
            const events = try (&self.el.?).wait(@intCast(slice), &ev_buf);
            for (events) |ev| {
                if (ev.fd == self.stdout.?.handle and ev.readable) {
                    var scratch: [4096]u8 = undefined;
                    const n = (&self.el.?).bridgeRead(self.stdout.?.handle, &scratch) catch |err| switch (err) {
                        error.WouldBlock => continue,
                        else => {
                            self.exited = true;
                            return null;
                        },
                    };
                    if (n == 0) {
                        self.exited = true;
                    } else {
                        try self.buf.appendSlice(self.alloc, scratch[0..n]);
                        if (self.buf.items.len > max_frame_bytes + 8192) return error.FrameTooLarge;
                    }
                }
            }
        }
    }

    fn close(self: *Session) void {
        if (self.stdin) |f| {
            f.close(iog.get());
            self.stdin = null;
        }
        if (self.el) |*el| {
            if (self.stdout) |f| el.unregister(f.handle) catch {};
            el.deinit();
            self.el = null;
        }
        if (self.stdout) |f| {
            f.close(iog.get());
            self.stdout = null;
        }
        if (self.child) |*child| {
            if (child.id) |id| {
                if (builtin.os.tag == .windows) {
                    _ = TerminateProcess(id, 1);
                    _ = WaitForSingleObject(id, 1_000);
                } else {
                    std.posix.kill(-id, std.posix.SIG.KILL) catch {};
                    var wstatus: i32 = 0;
                    _ = std.os.linux.waitpid(id, &wstatus, 0);
                }
            }
            self.child = null;
        }
        self.buf.deinit(self.alloc);
    }
};

fn setNonblock(fd: std.posix.fd_t) !void {
    if (builtin.os.tag == .windows) return;
    const flags_rc = std.posix.system.fcntl(fd, std.posix.F.GETFL, @as(c_int, 0));
    switch (std.posix.errno(flags_rc)) {
        .SUCCESS => {
            const flags: c_int = @intCast(flags_rc);
            const rc = std.posix.system.fcntl(fd, std.posix.F.SETFL, flags | @as(c_int, @bitCast(std.posix.O{ .NONBLOCK = true })));
            switch (std.posix.errno(rc)) {
                .SUCCESS => {},
                else => |err| return std.posix.unexpectedErrno(err),
            }
        },
        else => |err| return std.posix.unexpectedErrno(err),
    }
}

fn monoMs() i64 {
    const ns = std.Io.Clock.now(.awake, iog.get()).nanoseconds;
    return @intCast(@divTrunc(ns, std.time.ns_per_ms));
}

const win = if (builtin.os.tag == .windows) std.os.windows else struct {
    pub const HANDLE = *anyopaque;
    pub const DWORD = u32;
    pub const BOOL = i32;
};

extern "kernel32" fn TerminateProcess(hProcess: win.HANDLE, uExitCode: u32) callconv(.winapi) win.BOOL;
extern "kernel32" fn WaitForSingleObject(hHandle: win.HANDLE, dwMilliseconds: win.DWORD) callconv(.winapi) win.DWORD;

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

test "watchdog lsp: candidateSpecsForPath maps extensions to language servers" {
    try std.testing.expectEqualStrings("zls", candidateSpecsForPath("src/main.zig")[0].name);
    try std.testing.expectEqualStrings("rust-analyzer", candidateSpecsForPath("src/lib.rs")[0].name);
    try std.testing.expectEqualStrings("basedpyright-langserver", candidateSpecsForPath("app.py")[0].name);
    try std.testing.expectEqualStrings("pyright-langserver", candidateSpecsForPath("app.py")[1].name);
    try std.testing.expectEqualStrings("typescript-language-server", candidateSpecsForPath("index.ts")[0].name);
    try std.testing.expectEqualStrings("gopls", candidateSpecsForPath("cmd/main.go")[0].name);
    try std.testing.expectEqualStrings("clangd", candidateSpecsForPath("engine.cpp")[0].name);
    try std.testing.expectEqual(@as(usize, 0), candidateSpecsForPath("README.md").len);
}

test "watchdog lsp: pathToFileUri handles POSIX, Windows drive letters, and escaping" {
    const a = std.testing.allocator;
    const uri1 = try pathToFileUri(a, "/home/dev/project/main.zig");
    defer a.free(uri1);
    try std.testing.expectEqualStrings("file:///home/dev/project/main.zig", uri1);

    const uri2 = try pathToFileUri(a, "C:\\Users\\alice\\My Repo\\src#1\\lib.rs");
    defer a.free(uri2);
    try std.testing.expectEqualStrings("file:///C:/Users/alice/My%20Repo/src%231/lib.rs", uri2);
}

test "watchdog lsp: tryExtractFrame decodes Content-Length frames across partial and chained buffers" {
    // Incomplete frame -> null.
    try std.testing.expect((try tryExtractFrame("Content-Length: 10\r\n\r\n{\"a\":")) == null);

    // Complete back-to-back frames with mixed case and LF-only headers.
    const wire = "content-length: 9\r\n\r\n{\"id\": 1}Content-Length: 9\n\n{\"id\": 2}";
    const f1 = (try tryExtractFrame(wire)) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("{\"id\": 1}", f1.payload);

    const f2 = (try tryExtractFrame(wire[f1.consumed..])) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("{\"id\": 2}", f2.payload);
    try std.testing.expectEqual(wire.len, f1.consumed + f2.consumed);

    // Oversized frame rejected.
    try std.testing.expectError(error.FrameTooLarge, tryExtractFrame("Content-Length: 99999999\r\n\r\n"));
}

test "watchdog lsp: parseDiagnosticsFromArray keeps errors/warnings and formats cleanly" {
    const a = std.testing.allocator;
    const json_str =
        \\[
        \\  {"range":{"start":{"line":4,"character":11}},"severity":1,"message":"mismatched types\nexpected u32"},
        \\  {"range":{"start":{"line":9,"character":0}},"severity":2,"message":"unused variable"},
        \\  {"range":{"start":{"line":12,"character":2}},"severity":3,"message":"info ignored"},
        \\  {"range":{"start":{"line":15,"character":2}},"severity":4,"message":"hint ignored"}
        \\]
    ;
    var parsed = try std.json.parseFromSlice(Json, a, json_str, .{});
    defer parsed.deinit();

    var diags: std.ArrayListUnmanaged(CollectedDiag) = .empty;
    defer {
        for (diags.items) |d| a.free(d.message);
        diags.deinit(a);
    }
    try parseDiagnosticsFromArray(a, "src/lib.rs", parsed.value, &diags);
    try std.testing.expectEqual(@as(usize, 2), diags.items.len);

    const msg = (try formatDiagnostics(a, diags.items)) orelse return error.TestUnexpectedResult;
    defer a.free(msg);
    try std.testing.expectEqualStrings(
        "src/lib.rs:5:12: [error] mismatched types expected u32\nsrc/lib.rs:10:1: [warning] unused variable",
        msg,
    );
}
