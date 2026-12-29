//! One local dictation session. Only framed text reaches the editor.
const std = @import("std");
const builtin = @import("builtin");
const iog = @import("iog");
const core = @import("../core.zig");
const agent_win = @import("../core/agent_win.zig");
const jstext = @import("../core/jstext.zig");

const windows = builtin.os.tag == .windows;
const Allocator = std.mem.Allocator;
const ProtocolError = error{VoiceProtocol};
const TransportError = error{VoiceTransport};
const StartError = error{ OutOfMemory, VoicePackMissing, VoiceLaunchFailed };

pub const Failure = enum { mic, format, device, silent, model, decode, protocol };
pub const Event = union(enum) {
    ready,
    level: u8,
    decoding,
    decoding_slow,
    text: []const u8,
    failure: Failure,
};

/// The TUI owns the recording and decoding deadlines. Deinit on timeout,
/// cancellation, terminal event or error. No worker or buffer while idle.
pub const Pipe = struct {
    state: ?*State,

    const State = struct {
        alloc: Allocator,
        proc: Process,
        wire: Wire = .{},
        stop_state: enum { idle, requested, sent } = .idle,
        eof: bool = false,

        fn prepare(self: *State) TransportError!bool {
            if (windows and !try Win.accept(&self.proc)) return false;
            if (self.stop_state == .requested) {
                self.stop_state = .sent;
                // The helper can close input before we see its queued error
                // or automatic stop. Keep draining the authenticated output.
                const written = self.proc.input.writeStreaming(iog.get(), &.{}, &.{"S"}, 1) catch |err| switch (err) {
                    error.BrokenPipe => return true,
                    else => return error.VoiceTransport,
                };
                if (written != 1) return error.VoiceTransport;
            }
            return true;
        }
    };

    pub fn start(alloc: Allocator) StartError!Pipe {
        const s = try alloc.create(State);
        errdefer alloc.destroy(s);
        const proc = try launchHelper(alloc, .record);
        s.* = .{ .alloc = alloc, .proc = proc };
        return .{ .state = s };
    }

    pub fn stop(self: *Pipe) TransportError!void {
        const s = self.state orelse return error.VoiceTransport;
        if (s.wire.phase == .done) return error.VoiceTransport;
        if (s.stop_state != .idle or s.wire.phase == .decoding or s.wire.phase == .pending) return;
        // This is the only byte ever written. EOF means cancel, even in decode.
        errdefer s.wire.phase = .done;
        s.stop_state = .requested;
        _ = try s.prepare();
    }

    /// At most one event and one ready read. Text is borrowed until the next
    /// poll or deinit, so the editor must copy it before releasing the pipe.
    pub fn poll(self: *Pipe) (ProtocolError || TransportError)!?Event {
        const s = self.state orelse return error.VoiceTransport;
        const wire = &s.wire;
        errdefer wire.phase = .done;
        if (!try s.prepare()) return null;
        if (try wire.next()) |event| return event;
        if (!s.eof) {
            const count = try s.proc.read(wire.bytes[wire.len..]) orelse return null;
            if (count != 0) {
                wire.len += count;
                return wire.next();
            }
            if (wire.len == 0) return error.VoiceTransport;
            if (wire.phase != .pending) return error.VoiceProtocol;
            s.eof = true;
        }
        const success = try s.proc.exited() orelse return null;
        if (!success) return error.VoiceTransport;
        return try wire.finish();
    }

    pub fn deinit(self: *Pipe) void {
        const s = self.state orelse return;
        self.state = null;
        s.proc.deinit();
        std.crypto.secureZero(u8, s.wire.bytes[0..s.wire.len]);
        s.alloc.destroy(s);
    }
};

const Purpose = enum { record, manage };
const request_limit = 3072;
const reply_limit = 16384;

fn launchHelper(alloc: Allocator, purpose: Purpose) StartError!Process {
    const exe = iog.selfExePathAlloc(alloc) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.VoiceLaunchFailed,
    };
    defer alloc.free(exe);
    if (!std.fs.path.isAbsolute(exe)) return error.VoiceLaunchFailed;
    const dir = std.fs.path.dirname(exe) orelse return error.VoiceLaunchFailed;
    const name = if (windows) "pz-voice.exe" else "pz-voice";
    const path = try std.fs.path.join(alloc, &.{ dir, "voice", name });
    defer alloc.free(path);
    return Process.launch(alloc, path, purpose) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.FileNotFound, error.NotDir => return error.VoicePackMissing,
        else => return error.VoiceLaunchFailed,
    };
}

/// Model and playback operations never start a recorder. Keep prompts and
/// registry paths off the command line. Only the initiating terminal can
/// see the response, and only after the matching helper exits successfully.
pub const Management = struct {
    state: ?*State,
    pub const Reply = struct { ok: bool, body: []const u8 };

    const State = struct {
        alloc: Allocator,
        proc: Process,
        request: [request_limit + 1]u8 = undefined,
        reply: [reply_limit + 1]u8 = undefined,
        size: usize = 0,
        sent: usize = 0,
        received: usize = 0,
        eof: bool = false,

        fn send(self: *State) TransportError!bool {
            if (windows and !try Win.accept(&self.proc)) return false;
            if (self.sent == self.size) return true;
            const bytes = self.request[self.sent..self.size];
            const written = self.proc.input.writeStreaming(iog.get(), &.{}, &.{bytes}, 1) catch return error.VoiceTransport;
            if (written == 0 or written > bytes.len) return error.VoiceTransport;
            self.sent += written;
            return self.sent == self.size;
        }
    };

    pub fn start(a: Allocator, request: []const u8) !Management {
        if (request.len > request_limit) return error.VoiceProtocol;
        try validateText(request);
        const s = try a.create(State);
        errdefer a.destroy(s);
        s.* = .{ .alloc = a, .proc = try launchHelper(a, .manage), .size = request.len + 1 };
        @memcpy(s.request[0..request.len], request);
        s.request[request.len] = '\n';
        return .{ .state = s };
    }

    pub fn deinit(self: *Management) void {
        const s = self.state orelse return;
        self.state = null;
        s.proc.deinit();
        std.crypto.secureZero(u8, s.request[0..s.size]);
        std.crypto.secureZero(u8, s.reply[0..s.received]);
        s.alloc.destroy(s);
    }

    pub fn poll(self: *Management) !?Reply {
        const s = self.state orelse return error.VoiceTransport;
        if (!try s.send()) return null;
        if (!s.eof) {
            const count = try s.proc.read(s.reply[s.received..]) orelse return null;
            s.received += count;
            if (s.received > reply_limit) return error.VoiceProtocol;
            if (count > 0) return null;
            s.eof = true;
        }
        const success = try s.proc.exited() orelse return null;
        if (!success) return error.VoiceTransport;
        const request = s.request[0 .. s.size - 1];
        // On macOS the system speaker replaces the helper with /usr/bin/say.
        if (builtin.os.tag == .macos and s.received == 0 and std.mem.startsWith(u8, request, "say "))
            return .{ .ok = true, .body = "Finished speaking" };
        return try parse(s.reply[0..s.received], std.mem.eql(u8, request, "list"));
    }

    fn parse(bytes: []const u8, list: bool) ProtocolError!Reply {
        if (bytes.len < 5 or bytes.len > reply_limit or bytes[bytes.len - 1] != '\n') return error.VoiceProtocol;
        const ok = std.mem.startsWith(u8, bytes, "OK\t");
        if (!ok and !std.mem.startsWith(u8, bytes, "ERR\t")) return error.VoiceProtocol;
        const body = bytes[if (ok) @as(usize, 3) else 4 .. bytes.len - 1];
        if (ok and list) {
            var cells = std.mem.tokenizeAny(u8, body, "\t\n");
            while (cells.next()) |cell| try validateText(cell);
        } else {
            try validateText(body);
        }
        return .{ .ok = ok, .body = body };
    }
};

const Process = struct {
    id: ?std.process.Child.Id,
    input: std.Io.File,
    output: std.Io.File,
    pending_pid: if (windows) ?u32 else void = if (windows) null else {},

    fn launch(alloc: Allocator, path: []const u8, purpose: Purpose) !Process {
        const cwd = std.fs.path.dirname(path) orelse return error.NotDir;
        if (windows) return Win.launch(alloc, path, cwd, purpose);
        const io = iog.get();
        // Avoid opening a cached, inheritable null descriptor on the first
        // .ignore spawn. Only the child's duplicate should survive exec.
        const sink = std.Io.Dir.openFileAbsolute(io, "/dev/null", .{ .mode = .write_only }) catch
            return error.VoiceLaunchFailed;
        defer sink.close(io);
        core.agent.markOpenFdsCloexec() catch return error.VoiceLaunchFailed;
        const child = try std.process.spawn(io, .{
            .exe = .{ .path = .cwd() },
            .argv = &.{ path, if (purpose == .record) "--dictate-v1" else "--manage-v1" },
            .cwd = .{ .path = cwd },
            .stdin = .pipe,
            .stdout = .pipe,
            .stderr = .{ .file = sink },
        });
        return .{ .id = child.id, .input = child.stdin.?, .output = child.stdout.? };
    }

    // Sole reader. A zero count means EOF, null means no data yet.
    fn read(self: *Process, dest: []u8) TransportError!?usize {
        var buf = dest;
        if (windows) {
            const available = agent_win.peekAvailable(self.output.handle) orelse switch (std.os.windows.GetLastError()) {
                .BROKEN_PIPE, .HANDLE_EOF => return 0,
                else => return error.VoiceTransport,
            };
            if (available == 0) return null;
            buf = dest[0..@min(dest.len, available)];
        } else {
            const p = std.posix;
            var fds = [_]p.pollfd{.{ .fd = self.output.handle, .events = p.POLL.IN, .revents = 0 }};
            const ready = p.poll(&fds, 0) catch return error.VoiceTransport;
            if (ready == 0) return null;
            if (fds[0].revents & (p.POLL.IN | p.POLL.HUP) == 0) return error.VoiceTransport;
        }
        return iog.fileRead(self.output, buf) catch |err| switch (err) {
            error.EndOfStream => 0,
            else => error.VoiceTransport,
        };
    }

    // Retire the identifier on reap. Never signal a PID that can be reused.
    fn exited(self: *Process) TransportError!?bool {
        const id = self.id orelse return error.VoiceTransport;
        if (windows) {
            switch (Win.WaitForSingleObject(id, 0)) {
                0 => {},
                Win.wait_timeout => return null,
                else => return error.VoiceTransport,
            }
            self.id = null;
            defer std.os.windows.CloseHandle(id);
            var code: u32 = undefined;
            if (Win.GetExitCodeProcess(id, &code) == 0) return error.VoiceTransport;
            return code == 0;
        }
        const p = std.posix;
        var status: c_int = undefined;
        const rc = p.system.waitpid(id, &status, p.W.NOHANG);
        switch (p.errno(rc)) {
            .SUCCESS => {
                if (rc == 0) return null;
                const ok = switch (std.Io.Threaded.statusToTerm(@bitCast(status))) {
                    .exited => |code| code == 0,
                    .signal => false,
                    else => return error.VoiceTransport,
                };
                self.id = null;
                return ok;
            },
            .INTR => return null,
            .CHILD => {
                self.id = null;
                return error.VoiceTransport;
            },
            else => return error.VoiceTransport,
        }
    }

    fn deinit(self: *Process) void {
        const io = iog.get();
        self.input.close(io);
        self.output.close(io);
        const id = self.id orelse return;
        const limit_ms = 250;
        if (windows) {
            defer std.os.windows.CloseHandle(id);
            if (Win.WaitForSingleObject(id, 0) == 0) return;
            agent_win.terminateProcess(id);
            if (Win.WaitForSingleObject(id, limit_ms) == 0) return;
        } else {
            const old = io.swapCancelProtection(.blocked);
            defer _ = io.swapCancelProtection(old);
            std.posix.kill(id, .KILL) catch |err| switch (err) {
                error.ProcessNotFound => {}, // Still reap a zombie.
                else => std.log.err("voice: could not terminate helper", .{}),
            };
            const deadline = std.Io.Clock.now(.awake, io).nanoseconds + limit_ms * std.time.ns_per_ms;
            while (true) {
                const result = self.exited() catch {
                    std.log.err("voice: could not reap helper", .{});
                    return;
                };
                if (result != null) return;
                if (std.Io.Clock.now(.awake, io).nanoseconds >= deadline) break;
                iog.sleepNs(std.time.ns_per_ms) catch break;
            }
        }
        std.log.err("voice: helper cleanup timed out", .{});
    }
};

// A handle list only restricts what this child inherits. Other concurrent
// spawns could still copy inheritable voice handles. Neither endpoint here
// is ever inheritable, even while CreateProcessW is running.
const Win = struct {
    const W = std.os.windows;
    const H = W.HANDLE;
    const Security = @import("../core/mcp/shared_host_windows.zig").Security;
    const Token = [32]u8;
    const pipe_inbound = 0x1;
    const pipe_outbound = 0x2;
    const first_instance = 0x00080000;
    const pipe_nowait = 0x1;
    const reject_remote_clients = 0x8;
    const wait_timeout = 258;
    const create_no_window = 0x08000000;

    fn newToken() !Token {
        var random: [16]u8 = undefined;
        try iog.get().randomSecure(&random);
        return std.fmt.bytesToHex(random, .lower);
    }

    fn format(comptime pattern: []const u8, token: Token) ![64:0]u16 {
        var buf: [64]u8 = undefined;
        const ascii = try std.fmt.bufPrint(&buf, pattern, .{token});
        var wide: [64:0]u16 = @splat(0);
        _ = try std.unicode.utf8ToUtf16Le(&wide, ascii);
        return wide;
    }

    const control = "\\\\.\\pipe\\pz-voice-{s}-in";
    const events = "\\\\.\\pipe\\pz-voice-{s}-out";

    fn server(security: *const Security, token: Token, comptime access: u32) !std.Io.File {
        const name = try format(if (access == pipe_outbound) control else events, token);
        // Synchronous byte mode with immediate completion. No outstanding
        // overlapped requests, even if the child never opens either pipe.
        const h = CreateNamedPipeW(&name, first_instance | access, pipe_nowait | reject_remote_clients, 1, request_limit + 1, reply_limit + 1, 0, &security.sa);
        if (h == W.INVALID_HANDLE_VALUE) return error.VoiceLaunchFailed;
        return .{ .handle = h, .flags = .{ .nonblocking = false } };
    }

    fn connected(handle: H, expected: u32) TransportError!bool {
        // With PIPE_NOWAIT only ERROR_PIPE_CONNECTED confirms a live peer.
        // A closed peer can still have a buffered terminal frame. In either
        // case verify the client identity before accepting any data.
        if (ConnectNamedPipe(handle, null) != 0) return false;
        switch (W.GetLastError()) {
            .PIPE_LISTENING => return false,
            .PIPE_CONNECTED, .NO_DATA => {},
            else => return error.VoiceTransport,
        }
        var pid: u32 = 0;
        if (GetNamedPipeClientProcessId(handle, &pid) == 0 or pid != expected) return error.VoiceTransport;
        return true;
    }

    fn accept(proc: *Process) TransportError!bool {
        const pid = proc.pending_pid orelse return true;
        if (try connected(proc.input.handle, pid) and try connected(proc.output.handle, pid)) {
            proc.pending_pid = null;
            return true;
        }
        // A helper that failed before opening both ends cannot send a frame.
        const id = proc.id orelse return error.VoiceTransport;
        if (WaitForSingleObject(id, 0) != wait_timeout) return error.VoiceTransport;
        return false;
    }

    fn launch(alloc: Allocator, path: []const u8, cwd: []const u8, purpose: Purpose) !Process {
        const exe = try std.unicode.wtf8ToWtf16LeAllocZ(alloc, path);
        defer alloc.free(exe);
        const dir = try std.unicode.wtf8ToWtf16LeAllocZ(alloc, cwd);
        defer alloc.free(dir);
        const token = try newToken();
        var args = if (purpose == .record)
            try format("pz-voice.exe --dictate-v1 {s}", token)
        else
            try format("pz-voice.exe --manage-v1 {s}", token);
        var security = try Security.init(alloc);
        defer security.deinit();
        const input = try server(&security, token, pipe_outbound);
        errdefer input.close(iog.get());
        const output = try server(&security, token, pipe_inbound);
        errdefer output.close(iog.get());

        // Zig 0.17 still tries PATHEXT suffixes for an absolute .exe.
        // Supply the exact application name without any inherited handles.
        var startup = std.mem.zeroes(W.STARTUPINFOW);
        startup.cb = @sizeOf(W.STARTUPINFOW);
        var result: W.PROCESS.INFORMATION = undefined;
        if (CreateProcessW(exe.ptr, &args, null, null, 0, create_no_window, null, dir.ptr, &startup, &result) == 0) {
            return switch (W.GetLastError()) {
                .FILE_NOT_FOUND, .PATH_NOT_FOUND, .DIRECTORY => error.FileNotFound,
                else => error.VoiceLaunchFailed,
            };
        }
        W.CloseHandle(result.hThread);
        return .{
            .id = result.hProcess,
            .pending_pid = result.dwProcessId,
            .input = input,
            .output = output,
        };
    }

    extern "kernel32" fn CreateNamedPipeW([*:0]const u16, u32, u32, u32, u32, u32, u32, ?*const W.SECURITY_ATTRIBUTES) callconv(.winapi) H;
    extern "kernel32" fn ConnectNamedPipe(H, ?*anyopaque) callconv(.winapi) i32;
    extern "kernel32" fn GetNamedPipeClientProcessId(H, *u32) callconv(.winapi) i32;
    extern "kernel32" fn CreateProcessW([*:0]const u16, [*:0]u16, ?*const W.SECURITY_ATTRIBUTES, ?*const W.SECURITY_ATTRIBUTES, i32, u32, ?*anyopaque, [*:0]const u16, *W.STARTUPINFOW, *W.PROCESS.INFORMATION) callconv(.winapi) i32;
    extern "kernel32" fn WaitForSingleObject(H, u32) callconv(.winapi) u32;
    extern "kernel32" fn GetExitCodeProcess(H, *u32) callconv(.winapi) i32;
};

const max_text = 4096;
// One sample per 100 ms, including both endpoints of a 30 s recording.
const max_levels = 301;
const max_bytes = "READY\nDECODING SLOW\nTEXT \n".len + max_text + "LEVEL 100\n".len * max_levels;

const Wire = struct {
    const Tag = enum { READY, LEVEL, DECODING, TEXT, ERROR };
    const Phase = union(enum) { starting, recording, decoding, pending: usize, done };

    // The entire session fits in 7 KiB. One extra byte detects output after a
    // maximum-length transcript, even across separate reads.
    bytes: [max_bytes + 1]u8 = undefined,
    len: usize = 0,
    pos: usize = 0,
    levels: usize = 0,
    phase: Phase = .starting,

    fn next(self: *Wire) ProtocolError!?Event {
        if (self.phase == .done or self.len > max_bytes) return error.VoiceProtocol;
        const rest = self.bytes[self.pos..self.len];
        if (self.phase == .pending and rest.len != 0) return error.VoiceProtocol;
        const end = std.mem.findScalar(u8, rest, '\n') orelse {
            const limit = if (self.phase == .decoding) "TEXT ".len + max_text else "ERROR protocol".len;
            if (rest.len > limit) return error.VoiceProtocol;
            return null;
        };
        const line = rest[0..end];
        const sep = std.mem.findScalar(u8, line, ' ') orelse line.len;
        const tag = std.meta.stringToEnum(Tag, line[0..sep]) orelse return error.VoiceProtocol;
        const arg = if (sep < line.len) line[sep + 1 ..] else null;
        self.pos += end + 1;
        switch (tag) {
            .READY => {
                if (self.phase != .starting or arg != null) return error.VoiceProtocol;
                self.phase = .recording;
                return .ready;
            },
            .LEVEL => {
                if (self.phase != .recording or self.levels == max_levels) return error.VoiceProtocol;
                const digits = arg orelse return error.VoiceProtocol;
                if (digits.len == 0 or digits.len > 3) return error.VoiceProtocol;
                var n: u16 = 0;
                for (digits) |d| {
                    if (!std.ascii.isDigit(d)) return error.VoiceProtocol;
                    n = n * 10 + (d - '0');
                }
                if (n > 100) return error.VoiceProtocol;
                self.levels += 1;
                return .{ .level = @intCast(n) };
            },
            .DECODING => {
                if (self.phase != .recording) return error.VoiceProtocol;
                if (arg) |qualifier| if (!std.mem.eql(u8, qualifier, "SLOW")) return error.VoiceProtocol;
                self.phase = .decoding;
                return if (arg == null) .decoding else .decoding_slow;
            },
            .TEXT => {
                if (self.phase != .decoding or self.pos != self.len) return error.VoiceProtocol;
                const text = arg orelse return error.VoiceProtocol;
                try validateText(text);
                self.phase = .{ .pending = self.pos - 1 - text.len };
                return null;
            },
            .ERROR => {
                if (self.pos != self.len) return error.VoiceProtocol;
                const code = arg orelse return error.VoiceProtocol;
                const failure = std.meta.stringToEnum(Failure, code) orelse return error.VoiceProtocol;
                self.phase = .done;
                return .{ .failure = failure };
            },
        }
    }

    // A valid TEXT line is provisional until EOF and a clean exit.
    fn finish(self: *Wire) ProtocolError!Event {
        if (self.phase != .pending or self.pos != self.len) return error.VoiceProtocol;
        const text = self.bytes[self.phase.pending .. self.pos - 1];
        self.phase = .done;
        return .{ .text = text };
    }
};

pub fn validateText(text: []const u8) ProtocolError!void {
    if (text.len == 0 or text.len > max_text or jstext.trim(text).len != text.len)
        return error.VoiceProtocol;
    const view = std.unicode.Utf8View.init(text) catch return error.VoiceProtocol;
    var it = view.iterator();
    while (it.nextCodepoint()) |cp| switch (cp) {
        // Terminal controls, line separators, bidi formatting and BOM.
        0...0x1f, 0x7f...0x9f, 0x61c, 0x200e...0x200f, 0x2028...0x202e, 0x2066...0x206f, 0xfeff => return error.VoiceProtocol,
        else => {},
    };
}

const testing = std.testing;

test "VOICE-MODELS manage replies are complete, typed, bounded and terminal-safe" {
    const message = try Management.parse("OK\tstt\tsample\tactive\t27\tSmall model\tmiskal-en\n", true);
    try testing.expect(message.ok);
    try testing.expectEqualStrings("stt\tsample\tactive\t27\tSmall model\tmiskal-en", message.body);
    const failed = try Management.parse("ERR\tInvalid model digest\n", true);
    try testing.expect(!failed.ok);
    for ([_][]const u8{ "OK\tpartial", "X\tstuff\n", "OK\tbad\x1b[31m\n", "ERR\tbad\nOK\tother\n", "OK\tfoo\u{202e}\n", "OK\t\xff\n" }) |bad| {
        try testing.expectError(error.VoiceProtocol, Management.parse(bad, true));
    }
    try testing.expectError(error.VoiceProtocol, Management.parse("OK\tfirst\nsecond\n", false));
    try testing.expectError(error.VoiceProtocol, Management.start(testing.allocator, "list\nsay unsafe"));
    try testing.expectError(error.VoiceProtocol, Management.start(testing.allocator, &@as([3073]u8, @splat('a'))));
}

test "VOICE-MODELS send exactly one command over the private channel" {
    var pipe, var peer = try testPair();
    defer pipe.deinit();
    defer peer.deinit();
    var s: Management.State = .{ .alloc = testing.allocator, .proc = pipe.state.?.proc };
    const pending = "say read this locally\n";
    @memcpy(s.request[0..pending.len], pending);
    s.size = pending.len;
    try testing.expect(try s.send());
    try testing.expect(try s.send());
    var buf: [64]u8 = undefined;
    const n = try peer.read(&buf) orelse return error.MissingCommand;
    try testing.expectEqualStrings(pending, buf[0..n]);
    try testing.expect(try peer.read(&buf) == null);
}

const WinTest = struct {
    const W = std.os.windows;
    const H = W.HANDLE;
    extern "kernel32" fn CreatePipe(*H, *H, ?*const W.SECURITY_ATTRIBUTES, u32) callconv(.winapi) i32;
    extern "kernel32" fn CreateFileW([*:0]const u16, u32, u32, ?*const W.SECURITY_ATTRIBUTES, u32, u32, ?H) callconv(.winapi) H;

    fn client(token: Win.Token, comptime name: []const u8, access: u32) !std.Io.File {
        const path = try Win.format(name, token);
        const open_existing = 3;
        const h = CreateFileW(&path, access, 0, null, open_existing, 0, null);
        if (h == W.INVALID_HANDLE_VALUE) return error.TestPipeFailed;
        return .{ .handle = h, .flags = .{ .nonblocking = false } };
    }
};

test "voice pipe Windows endpoints never inherit and require both clients from the expected process" {
    if (!windows) return error.SkipZigTest;
    const token = try Win.newToken();
    const pid = std.os.windows.GetCurrentProcessId();
    var security = try Win.Security.init(testing.allocator);
    defer security.deinit();
    const input = try Win.server(&security, token, Win.pipe_outbound);
    defer input.close(iog.get());
    const output = try Win.server(&security, token, Win.pipe_inbound);
    defer output.close(iog.get());
    try testing.expect(!agent_win.isInheritable(input.handle));
    try testing.expect(!agent_win.isInheritable(output.handle));
    try testing.expectError(error.VoiceLaunchFailed, Win.server(&security, token, Win.pipe_inbound));
    try testing.expect(!try Win.connected(input.handle, pid));
    const reader = try WinTest.client(token, Win.control, 0x80000000);
    defer reader.close(iog.get());
    try testing.expectError(error.VoiceTransport, Win.connected(input.handle, pid +% 1));
    try testing.expect(try Win.connected(input.handle, pid));
    try testing.expect(!try Win.connected(output.handle, pid));
    var proc: Process = .{ .id = null, .pending_pid = pid, .input = input, .output = output };
    // Simulate a child exiting before it has connected its second endpoint.
    try testing.expectError(error.VoiceTransport, Win.accept(&proc));
    const writer = try WinTest.client(token, Win.events, 0x40000000);
    defer writer.close(iog.get());
    try testing.expect(try Win.accept(&proc));
    var buf: [32]u8 = undefined;
    try testing.expect(try proc.read(&buf) == null);
    try iog.fileWriteAll(writer, "ERROR mic\n");
    const n = try proc.read(&buf) orelse return error.MissingEvent;
    try testing.expectEqualStrings("ERROR mic\n", buf[0..n]);
}

fn testChannel() ![2]std.Io.File {
    var handles: [2]std.Io.File.Handle = undefined;
    switch (builtin.os.tag) {
        .linux => {
            const rc = std.os.linux.pipe2(&handles, .{ .CLOEXEC = true });
            if (std.os.linux.errno(rc) != .SUCCESS) return error.TestPipeFailed;
        },
        .windows => if (WinTest.CreatePipe(&handles[0], &handles[1], null, 0) == 0) return error.TestPipeFailed,
        else => return error.SkipZigTest,
    }
    return .{
        .{ .handle = handles[0], .flags = .{ .nonblocking = false } },
        .{ .handle = handles[1], .flags = .{ .nonblocking = false } },
    };
}

fn testPair() !struct { Pipe, Process } {
    const state = try testing.allocator.create(Pipe.State);
    errdefer testing.allocator.destroy(state);
    const in = try testChannel();
    errdefer for (in) |file| file.close(iog.get());
    const out = try testChannel();
    state.* = .{
        .alloc = testing.allocator,
        .proc = .{ .id = null, .input = in[1], .output = out[0] },
    };
    return .{ .{ .state = state }, .{ .id = null, .input = out[1], .output = in[0] } };
}

test "voice pipe polls real pipes without a microphone and sends one stop without EOF" {
    var pipe, var peer = try testPair();
    defer peer.deinit();
    defer pipe.deinit();
    try testing.expect(try pipe.poll() == null);
    try iog.fileWriteAll(peer.input, "READ");
    try testing.expect(try pipe.poll() == null);
    try iog.fileWriteAll(peer.input, "Y\nLEVEL 7\n");
    try testing.expect((try pipe.poll()).? == .ready);
    try testing.expectEqual(7, (try pipe.poll()).?.level);
    try pipe.stop();
    try pipe.stop();
    var buf: [8]u8 = undefined;
    const count = try peer.read(&buf) orelse return error.MissingStop;
    try testing.expectEqualStrings("S", buf[0..count]);
    try testing.expect(try peer.read(&buf) == null);
    try iog.fileWriteAll(peer.input, "DECODING\nTEXT ok\n");
    try testing.expect((try pipe.poll()).? == .decoding);
    try testing.expect(try pipe.poll() == null);
    try testing.expect(try peer.read(&buf) == null);
    try iog.fileWriteAll(peer.input, "x");
    try testing.expectError(error.VoiceProtocol, pipe.poll());
    try testing.expectError(error.VoiceProtocol, pipe.poll());
    pipe.deinit();
    try testing.expectEqual(0, (try peer.read(&buf)).?);
    try testing.expectError(error.VoiceTransport, pipe.stop());
}

test "voice pipe treats a silent helper exit as transport failure" {
    var pipe, var peer = try testPair();
    defer pipe.deinit();
    peer.deinit();
    try testing.expectError(error.VoiceTransport, pipe.poll());
}

test "voice pipe preserves a queued device error when stop loses the race to exit" {
    var pipe, var peer = try testPair();
    defer pipe.deinit();
    {
        defer peer.deinit();
        try iog.fileWriteAll(peer.input, "READY\nERROR device\n");
    }
    try testing.expect((try pipe.poll()).? == .ready);
    try pipe.stop();
    try testing.expect((try pipe.poll()).?.failure == .device);
}

test "voice pipe keeps draining after the helper closes stdin before final output" {
    var pipe, const peer = try testPair();
    defer pipe.deinit();
    peer.output.close(iog.get());
    defer peer.input.close(iog.get());
    try iog.fileWriteAll(peer.input, "READY\n");
    try testing.expect((try pipe.poll()).? == .ready);
    try pipe.stop();
    try pipe.stop();
    try testing.expect(try pipe.poll() == null);
    try iog.fileWriteAll(peer.input, "DECODING\nTEXT ok\n");
    try testing.expect((try pipe.poll()).? == .decoding);
    try testing.expect(try pipe.poll() == null);
    try testing.expect(pipe.state.?.wire.phase == .pending);
}

fn appendTest(w: *Wire, bytes: []const u8) void {
    @memcpy(w.bytes[w.len..][0..bytes.len], bytes);
    w.len += bytes.len;
}

fn parseTest(bytes: []const u8) !void {
    var w: Wire = .{};
    appendTest(&w, bytes);
    while (try w.next()) |event| {
        if (event == .failure) return;
    }
    _ = try w.finish();
}

test "voice pipe yields one frame at a time across every byte split and holds text for EOF" {
    const text = "Café 雪 🎙️";
    const bytes = "READY\nLEVEL 0\nLEVEL 100\nDECODING\nTEXT " ++ text ++ "\n";
    for (0..bytes.len + 1) |split| {
        var w: Wire = .{};
        var index: usize = 0;
        for ([_][]const u8{ bytes[0..split], bytes[split..] }) |part| {
            appendTest(&w, part);
            while (try w.next()) |ev| : (index += 1) {
                switch (index) {
                    0 => try testing.expect(ev == .ready),
                    1 => try testing.expect(ev == .level and ev.level == 0),
                    2 => try testing.expect(ev == .level and ev.level == 100),
                    3 => try testing.expect(ev == .decoding),
                    else => return error.UnexpectedEvent,
                }
            }
        }
        try testing.expectEqual(4, index);
        try testing.expectEqualStrings(text, (try w.finish()).text);
        try testing.expectError(error.VoiceProtocol, w.finish());
    }
}

test "voice pipe accepts the exact slow decode marker before a transcript" {
    var w: Wire = .{};
    appendTest(&w, "READY\nDECODING SLO");
    try testing.expect((try w.next()).? == .ready);
    try testing.expect(try w.next() == null);
    appendTest(&w, "W\nTEXT ok\n");
    try testing.expect((try w.next()).? == .decoding_slow);
    try testing.expect(try w.next() == null);
    try testing.expectEqualStrings("ok", (try w.finish()).text);
}

test "voice pipe accepts only known failure codes before or during capture and decode" {
    for ([_][]const u8{ "", "READY\n", "READY\nDECODING\n", "READY\nDECODING SLOW\n" }) |prefix| {
        for (std.meta.tags(Failure)) |code| {
            var w: Wire = .{};
            appendTest(&w, prefix);
            appendTest(&w, "ERROR ");
            appendTest(&w, @tagName(code));
            appendTest(&w, "\n");
            while (try w.next()) |ev| {
                if (ev == .failure) {
                    try testing.expectEqual(code, ev.failure);
                    break;
                }
            } else return error.MissingFailure;
            try testing.expectError(error.VoiceProtocol, w.finish());
        }
    }
}

test "voice pipe rejects malformed levels, unexpected phases, truncation and extra output" {
    for ([_][]const u8{
        "",                                      "READY",                       "READY\n",
        "READY \n",                              "READY\r\n",                   "ready\n",
        "\n",                                    "LEVEL 1\n",                   "DECODING\n",
        "TEXT old\n",                            "READY\nREADY\n",              "READY\nLEVEL\n",
        "READY\nLEVEL \n",                       "READY\nLEVEL -1\n",           "READY\nLEVEL +1\n",
        "READY\nLEVEL 101\n",                    "READY\nLEVEL 9999\n",         "READY\nLEVEL 1_0\n",
        "READY\nLEVEL 3 \n",                     "READY\nTEXT early\n",         "READY\nDECODING \n",
        "READY\nDECODING\nDECODING\n",           "READY\nDECODING slow\n",      "READY\nDECODING FAST\n",
        "READY\nDECODING SLOW \n",               "READY\nDECODING  SLOW\n",     "READY\nDECODING SLOW\nDECODING\n",
        "DECODING SLOW\n",                       "READY\nDECODING\nLEVEL 1\n",  "READY\nDECODING\nTEXT partial",
        "READY\nDECODING\nTEXT ok\nTEXT more\n", "READY\nDECODING\nTEXT ok\nx", "ERROR\n",
        "ERROR \n",                              "ERROR MIC\n",                 "ERROR mic extra\n",
        "ERROR secret\n",                        "ERROR mic\nTEXT no\n",
    }) |bad| try testing.expectError(error.VoiceProtocol, parseTest(bad));

    var w: Wire = .{};
    appendTest(&w, "READY\nDECODING\nTEXT ok\n");
    while (try w.next()) |_| {}
    appendTest(&w, "x");
    try testing.expectError(error.VoiceProtocol, w.next());
    try testing.expectError(error.VoiceProtocol, w.finish());
}

test "voice pipe rejects invalid UTF-8, untrimmed text, terminal and bidi controls" {
    for ([_][]const u8{
        "",           " ",             " lead",      "trail ",
        "\u{a0}lead", "trail\u{3000}", "a\r\nb",     "a\x1b[31mb",
        "a\x00b",     "a\tb",          "\x7f",       "\u{85}",
        "a\u{9b}b",   "a\u{61c}b",     "a\u{200f}b", "a\u{2028}b",
        "a\u{2029}b", "a\u{202e}b",    "a\u{2066}b", "a\u{206f}b",
        "a\u{feff}b", "\xff",          "\xf0\x9f",   "\xed\xa0\x80",
    }) |bad| try testing.expectError(error.VoiceProtocol, validateText(bad));

    const valid = "READY\nLEVEL 73\nDECODING\nTEXT ok\n";
    for (0..valid.len) |i| {
        var mutated = valid.*;
        mutated[i] = 0;
        try testing.expectError(error.VoiceProtocol, parseTest(&mutated));
    }
}

test "voice pipe bounds text and total session even with tiny level frames" {
    const prefix = "READY\nDECODING\nTEXT ";
    const text: [max_text]u8 = @splat('x');
    try parseTest(prefix ++ text ++ "\n");
    try testing.expectError(error.VoiceProtocol, parseTest(prefix ++ text ++ "x\n"));
    var w: Wire = .{};
    appendTest(&w, "READY\n");
    for (0..max_levels) |_| appendTest(&w, "LEVEL 100\n");
    appendTest(&w, "DECODING SLOW\nTEXT " ++ text ++ "\n");
    try parseTest(w.bytes[0..w.len]);
    appendTest(&w, "!");
    try testing.expectError(error.VoiceProtocol, parseTest(w.bytes[0..w.len]));
    w.len = 0;
    appendTest(&w, "READY\n");
    for (0..max_levels + 1) |_| appendTest(&w, "LEVEL 0\n");
    appendTest(&w, "DECODING\nTEXT x\n");
    try testing.expectError(error.VoiceProtocol, parseTest(w.bytes[0..w.len]));
}
