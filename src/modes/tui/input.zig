//! Raw terminal input: ANSI escape sequence parsing.
//!
//! Model cycling gets its own Event variants (model_next / model_prev) rather
//! than riding on `key`, so it is decoded here and can be handled above the
//! editor/overlay key layer. Ctrl+P is C0 control code 16 (0x10): a terminal
//! sends it as a bare byte, or as an escape sequence carrying control code 16
//! with the mod-1 modifier encoding (5 = Ctrl, 6 = Ctrl+Shift) when xterm
//! modifyOtherKeys or the CSI-u protocol is active:
//!   ESC [ 27 ; 5 ; 16 ~   CSI 16;5u   -> Ctrl+P       (model_next)
//!   ESC [ 27 ; 6 ; 16 ~   CSI 16;6u   -> Shift+Ctrl+P (model_prev)
const std = @import("std");
const builtin = @import("builtin");
const term = @import("term.zig");
const iog = @import("iog");

/// Dummy fd for parse-only tests: -1 sentinel on POSIX, invalid HANDLE on
/// windows (std.posix.fd_t is a HANDLE there, so a literal -1 does not type).
const invalid_test_fd: std.posix.fd_t =
    if (builtin.os.tag == .windows) std.os.windows.INVALID_HANDLE_VALUE else -1;
const editor = @import("editor.zig");
const mouse = @import("mouse.zig");
const hotkeys = @import("hotkeys.zig");
const native_modifiers = @import("native_modifiers.zig");
const wake_pair = @import("../../core/wake_pair.zig");

pub const Event = union(enum) {
    key: editor.Key,
    mouse: mouse.Event,
    paste: []const u8, // bracketed paste content
    resize: term.Size,
    notify: void, // external wake-up (background jobs, etc.)
    none: void, // timeout / no data
    err: void, // fatal read error (EBADF, etc.)
    model_next: void, // Ctrl+P: cycle to the next model
    model_prev: void, // Shift+Ctrl+P: cycle to the previous model
};

/// Whether the terminal is in front, as far as it says so (mode 1004).
pub const Focus = struct {
    pub const on = "\x1b[?1004h";
    pub const off = "\x1b[?1004l";
    /// Asks the terminal whether it knows the mode.
    pub const query = "\x1b[?1004$p";

    /// It answered that it does.
    reports: bool = false,
    /// What it said last.
    last: ?bool = null,
    typed: bool = false,

    /// A terminal speaks up when the focus changes, not before. Until then a
    /// key shows that it is in front, if it is one that says when it is not.
    pub fn held(self: Focus) bool {
        return self.last orelse (self.reports and self.typed);
    }
};

pub const Reader = struct {
    fd: std.posix.fd_t,
    focus: Focus = .{},
    buf: [key_window]u8 = undefined,
    /// During a blocking operation the editor cannot drain ordinary input.
    /// Keep the raw bytes in order until next() can decode them normally.
    typeahead: []u8 = &.{},
    cancel_scan: ?Cursor = null,
    len: usize = 0,
    pos: usize = 0,
    console_text: if (builtin.os.tag == .windows) ConsoleText else void = if (builtin.os.tag == .windows) .{} else {},
    paste_buf: [65536]u8 = undefined,
    paste_overflow: std.ArrayList(u8) = .empty,
    paste_len: usize = 0,
    in_paste: bool = false,
    discard_csi: bool = false,
    notify_fd_a: ?std.posix.fd_t = null,
    notify_fd_b: ?std.posix.fd_t = null,
    pipe_after_notify: bool = false,
    input_closed: bool = false,
    /// When a lone buffered ESC was first seen (`takeLoneEscape`).
    esc_since_ns: ?u64 = null,
    console_read_units: u32 = ConsoleText.batch,
    released_console_escape: bool = false,
    console_escape_pending: bool = false,
    pending_console_release: bool = false,
    /// The read wait for the current `next` call (`readReady` uses it). Only
    /// `next` sets it; a test read fills the buffer or fails instead of waiting.
    wait_ms: u32 = 100,
    /// Optional shorter poll interval (e.g. 33 ms during the ~850 ms startup
    /// animation) that reverts to `default_wait_ms` when null.
    wait_override_ms: ?u32 = null,
    /// A Pi-profile TUI may be drawing on stderr while stdout is a pipe.
    draw_fd: ?std.posix.fd_t = null,
    viewport: ?term.Size = null,
    last_size_check_ms: ?u64 = null,
    resize_pending: bool = false,

    pub fn init(fd: std.posix.fd_t) Reader {
        return .{ .fd = fd };
    }

    pub fn initWithNotify(fd: std.posix.fd_t, notify_fd: std.posix.fd_t) Reader {
        return .{
            .fd = fd,
            .notify_fd_a = notify_fd,
        };
    }

    pub fn initWithNotify2(fd: std.posix.fd_t, notify_fd_a: std.posix.fd_t, notify_fd_b: std.posix.fd_t) Reader {
        return .{
            .fd = fd,
            .notify_fd_a = notify_fd_a,
            .notify_fd_b = notify_fd_b,
        };
    }

    pub fn deinit(self: *Reader) void {
        std.heap.page_allocator.free(self.typeahead);
        self.paste_overflow.deinit(std.heap.page_allocator);
    }

    fn buffer(self: *Reader) []u8 {
        return if (self.typeahead.len == 0) &self.buf else self.typeahead;
    }

    // Typeahead can grow without changing the decoder's limit for a
    // single terminal sequence.
    const key_window = 256;

    const Cursor = struct {
        pos: usize,
        in_paste: bool,
        discard_csi: bool,
        /// An interrupted token must not reattach to the following key if
        /// the interrupt turns out to be a cancel and is removed.
        abandoned: ?usize = null,
        /// What the last sequence said about the focus.
        focus: ?bool = null,
        focus_reports: bool = false,

        fn abandon(self: *Cursor, count: usize) Event {
            self.abandoned = self.pos;
            self.pos += count;
            return .none;
        }
    };

    fn cursor(self: *const Reader) Cursor {
        return .{ .pos = self.pos, .in_paste = self.in_paste, .discard_csi = self.discard_csi };
    }

    /// A blocking wait scans the keys without taking them. It hears of the
    /// focus all the same.
    fn noteFocus(self: *Reader, at: *Cursor) void {
        if (at.focus) |front| self.focus.last = front;
        if (at.focus_reports) self.focus.reports = true;
        at.focus = null;
        at.focus_reports = false;
    }

    /// Consoles that do not translate the mode queue a record instead. The
    /// last one in the queue is the newest.
    fn noteConsoleFocus(self: *Reader, records: []const ConsoleInputRecord) void {
        for (records) |record| {
            if (record.event_type == 0x0010) self.focus.last = record.event.raw[0] != 0;
        }
    }

    fn pasteStorage(self: *Reader, size: usize) ![]u8 {
        if (size <= self.paste_buf.len) return self.paste_buf[0..size];
        try self.paste_overflow.resize(std.heap.page_allocator, size);
        if (self.paste_len <= self.paste_buf.len) {
            @memcpy(self.paste_overflow.items[0..self.paste_len], self.paste_buf[0..self.paste_len]);
        }
        return self.paste_overflow.items;
    }

    fn pasteText(self: *Reader) []const u8 {
        return if (self.paste_len <= self.paste_buf.len) self.paste_buf[0..self.paste_len] else self.paste_overflow.items[0..self.paste_len];
    }

    /// Inject bytes into the read buffer (e.g. from InputWatcher stash).
    pub fn inject(self: *Reader, data: []const u8) void {
        self.compact();
        const dest = self.buffer()[self.len..];
        const n = @min(data.len, dest.len);
        @memcpy(dest[0..n], data[0..n]);
        self.len += n;
    }

    /// Poll cancellation without consuming editor keys or escape sequences.
    /// Bound the work per poll even when stdin stays readable.
    pub fn pollCancel(self: *Reader) !bool {
        if (self.input_closed) return true;
        self.compact();
        var budget: usize = 16 * 1024;
        while (true) {
            if (self.cancelBuffered(false)) return true;
            if (budget == 0) return false;
            const scan = self.cancel_scan.?;
            // Wait briefly for a terminal sequence only at a bare Escape.
            // A partial paste terminator also starts with ESC.
            const lone = !scan.in_paste and self.len - scan.pos == 1 and self.buffer()[scan.pos] == 0x1b;
            const count = try self.readCancelReady(if (lone) 20 else 0, budget);
            if (count == read_eof) {
                self.input_closed = true;
                return true;
            }
            if (count == 0) return lone and self.cancelBuffered(true);
            self.len += count;
            budget -|= count;
        }
    }

    // Reserve space before taking bytes from the terminal. At the limit,
    // leave all further input queued there for the editor.
    const max_typeahead = 8 * 1024 * 1024;

    fn cancelSpace(self: *Reader) ![]u8 {
        const capacity = self.buffer().len;
        const reserve = if (builtin.os.tag == .windows) "\x1b[27u".len else 1;
        if (capacity - self.len < reserve) {
            if (capacity >= max_typeahead) return error.TypeaheadFull;
            const inline_buf = self.typeahead.len == 0;
            self.typeahead = try std.heap.page_allocator.realloc(self.typeahead, capacity * 2);
            if (inline_buf) @memcpy(self.typeahead[0..self.len], self.buf[0..self.len]);
        }
        return self.buffer()[self.len..];
    }

    /// A write can fail between an input poll and the next redraw.
    /// Check for a real hangup without consuming the user's pending keys.
    pub fn pollHangup(self: *Reader) !bool {
        if (builtin.os.tag == .windows) return self.input_closed;
        if (self.input_closed) return true;
        var fds = [_]std.posix.pollfd{.{ .fd = self.fd, .events = 0, .revents = 0 }};
        if (try std.posix.poll(&fds, 0) == 0) return false;
        const flags = fds[0].revents;
        if ((flags & std.posix.POLL.NVAL) != 0) return error.InvalidInput;
        if ((flags & std.posix.POLL.HUP) == 0) return false;
        self.input_closed = true;
        return true;
    }

    fn readCancelReady(self: *Reader, timeout_ms: u32, budget: usize) !usize {
        if (builtin.os.tag == .windows) {
            if (self.console_text.pos < self.console_text.len) return self.console_text.drain(try self.cancelSpace());
            const started = GetTickCount64();
            while (true) {
                if (try self.consoleInputReady()) {
                    _ = try self.cancelSpace();
                    const count = self.readConsoleWindows() catch |err| switch (err) {
                        error.WouldBlock => 0,
                        else => return err,
                    };
                    if (count != 0) return count;
                }
                if (GetTickCount64() -% started >= timeout_ms) return 0;
                Sleep(1);
            }
        }
        var fds = [_]std.posix.pollfd{.{ .fd = self.fd, .events = std.posix.POLL.IN, .revents = 0 }};
        if (try std.posix.poll(&fds, @intCast(timeout_ms)) == 0) return 0;
        // A disconnected terminal cannot authorize more queued work.
        const events = fds[0].revents;
        if ((events & std.posix.POLL.NVAL) != 0) return error.InvalidInput;
        if ((events & std.posix.POLL.HUP) != 0) return read_eof;
        if ((events & std.posix.POLL.ERR) != 0) return error.InputOutput;
        if ((events & std.posix.POLL.IN) == 0) return 0;
        const dest = try self.cancelSpace();
        return self.readPolled(events, dest[0..@min(dest.len, budget)]) catch |err| switch (err) {
            error.WouldBlock => 0,
            else => return err,
        };
    }

    fn cancelBuffered(self: *Reader, allow_lone_esc: bool) bool {
        const bytes = self.buffer()[0..self.len];
        var scan = self.cancel_scan orelse self.cursor();
        defer self.cancel_scan = scan;
        while (scan.pos < bytes.len) {
            if (scan.in_paste) {
                const chunk = pasteChunk(bytes[scan.pos..]);
                scan.pos += chunk.len;
                if (!chunk.done) return false;
                scan.pos += paste_end.len;
                scan.in_paste = false;
                continue;
            }
            skipDiscardedCsi(&scan, bytes);
            const start = scan.pos;
            const remove_from = scan.abandoned;
            scan.abandoned = null;
            const ev = parseKey(&scan, bytes[start..]) orelse blk: {
                if (scan.in_paste) continue;
                if (!allow_lone_esc or bytes.len - start != 1 or bytes[start] != 0x1b) {
                    scan.abandoned = remove_from;
                    return false;
                }
                scan.pos += 1;
                break :blk Event{ .key = .esc };
            };
            self.noteFocus(&scan);
            if (scan.abandoned != null) {
                // Several partial controls may be interrupted in succession.
                scan.abandoned = remove_from orelse start;
                continue;
            }
            if (ev == .key and (ev.key == .esc or ev.key == .ctrl_c)) {
                const first = remove_from orelse start;
                const size = scan.pos - first;
                std.mem.copyForwards(u8, bytes[first .. self.len - size], bytes[scan.pos..]);
                self.len -= size;
                scan.pos = first;
                if (first == 0) self.discard_csi = false;
                self.esc_since_ns = null;
                self.console_escape_pending = false;
                return true;
            }
        }
        return false;
    }

    /// Includes an undecided Escape, a split CSI sequence and the tail
    /// of a console input batch. Deliver these to the current keyboard owner.
    pub fn hasBufferedInput(self: *const Reader) bool {
        if (self.pos < self.len or self.in_paste or self.discard_csi) return true;
        if (builtin.os.tag == .windows) {
            return self.console_text.pos < self.console_text.len or self.console_text.high != null;
        }
        return false;
    }

    /// An Enter just beyond a full input window is still typeahead. Preserve
    /// it for the current keyboard owner before a confirmation or handoff.
    pub fn voiceTypeahead(self: *Reader) !bool {
        if (self.hasBufferedInput() or self.input_closed) return true;
        self.compact();
        const count = try self.readCancelReady(0, self.buf.len);
        if (count == read_eof) {
            self.input_closed = true;
            return true;
        }
        self.len += count;
        return self.hasBufferedInput();
    }

    /// Read next input event. May block up to VTIME (100ms).
    pub fn next(self: *Reader) Event {
        return self.nextWithRead(readReady);
    }

    /// Watch the geometry used for the current frame, including while an owner
    /// or peer question has the keyboard. Return the observed size with its event.
    pub fn nextSized(self: *Reader, w: usize, h: usize) Event {
        self.viewport = .{ .w = w, .h = h };
        defer self.viewport = null;
        if (self.observeResize()) |size| return .{ .resize = size };
        return self.next();
    }

    fn observeResize(self: *Reader) ?term.Size {
        const frame = self.viewport orelse return null;
        if (builtin.os.tag == .windows) {
            // Coalesce window events during a drag. Some hosts resize without
            // a record, so also check once per ordinary idle interval.
            const interval: u64 = if (self.resize_pending) 16 else default_wait_ms;
            const now = GetTickCount64();
            if (self.last_size_check_ms) |last| if (now -% last < interval) return null;
            self.last_size_check_ms = now;
            self.resize_pending = false;
        } else if (!term.pollResize()) return null;
        const actual = term.size(self.draw_fd orelse std.Io.File.stdout().handle) orelse return null;
        return if (actual.w != frame.w or actual.h != frame.h) actual else null;
    }

    fn nextWithRead(self: *Reader, comptime read_ready: anytype) Event {
        self.cancel_scan = null;
        if (self.input_closed) return .err;
        if (!self.in_paste) {
            if (self.takeLoneEscape()) |ev| return ev;
        }
        if (self.parseOne()) |ev| return ev;

        var read_bytes: usize = 0;
        while (true) {
            self.compact();
            self.wait_ms = self.escapeWaitMs();
            const n = read_ready(self) catch |err| {
                if (err == error.WouldBlock) return self.onReadTimeout();
                return .err;
            };
            if (n == read_eof) self.input_closed = true;
            if (n == 0 or self.input_closed) {
                if (self.in_paste) {
                    self.appendPaste(self.buffer()[self.pos..self.len]) catch return .err;
                    self.pos = self.len;
                    self.in_paste = false;
                    if (self.paste_len != 0) return .{ .paste = self.pasteText() };
                }
                const last = self.onReadTimeout();
                return if (self.input_closed and last == .none) .err else last;
            }
            if (n == read_notify) return .notify;
            if (n == read_resize) return .{ .resize = self.viewport.? };
            if (n == read_paste) return .{ .paste = self.pasteText() };
            const expired_escape = if (!self.in_paste and self.esc_since_ns != null) self.takeLoneEscape() else null;
            self.len += n;
            if (expired_escape) |event| return event;

            if (self.parseOne()) |event| return event;
            if (!self.in_paste) return .none;
            // Let the outer loop service turn events during a sustained paste without
            // running its idle/spinner draw after every 256-byte input fragment.
            read_bytes += n;
            if (read_bytes >= 16 * 1024) {
                if (builtin.os.tag == .windows) {
                    var sockets: [2]WsaPollFd = undefined;
                    if (self.pollWakeWindows(self.wakeSockets(&sockets), 0) catch return .err) {
                        self.pipe_after_notify = true;
                        return .notify;
                    }
                }
                return .none;
            }
            if (self.observeResize()) |size| return .{ .resize = size };
        }
    }

    /// Pi's escape timeout (pi-tui/dist/stdin-buffer.js:24, :335): a lone ESC
    /// is flushed after 10 ms whatever else stdin delivers, because the timer
    /// is armed when the byte arrives and not restarted by later input.
    const escape_timeout_ns: u64 = 10 * std.time.ns_per_ms;

    fn nowNs() u64 {
        return @intCast(std.Io.Clock.now(.awake, iog.get()).nanoseconds);
    }

    /// Turn a buffered lone ESC into the Esc key once the window has passed.
    /// Without this the byte waits for a read timeout, and a streaming turn's
    /// wake socket returns from every poll before one can happen, so the first
    /// Esc of a running turn was swallowed (UX-38).
    fn takeLoneEscape(self: *Reader) ?Event {
        const lone = self.pos < self.len and self.len - self.pos == 1 and self.buffer()[self.pos] == 0x1b;
        if (!lone) {
            self.esc_since_ns = null;
            return null;
        }
        const now = nowNs();
        const since = self.esc_since_ns orelse {
            self.esc_since_ns = now;
            return null;
        };
        if (now -% since < escape_timeout_ns) return null;
        self.pos += 1;
        self.esc_since_ns = null;
        return .{ .key = .esc };
    }

    /// How long a read may wait before the pending ESC has to be decided. The
    /// read itself has to wake for the timer, so it is bounded by what is left
    /// of the escape window.
    fn escapeWaitMs(self: *Reader) u32 {
        const base = self.wait_override_ms orelse default_wait_ms;
        const since = self.esc_since_ns orelse return base;
        const elapsed = nowNs() -% since;
        if (elapsed >= escape_timeout_ns) return 1;
        const left_ns = escape_timeout_ns - elapsed;
        const left_ms: u32 = @intCast(@divTrunc(left_ns, std.time.ns_per_ms));
        return @min(@max(left_ms, 1), base);
    }

    const default_wait_ms: u32 = 100;

    fn onReadTimeout(self: *Reader) Event {
        // Only a single pending ESC becomes a key after the ambiguity window.
        // Incomplete terminal sequences remain buffered for their continuation.
        if (!self.in_paste and self.pos < self.len and self.len - self.pos == 1 and self.buffer()[self.pos] == 0x1b) {
            self.pos += 1;
            self.esc_since_ns = null;
            return .{ .key = .esc };
        }
        return .none;
    }

    const read_notify = std.math.maxInt(usize);
    /// Windows only: `readReadyWindows` took a paste out of the console queue
    /// and left the text in `paste_buf` (UX-08).
    const read_paste = std.math.maxInt(usize) - 1;
    const read_resize = std.math.maxInt(usize) - 2;
    const read_eof = std.math.maxInt(usize) - 3;

    fn readReady(self: *Reader) !usize {
        if (builtin.os.tag == .windows) {
            return self.readReadyWindows();
        }

        var fds: [3]std.posix.pollfd = undefined;
        var n_fds: usize = 0;

        const stdin_idx = n_fds;
        fds[n_fds] = .{
            .fd = self.fd,
            .events = std.posix.POLL.IN,
            .revents = 0,
        };
        n_fds += 1;

        var notify_a_idx: ?usize = null;
        if (self.notify_fd_a) |fd| {
            notify_a_idx = n_fds;
            fds[n_fds] = .{
                .fd = fd,
                .events = std.posix.POLL.IN,
                .revents = 0,
            };
            n_fds += 1;
        }

        var notify_b_idx: ?usize = null;
        if (self.notify_fd_b) |fd| {
            notify_b_idx = n_fds;
            fds[n_fds] = .{
                .fd = fd,
                .events = std.posix.POLL.IN,
                .revents = 0,
            };
            n_fds += 1;
        }

        const ready = try std.posix.poll(fds[0..n_fds], @intCast(self.wait_ms));
        if (ready == 0) return error.WouldBlock;

        // A hot worker must not keep the UI alive after the terminal closes.
        const input = fds[stdin_idx].revents;
        if (pollEnded(input)) return self.readPolled(input, self.buffer()[self.len..]);
        if (notify_a_idx) |idx| {
            if (self.takeWake(&self.notify_fd_a, fds[idx].revents)) return read_notify;
        }
        if (notify_b_idx) |idx| {
            if (self.takeWake(&self.notify_fd_b, fds[idx].revents)) return read_notify;
        }
        if ((input & std.posix.POLL.IN) != 0) return self.readPolled(input, self.buffer()[self.len..]);
        return error.WouldBlock;
    }

    fn pollEnded(events: i16) bool {
        const poll = std.posix.POLL;
        return (events & (poll.HUP | poll.ERR | poll.NVAL)) != 0;
    }

    // With VMIN=0, a direct timed read can return zero while the terminal
    // is idle. Poll first. Once readable, drain bytes before reporting EOF.
    fn readPolled(self: *Reader, events: i16, dest: []u8) !usize {
        const poll = std.posix.POLL;
        if ((events & poll.NVAL) != 0) return error.InvalidInput;
        if ((events & poll.IN) == 0) return if ((events & poll.HUP) != 0) read_eof else error.InputOutput;
        if (dest.len == 0) return error.TypeaheadFull;
        const count = std.posix.read(self.fd, dest) catch |err| {
            if ((events & poll.HUP) != 0 and (err == error.InputOutput or err == error.WouldBlock)) return read_eof;
            return err;
        };
        return if (count == 0) read_eof else count;
    }

    fn takeWake(self: *Reader, watched: *?std.posix.fd_t, events: i16) bool {
        const fd = watched.* orelse return false;
        if (pollEnded(events)) {
            // The owner closes its descriptor. Deliver one final notification
            // and stop polling the permanently ready descriptor.
            watched.* = null;
            return true;
        }
        if ((events & std.posix.POLL.IN) == 0) return false;
        self.drainNotify(fd);
        return true;
    }

    fn drainNotify(self: *Reader, fd: std.posix.fd_t) void {
        _ = self;
        if (builtin.os.tag == .windows) {
            // Notify channels are wake_pair loopback sockets on windows.
            wake_pair.drain(fd);
            return;
        }
        var scratch: [64]u8 = undefined;
        while (true) {
            const n = std.posix.read(fd, &scratch) catch |err| switch (err) {
                error.WouldBlock => return,
                else => return,
            };
            if (n == 0) return;
            if (n < scratch.len) return;
        }
    }

    /// Windows: WSAPoll accepts sockets only and the console stdin HANDLE
    /// cannot be polled, so only the notify wake sockets are polled here and
    /// console reads are gated on peeked records that produce bytes. ReadFile
    /// remains the fallback for redirected pipe and file handles.
    const WsaPollFd = extern struct { fd: std.posix.fd_t, events: i16, revents: i16 };
    const ConsoleInputRecord = extern struct {
        event_type: u16,
        _pad: u16 = 0,
        event: extern union {
            key: extern struct {
                key_down: i32 = 0,
                repeat_count: u16 = 1,
                virtual_key_code: u16 = 0,
                virtual_scan_code: u16 = 0,
                unicode_char: u16 = 0,
                control_key_state: u32 = 0,
            },
            raw: [16]u8,
        },
    };
    comptime {
        if (@sizeOf(ConsoleInputRecord) != 20 or @alignOf(ConsoleInputRecord) != 4) @compileError("INPUT_RECORD ABI must be 20 bytes aligned to 4");
    }
    extern "kernel32" fn ReadFile(hFile: std.os.windows.HANDLE, lpBuffer: [*]u8, nNumberOfBytesToRead: std.os.windows.DWORD, lpNumberOfBytesRead: *std.os.windows.DWORD, lpOverlapped: ?*anyopaque) callconv(.winapi) c_int;
    extern "kernel32" fn PeekNamedPipe(hNamedPipe: std.os.windows.HANDLE, lpBuffer: ?[*]u8, nBufferSize: std.os.windows.DWORD, lpBytesRead: ?*std.os.windows.DWORD, lpTotalBytesAvail: ?*std.os.windows.DWORD, lpBytesLeftThisMessage: ?*std.os.windows.DWORD) callconv(.winapi) c_int;
    extern "kernel32" fn GetConsoleMode(hConsoleHandle: std.os.windows.HANDLE, lpMode: *std.os.windows.DWORD) callconv(.winapi) c_int;
    extern "kernel32" fn GetNumberOfConsoleInputEvents(hConsoleInput: std.os.windows.HANDLE, lpcNumberOfEvents: *std.os.windows.DWORD) callconv(.winapi) c_int;
    extern "kernel32" fn PeekConsoleInputW(hConsoleInput: std.os.windows.HANDLE, lpBuffer: [*]ConsoleInputRecord, nLength: std.os.windows.DWORD, lpNumberOfEventsRead: *std.os.windows.DWORD) callconv(.winapi) c_int;
    extern "kernel32" fn GetTickCount64() callconv(.winapi) u64;
    extern "ws2_32" fn WSAGetLastError() callconv(.winapi) c_int;
    extern "kernel32" fn Sleep(dwMilliseconds: std.os.windows.DWORD) callconv(.winapi) void;

    extern "ws2_32" fn WSAPoll(fdArray: [*]WsaPollFd, fds: u32, timeout: i32) callconv(.winapi) c_int;
    extern "ws2_32" fn WSACreateEvent() callconv(.winapi) ?std.os.windows.HANDLE;
    extern "ws2_32" fn WSACloseEvent(event: std.os.windows.HANDLE) callconv(.winapi) c_int;
    extern "ws2_32" fn WSAEventSelect(fd: std.posix.fd_t, event: ?std.os.windows.HANDLE, mask: i32) callconv(.winapi) c_int;
    extern "kernel32" fn WaitForMultipleObjects(count: u32, handles: [*]const std.os.windows.HANDLE, wait_all: i32, timeout_ms: u32) callconv(.winapi) u32;
    const POLL_IN: i16 = 0x0300;

    extern "kernel32" fn GetEnvironmentVariableA(lpName: ?[*:0]const u8, lpBuffer: [*]u8, nSize: std.os.windows.DWORD) callconv(.winapi) std.os.windows.DWORD;
    extern "kernel32" fn CreateFileA(lpFileName: ?[*:0]const u8, dwDesiredAccess: std.os.windows.DWORD, dwShareMode: std.os.windows.DWORD, lpSecurityAttributes: ?*anyopaque, dwCreationDisposition: std.os.windows.DWORD, dwFlagsAndAttributes: std.os.windows.DWORD, hTemplateFile: ?*anyopaque) std.os.windows.HANDLE;
    extern "kernel32" fn WriteFile(hFile: std.os.windows.HANDLE, lpBuffer: [*]const u8, nNumberOfBytesToWrite: std.os.windows.DWORD, lpNumberOfBytesWritten: *std.os.windows.DWORD, lpOverlapped: ?*anyopaque) std.os.windows.BOOL;
    var trace_checked = false;
    var trace_on = false;
    var trace_level: u8 = 1;
    var trace_file: ?std.os.windows.HANDLE = null;

    // Trace to a file, never stderr: the TUI draws VT frames on stdout and
    // stderr writes into the same console shred them mid-frame. Append-only
    // writes to %TEMP%\\pz-input-trace.log are safe from any thread.
    fn traceFile() ?std.os.windows.HANDLE {
        if (trace_file) |h| return h;
        var tbuf: [260]u8 = undefined;
        const tn = GetEnvironmentVariableA("TEMP", &tbuf, tbuf.len);
        if (tn == 0 or tn >= tbuf.len - 32) return null;
        var pbuf: [300]u8 = undefined;
        const path = std.fmt.bufPrint(&pbuf, "{s}\\pz-input-trace.log\x00", .{tbuf[0..tn]}) catch return null;
        const path_z: [*:0]const u8 = @ptrCast(path.ptr);
        const GENERIC_WRITE: std.os.windows.DWORD = 0x40000000;
        const FILE_SHARE_READ: std.os.windows.DWORD = 0x1;
        const OPEN_ALWAYS: std.os.windows.DWORD = 4;
        const FILE_ATTRIBUTE_NORMAL: std.os.windows.DWORD = 0x80;
        const h = CreateFileA(path_z, GENERIC_WRITE, FILE_SHARE_READ, null, OPEN_ALWAYS, FILE_ATTRIBUTE_NORMAL, null);
        if (h == std.os.windows.INVALID_HANDLE_VALUE) return null;
        trace_file = h;
        return h;
    }

    fn traceInput(comptime fmt: []const u8, args: anytype) void {
        if (!trace_checked) {
            trace_checked = true;
            var buf: [8]u8 = undefined;
            const n = GetEnvironmentVariableA("PZ_INPUT_DEBUG", &buf, buf.len);
            if (n > 0 and n < buf.len) {
                trace_on = true;
                if (n >= 1 and buf[0] >= '2' and buf[0] <= '9') trace_level = buf[0] - '0';
            }
        }
        if (!trace_on) return;
        var msg: [512]u8 = undefined;
        const line = std.fmt.bufPrint(&msg, "[pz-in] " ++ fmt ++ "\r\n", args) catch return;
        const h = traceFile() orelse return;
        var written: std.os.windows.DWORD = 0;
        _ = WriteFile(h, line.ptr, @intCast(line.len), &written, null);
    }

    // The wake-pair sockets are already nonblocking. Scope FD_READ registration
    // to this read, including early keyboard returns and partial setup failures.
    const ConsoleWait = struct {
        handles: [3]std.os.windows.HANDLE = undefined,
        registered: usize = 0,

        fn register(self: *ConsoleWait, sockets: []const WsaPollFd) !void {
            for (sockets) |socket| {
                const event = WSACreateEvent() orelse return error.ReadFailed;
                if (WSAEventSelect(socket.fd, event, 1) != 0) {
                    _ = WSACloseEvent(event);
                    return error.ReadFailed;
                }
                self.handles[self.registered] = event;
                self.registered += 1;
            }
        }

        fn deinit(self: *ConsoleWait, sockets: []const WsaPollFd) void {
            for (sockets[0..self.registered], self.handles[0..self.registered]) |socket, event| {
                _ = WSAEventSelect(socket.fd, null, 0);
                _ = WSACloseEvent(event);
            }
        }

        fn wait(self: *ConsoleWait, console: ?std.os.windows.HANDLE, timeout_ms: u32) !?usize {
            var count = self.registered;
            if (console) |handle| {
                self.handles[count] = handle;
                count += 1;
            }
            // An incomplete cooked line may exclude the console from this wait.
            // Standalone readers then have no other handle to signal completion.
            if (count == 0) {
                Sleep(timeout_ms);
                return null;
            }
            const result = WaitForMultipleObjects(@intCast(count), &self.handles, 0, timeout_ms);
            if (result < self.registered) return result;
            if (result == 258 or result < count) return null; // timeout or console input
            return error.ReadFailed;
        }
    };

    fn wakeSockets(self: *Reader, fds: *[2]WsaPollFd) []WsaPollFd {
        var count: usize = 0;
        for ([_]?std.posix.fd_t{ self.notify_fd_a, self.notify_fd_b }) |maybe_fd| {
            const fd = maybe_fd orelse continue;
            fds[count] = .{ .fd = wake_pair.asSocket(fd), .events = POLL_IN, .revents = 0 };
            count += 1;
        }

        return fds[0..count];
    }

    fn pollWakeWindows(self: *Reader, fds: []WsaPollFd, timeout: i32) !bool {
        if (fds.len == 0) return false;
        const ready = WSAPoll(fds.ptr, @intCast(fds.len), timeout);
        if (ready < 0) {
            traceInput("in: socket poll failed: {d}", .{WSAGetLastError()});
            return error.ReadFailed;
        }
        if (ready == 0) return false;
        traceInput("in: poll-event rc={d}", .{ready});
        for (fds) |watched| {
            if ((watched.revents & POLL_IN) != 0) {
                self.drainNotify(wake_pair.asFd(watched.fd));
                return true;
            }
        }
        return error.ReadFailed;
    }

    fn readReadyWindows(self: *Reader) !usize {
        const pending = self.console_text.drain(self.buf[self.len..]);
        if (pending != 0) return pending;
        if (trace_on and trace_level >= 2) traceInput("in: poll-enter fds_a={x} fds_b={x}", .{ @intFromPtr(self.notify_fd_a orelse null), @intFromPtr(self.notify_fd_b orelse null) });
        var sockets: [2]WsaPollFd = undefined;
        const fds = self.wakeSockets(&sockets);
        var mode: std.os.windows.DWORD = 0;
        const console = GetConsoleMode(self.fd, &mode) != 0;
        var wait: ConsoleWait = .{};
        defer wait.deinit(fds);
        const started = GetTickCount64();
        while (true) {
            if (console and try self.consoleInputReady()) {
                if (try self.consolePasteReady()) return read_paste;
                return self.readConsoleWindows();
            }
            if (self.resize_pending) {
                if (self.observeResize()) |size| {
                    self.viewport = size;
                    return read_resize;
                }
            }
            if (console) {
                const remaining: u32 = @intCast(self.wait_ms -| (GetTickCount64() -% started));
                if (wait.registered < fds.len) try wait.register(fds);
                const can_wait = try self.prepareConsoleWait(mode);
                // An incomplete cooked line or untranslated record must remain
                // queued. Its already-signaled handle cannot wake for the next key.
                var timeout = if (can_wait) remaining else @min(remaining, 8);
                if (self.resize_pending) timeout = @min(timeout, 16);
                if (try wait.wait(if (can_wait) self.fd else null, timeout)) |index| {
                    if (try self.consoleInputReady()) continue;
                    self.drainNotify(fds[index].fd);
                    return read_notify;
                }
                if (remaining == 0) return error.WouldBlock;
                continue;
            }
            // A failed peek (file or closed pipe) belongs to ReadFile.
            var available: std.os.windows.DWORD = 0;
            const read_pipe = fds.len == 0 or PeekNamedPipe(self.fd, null, 0, null, &available, null) == 0 or available != 0;
            if (read_pipe and (fds.len == 0 or self.pipe_after_notify)) {
                self.pipe_after_notify = false;
                return readFdWindows(self.fd, self.buf[self.len..]);
            }
            const remaining = self.wait_ms -| (GetTickCount64() -% started);
            const timeout: i32 = if (read_pipe) 0 else @intCast(@min(remaining, 8));
            if (try self.pollWakeWindows(fds, timeout)) {
                self.pipe_after_notify = true;
                return read_notify;
            }
            if (read_pipe) return readFdWindows(self.fd, self.buf[self.len..]);
            if (remaining == 0) return error.WouldBlock;
        }
    }

    fn consoleCharactersPending(records: []const ConsoleInputRecord, mode: u32) bool {
        for (records) |record| {
            if (record.event_type != 1) continue;
            const key = record.event.key;
            if (key.repeat_count == 0) continue;
            // Alt+numpad commits its completed character on Alt key-up.
            if (key.key_down == 0 and !(key.virtual_key_code == 0x12 and key.unicode_char != 0)) continue;
            // Cooked reads complete only after Enter, even with text queued.
            if ((mode & 0x0002) != 0) {
                if (key.unicode_char == '\r') return true;
                continue;
            }
            if (key.unicode_char != 0) {
                // Processed Ctrl+C is handled by the console, not ReadFile.
                if ((mode & 0x0001) != 0 and key.unicode_char == 3) continue;
                return true;
            }
            if ((mode & 0x0200) == 0) continue; // ENABLE_VIRTUAL_TERMINAL_INPUT
            // The console translates these Unicode-less key-downs to VT
            // sequences. Modifiers and other non-character keys stay queued.
            switch (key.virtual_key_code) {
                0x21...0x28, 0x2d, 0x2e, 0x70...0x7b => return true,
                else => {},
            }
        }
        return false;
    }

    fn escapeRelease(record: ConsoleInputRecord) bool {
        if (record.event_type != 1) return false;
        const key = record.event.key;
        return key.key_down == 0 and key.virtual_key_code == 0x1b and key.unicode_char == 0x1b and key.control_key_state & 0x1f == 0;
    }

    fn awaitsConsoleRelease(self: *Reader) bool {
        const at = self.cancel_scan orelse self.cursor();
        return self.console_escape_pending and !at.in_paste and self.len - at.pos == 1 and self.buffer()[at.pos] == 0x1b;
    }

    fn canEncodeConsoleEscape(self: *const Reader) bool {
        if (builtin.os.tag == .windows and self.console_text.high != null) return false;
        // During cancellation polling a physical Escape can interrupt an
        // unfinished control. Inside a paste it must remain a literal byte.
        if (self.cancel_scan) |scan| return !scan.in_paste;
        return self.len == 0 and !self.in_paste and !self.discard_csi;
    }

    // ReadConsoleW removes keyboard metadata. Stop at a possible physical
    // Escape before a bulk read can merge its release with later text. Only
    // count raw, unmodified Unicode records as guaranteed UTF-16 output.
    fn planConsoleRead(self: *Reader, records: []const ConsoleInputRecord, mode: u32) bool {
        if ((mode & 0x0002) != 0) return consoleCharactersPending(records, mode);
        if (records.len != 0 and self.awaitsConsoleRelease() and escapeRelease(records[0])) {
            self.pending_console_release = true;
            return true;
        }
        var prefix: u32 = 0;
        var uncertain = false;
        for (records, 0..) |record, i| {
            if (record.event_type != 1) continue;
            const key = record.event.key;
            if (key.key_down == 0) {
                if (key.virtual_key_code == 0x12 and key.unicode_char != 0) uncertain = true;
                continue;
            }
            if (key.unicode_char == 0x1b and key.repeat_count == 1 and key.control_key_state & 0x1f == 0 and
                (key.virtual_key_code == 0 or key.virtual_key_code == 0x1b))
            {
                const released = i + 1 < records.len and escapeRelease(records[i + 1]);
                if (released or i + 1 == records.len) {
                    self.released_console_escape = released and prefix == 0 and !uncertain and self.canEncodeConsoleEscape();
                    break;
                }
                // The next record is already queued ahead of any matching
                // release. Keep complete Alt chords and VT sequences together.
            }
            if (key.virtual_key_code == 0 and key.control_key_state == 0 and key.repeat_count != 0 and
                key.unicode_char != 0 and !(key.unicode_char == 3 and (mode & 1) != 0))
            {
                prefix += 1;
                if (prefix == ConsoleText.batch) break;
            } else uncertain = true;
        }
        // One unit is safe even when an unknown key has its own VT translation.
        self.console_read_units = @max(1, prefix);
        return consoleCharactersPending(records, mode);
    }

    fn consoleInputReady(self: *Reader) !bool {
        self.console_read_units = ConsoleText.batch;
        self.pending_console_release = false;
        self.released_console_escape = false;
        var mode: std.os.windows.DWORD = 0;
        const handle: std.os.windows.HANDLE = @ptrFromInt(@intFromPtr(self.fd));
        if (GetConsoleMode(handle, &mode) == 0) return false;
        var pending: std.os.windows.DWORD = 0;
        if (GetNumberOfConsoleInputEvents(handle, &pending) == 0) return error.ReadFailed;
        if (pending == 0) return false;
        var local: [64]ConsoleInputRecord = undefined;
        // A large paste normally starts with a readable key. Only inspect a
        // whole backlog when the stack-sized prefix cannot establish readiness.
        var first: u32 = 0;
        if (pending > local.len) {
            if (PeekConsoleInputW(handle, &local, local.len, &first) == 0) return error.ReadFailed;
            if (first == 0) return false;
            self.noteConsoleFocus(local[0..first]);
            if (local[0].event_type != 0x0004 and consoleCharactersPending(local[0..first], mode)) {
                return self.planConsoleRead(local[0..first], mode);
            }
        }
        const records = if (pending <= local.len) local[0..pending] else try std.heap.page_allocator.alloc(ConsoleInputRecord, pending);
        defer if (pending > local.len) std.heap.page_allocator.free(records);
        var count: std.os.windows.DWORD = 0;
        if (PeekConsoleInputW(handle, records.ptr, pending, &count) == 0) return error.ReadFailed;
        self.noteConsoleFocus(records[0..count]);
        var leading_resize: u32 = 0;
        if (self.viewport != null) {
            // ReadFile ignores window events. Retire a leading run so a long
            // drag cannot leave the same records in every subsequent peek.
            while (leading_resize < count and records[leading_resize].event_type == 0x0004) leading_resize += 1;
            if (leading_resize != 0) {
                var consumed: u32 = 0;
                if (ReadConsoleInputW(handle, records.ptr, leading_resize, &consumed) == 0 or consumed == 0) return error.ReadFailed;
                leading_resize = consumed;
                self.resize_pending = true;
            }
        }
        const queued = records[leading_resize..count];
        return self.planConsoleRead(queued, mode);
    }

    // A console handle stays signaled even for records that ReadFile ignores.
    // Retire raw non-text records before waiting. Leave partial cooked input
    // and unfamiliar keys in place for the console's own translation.
    fn prepareConsoleWait(self: *Reader, mode: u32) !bool {
        var records: [64]ConsoleInputRecord = undefined;
        var count: u32 = 0;
        if (PeekConsoleInputW(self.fd, &records, records.len, &count) == 0) return error.ReadFailed;
        if (count == 0) return true;
        self.noteConsoleFocus(records[0..count]);
        if ((mode & 0x0002) != 0) return false;
        var discard: u32 = 0;
        for (records[0..count]) |record| {
            if (self.awaitsConsoleRelease() and escapeRelease(record)) break;
            if (record.event_type == 1) {
                const key = record.event.key;
                // Alt-numpad can complete a Unicode character on Alt key-up.
                if (key.key_down == 0 and key.virtual_key_code == 0x12 and key.unicode_char != 0) break;
                if (key.key_down != 0) switch (key.virtual_key_code) {
                    0x10...0x12, 0x14, 0x5b, 0x5c, 0x90, 0x91, 0xa0...0xa5 => if (key.unicode_char != 0) break,
                    else => break,
                };
            } else if (record.event_type == 0x0004) self.resize_pending = true;
            discard += 1;
        }
        if (discard == 0) return (self.awaitsConsoleRelease() and escapeRelease(records[0])) or consoleCharactersPending(records[0..count], mode);
        var consumed: u32 = 0;
        if (ReadConsoleInputW(self.fd, &records, discard, &consumed) == 0 or consumed == 0) return error.ReadFailed;
        return true;
    }

    /// Windows has no bracketed paste markers when the console pastes into the
    /// input buffer: the paste arrives as a burst of character key records. Pi
    /// only hides a paste that is over 10 lines or over 1000 characters, so a
    /// burst that big is a paste worth recognising; a shorter burst is typing
    /// and stays characters. `out` receives the text, or null when these
    /// records are not a paste.
    const PasteSpan = struct {
        records: usize = 0,
        text_len: usize = 0,

        fn append(self: *PasteSpan, out: ?[]u8, cp: u21, count: u16) !void {
            if (count == 0) return;
            var encoded: [4]u8 = undefined;
            const n = try std.unicode.utf8Encode(cp, &encoded);
            const end = try std.math.add(usize, self.text_len, @as(usize, n) * count);
            if (out) |buf| {
                if (end > buf.len) return error.NoSpaceLeft;
                const dst = buf[self.text_len..end];
                if (n == 1) {
                    @memset(dst, encoded[0]);
                } else {
                    for (0..count) |i| @memcpy(dst[i * n ..][0..n], encoded[0..n]);
                }
            }
            self.text_len = end;
        }
    };

    const ConsoleKey = @TypeOf(@as(ConsoleInputRecord, undefined).event.key);

    fn characterKey(record: ConsoleInputRecord) ?ConsoleKey {
        if (record.event_type != 1) return null;
        const key = record.event.key;
        if (key.key_down == 0 or key.repeat_count == 0 or key.unicode_char == 0) return null;
        return key;
    }

    fn consolePasteTerminator(records: []const ConsoleInputRecord) bool {
        const marker = "\x1b[201~";
        if (records.len < marker.len) return false;
        for (marker, records[0..marker.len]) |byte, record| {
            const key = characterKey(record) orelse return false;
            if (key.unicode_char != byte or key.repeat_count != 1) return false;
        }
        return true;
    }

    /// Measure without an output buffer, then decode that same peek into exact
    /// storage before consuming any records. Key repeats are UTF-16 units in
    /// queue order; even a small record batch can expand beyond the inline buffer.
    fn consolePasteSpan(records: []const ConsoleInputRecord, out: ?[]u8) !?PasteSpan {
        var span: PasteSpan = .{};
        var units: usize = 0;
        var lines: usize = 1;
        while (span.records < records.len) {
            const key = characterKey(records[span.records]) orelse break;
            const unit = key.unicode_char;
            // An escape sequence or Ctrl-key after a burst is the next input
            // event. A leading bracketed paste belongs to the byte reader.
            if (unit < 0x20 and unit != '\t' and unit != '\r' and unit != '\n' or unit == 0x7f) {
                if (unit == 0x1b and span.records != 0 and consolePasteTerminator(records[span.records..]))
                    span.records += "\x1b[201~".len;
                break;
            }
            if (unit >= 0xd800 and unit <= 0xdbff) {
                // Leave a trailing high surrogate queued to join a later low.
                if (span.records + 1 == records.len) break;
                const following = characterKey(records[span.records + 1]) orelse break;
                if (following.unicode_char >= 0xdc00 and following.unicode_char <= 0xdfff) {
                    const cp: u21 = 0x10000 + ((@as(u21, unit) - 0xd800) << 10) + (following.unicode_char - 0xdc00);
                    try span.append(out, 0xfffd, key.repeat_count - 1);
                    try span.append(out, cp, 1);
                    try span.append(out, 0xfffd, following.repeat_count - 1);
                    units +|= @as(usize, key.repeat_count) + following.repeat_count;
                    span.records += 2;
                    continue;
                }
            }
            const cp: u21 = if (unit >= 0xd800 and unit <= 0xdfff) 0xfffd else unit;
            try span.append(out, cp, key.repeat_count);
            if (unit == '\r' or unit == '\n') lines +|= key.repeat_count;
            units +|= key.repeat_count;
            span.records += 1;
        }
        return if (lines > 10 or units > 1000) span else null;
    }

    extern "kernel32" fn ReadConsoleInputW(hConsoleInput: std.os.windows.HANDLE, lpBuffer: [*]ConsoleInputRecord, nLength: std.os.windows.DWORD, lpNumberOfEventsRead: *std.os.windows.DWORD) callconv(.winapi) c_int;

    /// Windows: take a paste out of the console queue, when the pending
    /// records hold one, so the editor sees the same `.paste` event a POSIX
    /// bracketed paste produces.
    fn consolePasteReady(self: *Reader) !bool {
        if (self.in_paste or self.discard_csi or self.pos < self.len or self.console_text.high != null) return false;
        const handle: std.os.windows.HANDLE = @ptrFromInt(@intFromPtr(self.fd));
        var mode: std.os.windows.DWORD = 0;
        if (GetConsoleMode(handle, &mode) == 0) return false;
        var pending: std.os.windows.DWORD = 0;
        if (GetNumberOfConsoleInputEvents(handle, &pending) == 0) return error.ReadFailed;
        if (pending == 0) return false;
        var local: [256]ConsoleInputRecord = undefined;
        const records = if (pending <= local.len) local[0..pending] else try std.heap.page_allocator.alloc(ConsoleInputRecord, pending);
        defer if (pending > local.len) std.heap.page_allocator.free(records);
        var count: std.os.windows.DWORD = 0;
        if (PeekConsoleInputW(handle, records.ptr, pending, &count) == 0) return error.ReadFailed;
        const span = try consolePasteSpan(records[0..count], null) orelse return false;
        const out = try self.pasteStorage(span.text_len);
        _ = try consolePasteSpan(records[0..count], out);
        var left = span.records;
        while (left > 0) {
            var scratch: [64]ConsoleInputRecord = undefined;
            const want: std.os.windows.DWORD = @intCast(@min(left, scratch.len));
            var got: std.os.windows.DWORD = 0;
            if (ReadConsoleInputW(handle, &scratch, want, &got) == 0) return error.ReadFailed;
            if (got == 0 or got > want) return error.ReadFailed;
            left -= got;
        }
        self.paste_len = span.text_len;
        return true;
    }

    /// A wide console read is independent of the console's shared input code
    /// page. Keep its UTF-8 tail when a cancellation scan or parser has only
    /// one byte free, and join UTF-16 pairs across native reads.
    const ConsoleText = struct {
        const batch = 128;
        bytes: [batch * 3 + 3]u8 = undefined, // one replacement for a carried high surrogate
        pos: usize = 0,
        len: usize = 0,
        high: ?u16 = null,

        fn append(self: *ConsoleText, cp: u21) void {
            self.len += std.unicode.utf8Encode(cp, self.bytes[self.len..]) catch unreachable;
        }

        fn decode(self: *ConsoleText, units: []const u16) void {
            std.debug.assert(self.pos == self.len and units.len <= batch);
            self.pos = 0;
            self.len = 0;
            for (units) |unit| {
                if (self.high) |hi| {
                    self.high = null;
                    if (unit >= 0xdc00 and unit <= 0xdfff) {
                        self.append(0x10000 + ((@as(u21, hi) - 0xd800) << 10) + (unit - 0xdc00));
                        continue;
                    }
                    self.append(0xfffd);
                }
                if (unit >= 0xd800 and unit <= 0xdbff) {
                    self.high = unit;
                } else self.append(if (unit >= 0xdc00 and unit <= 0xdfff) 0xfffd else unit);
            }
            if (units.len == 0 and self.high != null) {
                self.high = null;
                self.append(0xfffd);
            }
        }

        fn drain(self: *ConsoleText, out: []u8) usize {
            const count = @min(out.len, self.len - self.pos);
            @memcpy(out[0..count], self.bytes[self.pos..][0..count]);
            self.pos += count;
            return count;
        }
    };

    extern "kernel32" fn ReadConsoleW(std.os.windows.HANDLE, [*]u16, u32, *u32, ?*anyopaque) callconv(.winapi) c_int;

    fn readConsoleWindows(self: *Reader) !usize {
        var units: [ConsoleText.batch]u16 = undefined;
        var count: u32 = 0;
        const dest = self.buffer()[self.len..];
        if (self.pending_console_release) {
            // The key-down was returned by an earlier ReadConsoleW. Complete
            // its CSI-u encoding while the matching key-up is still observable,
            // even if no follow-up character has arrived to wake ReadConsoleW.
            var record: [1]ConsoleInputRecord = undefined;
            if (ReadConsoleInputW(self.fd, &record, 1, &count) == 0 or count != 1) return error.ReadFailed;
            const suffix = "[27u";
            @memcpy(dest[0..suffix.len], suffix);
            self.console_escape_pending = false;
            self.esc_since_ns = null;
            return suffix.len;
        }
        const explicit_escape = self.released_console_escape;
        const want: u32 = if (explicit_escape or self.console_text.high != null) 1 else self.console_read_units;
        if (ReadConsoleW(self.fd, &units, want, &count, null) == 0) return error.ReadFailed;
        traceInput("in: ReadConsoleW completed units={d}", .{count});
        self.console_escape_pending = count == 1 and units[0] == 0x1b and !explicit_escape and self.canEncodeConsoleEscape();
        if (explicit_escape and count == 1 and units[0] == 0x1b) {
            // Use the same explicit Escape encoding understood by both the
            // editor and cancellation scanner. Keep later characters queued.
            const encoded = "\x1b[27u";
            @memcpy(dest[0..encoded.len], encoded);
            return encoded.len;
        }
        self.console_text.decode(units[0..count]);
        const n = self.console_text.drain(dest);
        // A split surrogate alone consumed input but produced no bytes. Zero
        // is reserved for EOF in nextWithRead.
        if (n == 0 and count != 0) return error.WouldBlock;
        return n;
    }

    fn readFdWindows(fd: std.posix.fd_t, buf: []u8) !usize {
        var n_read: std.os.windows.DWORD = 0;
        const h: std.os.windows.HANDLE = @ptrFromInt(@intFromPtr(fd));
        traceInput("in: ReadFile blocking on h={x}", .{@intFromPtr(h)});
        const rc = ReadFile(h, buf.ptr, @intCast(buf.len), &n_read, null);
        const failure = if (rc == 0) std.os.windows.GetLastError() else .SUCCESS;
        traceInput("in: ReadFile ret rc={d} n={d}", .{ rc, @as(usize, n_read) });
        return switch (failure) {
            .SUCCESS => if (n_read == 0) read_eof else n_read,
            .HANDLE_EOF, .BROKEN_PIPE => read_eof,
            else => error.ReadFailed,
        };
    }

    fn appendPaste(self: *Reader, bytes: []const u8) !void {
        if (bytes.len == 0) return;
        const storage = try self.pasteStorage(try std.math.add(usize, self.paste_len, bytes.len));
        @memcpy(storage[self.paste_len..], bytes);
        self.paste_len = storage.len;
    }

    const paste_end = "\x1b[201~";

    /// Both the editor and the cancellation scan must leave a partial
    /// terminator in the buffer for the next read.
    fn pasteChunk(data: []const u8) struct { len: usize, done: bool } {
        if (std.mem.indexOf(u8, data, paste_end)) |end| return .{ .len = end, .done = true };
        var keep = @min(data.len, paste_end.len - 1);
        while (keep > 0 and !std.mem.endsWith(u8, data, paste_end[0..keep])) keep -= 1;
        return .{ .len = data.len - keep, .done = false };
    }

    fn accumulatePaste(self: *Reader) ?Event {
        const data = self.buffer()[self.pos..self.len];
        const chunk = pasteChunk(data);
        self.appendPaste(data[0..chunk.len]) catch return .err;
        self.pos += chunk.len;
        if (!chunk.done) return null;
        self.pos += paste_end.len;
        self.in_paste = false;
        return .{ .paste = self.pasteText() };
    }

    fn compact(self: *Reader) void {
        const rem = self.len - self.pos;
        if (self.typeahead.len != 0 and rem <= self.buf.len) {
            @memcpy(self.buf[0..rem], self.typeahead[self.pos..self.len]);
            std.heap.page_allocator.free(self.typeahead);
            self.typeahead = &.{};
        } else if (self.pos != 0 and rem != 0) {
            const bytes = self.buffer();
            std.mem.copyForwards(u8, bytes[0..rem], bytes[self.pos..self.len]);
        }
        if (self.pos != 0) self.cancel_scan = null;
        self.len = rem;
        self.pos = 0;
    }

    fn parseOne(self: *Reader) ?Event {
        if (!self.in_paste) {
            const bytes = self.buffer()[0..self.len];
            var at = self.cursor();
            skipDiscardedCsi(&at, bytes);
            const event = parseKey(&at, bytes[at.pos..]);
            self.noteFocus(&at);
            if (event) |ev| if (ev == .key) {
                self.focus.typed = true;
            };
            self.pos = at.pos;
            self.discard_csi = at.discard_csi;
            if (!at.in_paste) return event;
            self.in_paste = true;
            self.paste_len = 0;
        }
        return self.accumulatePaste();
    }

    fn skipDiscardedCsi(self: *Cursor, bytes: []const u8) void {
        // An overlong CSI is still one control sequence. Discard its parameters
        // through the final byte, or let a new escape/control interrupt it.
        if (self.discard_csi and self.abandoned == null) self.abandoned = self.pos;
        while (self.discard_csi and self.pos < bytes.len) {
            const byte = bytes[self.pos];
            if (byte >= 0x20 and byte <= 0x3f) {
                self.pos += 1;
                continue;
            }
            if (byte >= 0x40 and byte <= 0x7e) self.pos += 1;
            if (!interruptsKey(byte)) self.abandoned = null;
            self.discard_csi = false;
        }
    }

    fn interruptsKey(byte: u8) bool {
        return byte == 0x1b or byte == 0x03;
    }

    fn parseKey(self: *Cursor, data: []const u8) ?Event {
        if (data.len == 0) return null;

        return sw: switch (data[0]) {
            0x1b => {
                // ESC sequences
                if (data.len < 2) break :sw null; // incomplete
                // Leave an interrupt for the next token. An Escape can
                // also introduce another key or a bracketed paste.
                if (data.len > 2 and (data[1] == '[' or data[1] == 'O') and interruptsKey(data[2]))
                    break :sw self.abandon(2);
                // Windows VT and classic terminals encode Alt as an ESC prefix.
                // Uppercase here can mean Alt+Shift and must not start capture
                // or change the permission mode.
                if (std.ascii.isLower(data[1])) {
                    if (altKey(data[1])) |key| {
                        self.pos += 2;
                        break :sw .{ .key = key };
                    }
                }
                switch (data[1]) {
                    '[' => break :sw parseCsi(self, data[0..@min(data.len, key_window)]),
                    'O' => break :sw parseSS3(self, data),
                    0x10 => {
                        self.pos += 2;
                        break :sw .{ .key = .ctrl_alt_p };
                    },
                    '\r', '\n' => {
                        self.pos += 2;
                        break :sw .{ .key = .alt_enter };
                    },
                    // Legacy Alt+Backspace arrives as ESC DEL or ESC BS.
                    // Consume both bytes so the cancel scan never sees Escape.
                    0x7f, 0x08 => {
                        self.pos += 2;
                        break :sw .{ .key = .ctrl_w };
                    },
                    'b' => {
                        self.pos += 2;
                        break :sw .{ .key = .alt_b };
                    },
                    'f' => {
                        self.pos += 2;
                        break :sw .{ .key = .alt_f };
                    },
                    'd' => {
                        self.pos += 2;
                        break :sw .{ .key = .alt_d };
                    },
                    'y' => {
                        self.pos += 2;
                        break :sw .{ .key = .alt_y };
                    },
                    'q' => {
                        // Alt+Q: restore the queued messages to the editor.
                        // The Windows table binds it there, because Alt+Up is
                        // the POSIX chord (pi: src/core/keybindings.ts:142-145).
                        self.pos += 2;
                        break :sw .{ .key = .alt_q };
                    },
                    'z' => {
                        // Alt+Z: undo. pi binds it on WSL (pi:
                        // src/core/keybindings.ts:96-99).
                        self.pos += 2;
                        break :sw .{ .key = .alt_z };
                    },
                    'p' => {
                        // Alt+P: reverse model cycle. Windows Terminal sends
                        // alt keys ESC-prefixed, and it has no way to report
                        // Shift+Ctrl+P (pi binds alt+p on Windows for the same
                        // reason). Decoded as its own event so the editor and
                        // any open overlay cannot swallow it.
                        self.pos += 2;
                        break :sw .model_prev;
                    },
                    'r' => {
                        // §6 R-12: Alt+R, the settings flow's reset beside
                        // Ctrl+R (`body.ts:378`: `matchesKey(data, "ctrl+r") ||
                        // matchesKey(data, "alt+r")`). Windows Terminal sends
                        // the Alt form ESC-prefixed.
                        self.pos += 2;
                        break :sw .{ .key = .alt_r };
                    },
                    'v' => {
                        // Alt+V: paste the clipboard image. Windows Terminal
                        // takes Ctrl+V for its own paste, so the image paste
                        // needs the alt variant there.
                        self.pos += 2;
                        break :sw .{ .key = .alt_v };
                    },
                    else => {
                        self.pos += 1;
                        break :sw .{ .key = .esc };
                    },
                }
            },
            0x01 => {
                self.pos += 1;
                break :sw .{ .key = .ctrl_a };
            },
            0x0e => {
                // Ctrl+N: pi's `app.session.toggleNamedFilter`
                // (`pi-coding-agent/dist/core/keybindings.js`).
                self.pos += 1;
                break :sw .{ .key = .ctrl_n };
            },
            0x03 => {
                self.pos += 1;
                break :sw .{ .key = .ctrl_c };
            },
            0x04 => {
                self.pos += 1;
                break :sw .{ .key = .ctrl_d };
            },
            0x05 => {
                self.pos += 1;
                break :sw .{ .key = .ctrl_e };
            },
            0x07 => {
                self.pos += 1;
                break :sw .{ .key = .ctrl_g };
            },
            0x0a => {
                self.pos += 1;
                break :sw .{ .key = .ctrl_j };
            },
            0x0b => {
                self.pos += 1;
                break :sw .{ .key = .ctrl_k };
            },
            0x0c => {
                self.pos += 1;
                break :sw .{ .key = .ctrl_l };
            },
            0x0f => {
                self.pos += 1;
                break :sw .{ .key = .ctrl_o };
            },
            0x10 => {
                // Ctrl+P: cycle to the next model. Decoded as its own event so it
                // is not swallowed by the editor or an open overlay, which both
                // consume .key first. The kitty letter form ("ESC [ 112 ; 5 u")
                // still maps to the ctrl_p key and is unchanged below.
                self.pos += 1;
                // A terminal that cannot report Shift+Ctrl+letter sends the bare
                // control code, so Ctrl+P and Shift+Ctrl+P look the same and the
                // reverse cycle is unreachable (KEY-01). The native modifier
                // state tells them apart. It is only read when this byte is the
                // only one pending, so the console key record it answers for is
                // this very key.
                if (data.len == 1 and native_modifiers.shiftHeld(native_modifiers.read())) {
                    break :sw .model_prev;
                }
                break :sw .model_next;
            },
            0x11 => {
                // Ctrl+Q: queue a follow-up message. The Windows binding -
                // Alt+Enter does not survive the ConPTY key mapping.
                self.pos += 1;
                break :sw .{ .key = .ctrl_q };
            },
            0x14 => {
                self.pos += 1;
                break :sw .{ .key = .ctrl_t };
            },
            0x15 => {
                self.pos += 1;
                break :sw .{ .key = .ctrl_u };
            },
            0x16 => {
                self.pos += 1;
                break :sw .{ .key = .ctrl_v };
            },
            0x17 => {
                self.pos += 1;
                break :sw .{ .key = .ctrl_w };
            },
            0x19 => {
                self.pos += 1;
                break :sw .{ .key = .ctrl_y };
            },
            0x1a => {
                self.pos += 1;
                break :sw .{ .key = .ctrl_z };
            },
            0x1d => {
                self.pos += 1;
                break :sw .{ .key = .ctrl_close_bracket };
            },
            '\r' => {
                self.pos += 1;
                // Skip CR+LF pair
                if (data.len > 1 and data[1] == '\n')
                    self.pos += 1;
                break :sw .{ .key = .enter };
            },
            0x7f, 0x08 => {
                self.pos += 1;
                break :sw .{ .key = .backspace };
            },
            0x09 => {
                self.pos += 1;
                break :sw .{ .key = .tab };
            },
            0x06 => {
                // Ctrl+F: search the transcript. The Windows table binds it
                // there, because Ctrl+Shift+F needs a Kitty terminal (pi-tui
                // keybindings.ts: "tui.altScreen.search").
                self.pos += 1;
                break :sw .{ .key = .ctrl_f };
            },
            0x18 => {
                // Ctrl+X: copy the message to the clipboard (pi:
                // src/core/keybindings.ts:126-135).
                self.pos += 1;
                break :sw .{ .key = .ctrl_x };
            },
            0x1f => { // Ctrl+Minus (Pi undo)
                self.pos += 1;
                break :sw .{ .key = .ctrl_z };
            },
            0x00, 0x02, 0x1c, 0x1e => {
                // Other control chars — ignore
                self.pos += 1;
                break :sw @as(?Event, .none);
            },
            0x12 => {
                // §6 R-12: Ctrl+R, the `pi-blackhole` settings flow's "reset the
                // focused row" (`body.ts:378`). A terminal without the Kitty
                // keyboard protocol can send it: it is a bare C0 byte. The session
                // selector reads it as pi's `app.session.rename` (UX-12).
                // At the composer the same key searches prompt history.
                self.pos += 1;
                break :sw .{ .key = .ctrl_r };
            },
            0x13 => {
                // §6 R-12: Ctrl+S, the settings flow's save (`body.ts:371`),
                // a bare C0 byte on a plain terminal. The session selector reads it
                // as pi's `app.session.toggleSort` (UX-12); terminals with XOFF
                // flow control eat it.
                self.pos += 1;
                break :sw .{ .key = .ctrl_s };
            },
            else => |b| {
                // UTF-8 character
                const seq_len = std.unicode.utf8ByteSequenceLength(b) catch {
                    self.pos += 1;
                    break :sw @as(?Event, .none);
                };
                for (data[1..@min(data.len, seq_len)], 1..) |byte, i| {
                    if (interruptsKey(byte)) break :sw self.abandon(i);
                    if (byte & 0xc0 != 0x80) {
                        self.pos += i;
                        break :sw @as(?Event, .none);
                    }
                }
                if (data.len < seq_len) break :sw null; // incomplete
                const cp = std.unicode.utf8Decode(data[0..seq_len]) catch {
                    self.pos += 1;
                    break :sw @as(?Event, .none);
                };
                self.pos += seq_len;
                break :sw .{ .key = .{ .char = cp } };
            },
        };
    }

    fn parseCsi(self: *Cursor, data: []const u8) ?Event {
        if (data.len < 3) return null; // need at least ESC [ X

        return sw: switch (data[2]) {
            '<' => {
                // SGR mouse reports can split anywhere in the numeric fields.
                var i: usize = 3;
                while (i < data.len and (std.ascii.isDigit(data[i]) or data[i] == ';')) i += 1;
                if (i == data.len) {
                    if (data.len < key_window) break :sw null;
                    self.discard_csi = true;
                    break :sw self.abandon(data.len);
                }
                if (interruptsKey(data[i])) break :sw self.abandon(i);
                if (mouse.parse(data[0 .. i + 1])) |r| {
                    self.pos += r.len;
                    break :sw .{ .mouse = r.ev };
                }
                // A complete but invalid SGR report is one discarded event.
                // Do not leak its coordinates into the next editor draft.
                self.pos += if (data[i] == 'M' or data[i] == 'm') i + 1 else 2;
                break :sw @as(?Event, .none); // malformed
            },
            'A' => {
                self.pos += 3;
                break :sw .{ .key = .up };
            },
            'B' => {
                self.pos += 3;
                break :sw .{ .key = .down };
            },
            'Z' => {
                self.pos += 3;
                break :sw .{ .key = .shift_tab };
            },
            'C' => {
                self.pos += 3;
                break :sw .{ .key = .right };
            },
            'D' => {
                self.pos += 3;
                break :sw .{ .key = .left };
            },
            'H' => {
                self.pos += 3;
                break :sw .{ .key = .home };
            },
            'F' => {
                self.pos += 3;
                break :sw .{ .key = .end };
            },
            // The terminal came to the front, or went. State, not input.
            'I', 'O' => {
                self.focus = data[2] == 'I';
                self.pos += 3;
                break :sw @as(?Event, .none);
            },
            // Param bytes (digits, semicolons, intermediate) — scan for final byte
            '0'...'9', ';', '?', ' '...'/' => {
                // Bracketed paste: ESC [ 200 ~
                if (data[2] == '2' and data.len >= 6 and std.mem.eql(u8, data[3..6], "00~")) {
                    self.pos += 6;
                    self.in_paste = true;
                    break :sw null;
                }
                var i: usize = 2;
                while (i < data.len) : (i += 1) {
                    if (interruptsKey(data[i])) break :sw self.abandon(i);
                    if (data[i] >= 0x40 and data[i] <= 0x7e) {
                        i += 1;
                        const seq = data[2..i];
                        // The answer to `Focus.query`: the mode is on, or always on.
                        self.focus_reports = std.mem.eql(u8, seq, "?1004;1$y") or std.mem.eql(u8, seq, "?1004;3$y");
                        const ev = mapCsiParam(seq);
                        self.pos += i;
                        break :sw ev;
                    }
                }
                if (data.len == key_window) {
                    self.discard_csi = true;
                    break :sw self.abandon(data.len);
                }
                break :sw null; // incomplete
            },
            else => {
                // Unknown CSI final byte
                self.pos += 3;
                break :sw @as(?Event, .none);
            },
        };
    }

    fn parseSS3(self: *Cursor, data: []const u8) ?Event {
        if (data.len < 3) return null;
        const ev: Event = switch (data[2]) {
            'A' => .{ .key = .up },
            'B' => .{ .key = .down },
            'C' => .{ .key = .right },
            'D' => .{ .key = .left },
            'H' => .{ .key = .home },
            'F' => .{ .key = .end },
            else => .none,
        };
        self.pos += 3;
        return ev;
    }
};

const TestRead = struct {
    fn key(reader: *Reader) anyerror!usize {
        reader.buf[reader.len] = 'z';
        return 1;
    }

    fn upWithKey(reader: *Reader) anyerror!usize {
        @memcpy(reader.buf[reader.len..][0..2], "Ay");
        return 2;
    }

    fn timeout(_: *Reader) anyerror!usize {
        return error.WouldBlock;
    }

    fn zero(_: *Reader) anyerror!usize {
        return 0;
    }

    fn notify(_: *Reader) anyerror!usize {
        return Reader.read_notify;
    }

    fn fail(_: *Reader) anyerror!usize {
        return error.ReadFailed;
    }
};

test "resize wake returns the sampled dimensions before the following cursor key" {
    const Sample = struct {
        fn resize(reader: *Reader) anyerror!usize {
            reader.viewport = .{ .w = 42, .h = 12 };
            return Reader.read_resize;
        }
    };
    var reader = Reader.init(invalid_test_fd);
    const event = reader.nextWithRead(Sample.resize);
    try std.testing.expect(event == .resize);
    try std.testing.expectEqual(@as(usize, 42), event.resize.w);
    try std.testing.expectEqual(@as(usize, 12), event.resize.h);
    reader.inject("\x1b[D");
    try expectKey(reader.nextWithRead(TestRead.timeout), .left);
}

test "Plan shortcut decodes terminal and extended Ctrl Alt P encodings" {
    for ([_][]const u8{ "\x1b\x10", "\x1b[16;7u", "\x1b[112;7u", "\x1b[80;7u", "\x1b[27;7;16~", "\x1b[27;7;112~" }) |bytes| {
        var reader = Reader.init(invalid_test_fd);
        reader.inject(bytes);
        const event = reader.parseOne() orelse return error.MissingPlanShortcut;
        try expectKey(event, .ctrl_alt_p);
    }
}

test "session-undo: Reader next emits a pending lone Escape on WouldBlock" {
    const OhSnap = @import("ohsnap");
    const oh = OhSnap{};
    var reader = Reader.init(invalid_test_fd);
    reader.inject("x\x1b");
    try expectKey(reader.nextWithRead(TestRead.timeout), .{ .char = 'x' });
    const escape = reader.nextWithRead(TestRead.timeout);
    try expectKey(escape, .esc);
    const after = reader.nextWithRead(TestRead.timeout);
    try expectKey(reader.nextWithRead(TestRead.key), .{ .char = 'z' });
    try std.testing.expect(reader.nextWithRead(TestRead.timeout) == .none);
    var trace: [96]u8 = undefined;
    const summary = try std.fmt.bufPrint(&trace, "escape={any} after={s} remaining={d}", .{
        escape == .key and escape.key == .esc, @tagName(after), reader.len - reader.pos,
    });
    try oh.snap(@src(),
        \\[]u8
        \\  "escape=true after=none remaining=0"
    ).expectEqual(summary);
}

test "session-undo: Reader next timeout retains partial sequences and their continuations" {
    const OhSnap = @import("ohsnap");
    const oh = OhSnap{};
    const fragments = [_][]const u8{ "\x1b[", "\x1b[1;", "\x1bO", "\x1b[20" };
    var held: usize = 0;
    var intact = true;
    for (fragments) |fragment| {
        var reader = Reader.init(invalid_test_fd);
        reader.inject(fragment);
        held += @intFromBool(reader.nextWithRead(TestRead.timeout) == .none);
        intact = intact and std.mem.eql(u8, fragment, reader.buf[reader.pos..reader.len]);
        intact = intact and reader.nextWithRead(TestRead.zero) == .none;
        intact = intact and std.mem.eql(u8, fragment, reader.buf[reader.pos..reader.len]);
    }
    var arrow = Reader.init(invalid_test_fd);
    arrow.inject("\x1b[");
    try std.testing.expect(arrow.nextWithRead(TestRead.timeout) == .none);
    arrow.inject("Ay");
    try expectKey(arrow.nextWithRead(TestRead.timeout), .up);
    try expectKey(arrow.nextWithRead(TestRead.timeout), .{ .char = 'y' });
    var ss3 = Reader.init(invalid_test_fd);
    ss3.inject("\x1bO");
    try std.testing.expect(ss3.nextWithRead(TestRead.timeout) == .none);
    try expectKey(ss3.nextWithRead(TestRead.upWithKey), .up);
    try expectKey(ss3.nextWithRead(TestRead.timeout), .{ .char = 'y' });
    try std.testing.expect(ss3.nextWithRead(TestRead.timeout) == .none);
    var paste = Reader.init(invalid_test_fd);
    paste.inject("\x1b[20");
    try std.testing.expect(paste.nextWithRead(TestRead.timeout) == .none);
    paste.inject("0~pasted\x03\x1b[201~z");
    const pasted = paste.nextWithRead(TestRead.timeout);
    if (pasted != .paste) return error.ExpectedPaste;
    try std.testing.expectEqualStrings("pasted\x03", pasted.paste);
    try expectKey(paste.nextWithRead(TestRead.timeout), .{ .char = 'z' });
    var trace: [96]u8 = undefined;
    const summary = try std.fmt.bufPrint(&trace, "held={d} intact={any} paste_complete={any} remaining={d}", .{
        held, intact, !paste.in_paste, paste.len - paste.pos,
    });
    try oh.snap(@src(),
        \\[]u8
        \\  "held=4 intact=true paste_complete=true remaining=0"
    ).expectEqual(summary);
}

test "session-undo: Reader next distinguishes timeout from notify and read failure" {
    const OhSnap = @import("ohsnap");
    const oh = OhSnap{};
    var zero = Reader.init(invalid_test_fd);
    zero.inject("\x1b");
    try expectKey(zero.nextWithRead(TestRead.zero), .esc);
    var wake = Reader.init(invalid_test_fd);
    wake.inject("\x1b");
    const notification = wake.nextWithRead(TestRead.notify);
    const wake_preserved = std.mem.eql(u8, wake.buf[wake.pos..wake.len], "\x1b");
    try expectKey(wake.nextWithRead(TestRead.timeout), .esc);
    var failed = Reader.init(invalid_test_fd);
    failed.inject("\x1b");
    const failure = failed.nextWithRead(TestRead.fail);
    var trace: [128]u8 = undefined;
    const summary = try std.fmt.bufPrint(&trace, "notify={s} wake_preserved={any} failure={s} failure_preserved={any}", .{
        @tagName(notification), wake_preserved, @tagName(failure), std.mem.eql(u8, failed.buf[failed.pos..failed.len], "\x1b"),
    });
    try oh.snap(@src(),
        \\[]u8
        \\  "notify=notify wake_preserved=true failure=err failure_preserved=true"
    ).expectEqual(summary);
}

test "UXR2-38 a lone Esc decodes while wakes keep arriving" {
    // pi-tui/dist/stdin-buffer.js:335 — `const timeoutMs = this.buffer === ESC ?
    // this.escapeTimeoutMs : this.timeoutMs;` with DEFAULT_ESCAPE_TIMEOUT_MS =
    // 10 (:24). That timer is armed when the ESC byte arrives and fires
    // whatever else stdin delivers in between, so a keypress is never held back
    // by a busy stream. pz only flushed a lone ESC on a read timeout, and a
    // streaming turn's wake socket returns before any timeout (UX-38).
    var reader = Reader.init(invalid_test_fd);
    reader.inject("\x1b");
    try std.testing.expect(reader.nextWithRead(TestRead.notify) == .notify);
    // Later provider deltas keep the read path busy; the Esc must still come out.
    iog.sleepNs(30 * std.time.ns_per_ms) catch {};
    try expectKey(reader.nextWithRead(TestRead.notify), .esc);
    try std.testing.expect(reader.nextWithRead(TestRead.notify) == .notify);
}

test "UXR2-38 a lone Esc from a Windows console record decodes while wakes keep arriving" {
    // The Windows console path differs in how the byte reaches the reader: a
    // key record is peeked (consoleCharactersPending), then ReadFile hands over
    // the 0x1b byte. The decoder that follows is the same one, so the escape
    // timer has to cover this path too (src/modes/tui/input.zig readReadyWindows).
    const esc_record = [_]Reader.ConsoleInputRecord{.{
        .event_type = 1,
        .event = .{ .key = .{ .key_down = 1, .repeat_count = 1, .unicode_char = 0x1b, .virtual_key_code = 0x1b } },
    }};
    try std.testing.expect(Reader.consoleCharactersPending(&esc_record, 0x0200));
    var reader = Reader.init(invalid_test_fd);
    reader.inject("\x1b");
    try std.testing.expect(reader.nextWithRead(TestRead.notify) == .notify);
    iog.sleepNs(30 * std.time.ns_per_ms) catch {};
    try expectKey(reader.nextWithRead(TestRead.notify), .esc);
}

test "session-undo: cancel polling preserves editor keys and terminal sequences" {
    var reader = Reader.init(invalid_test_fd);
    reader.inject("a\x1b[A\x1b");
    try std.testing.expect(reader.cancelBuffered(true));
    try std.testing.expect(!reader.cancelBuffered(true));
    try expectKey(reader.next(), .{ .char = 'a' });
    try expectKey(reader.next(), .up);
    reader.inject("\x1b[200~pasted\x1b\x1b[201~");
    try std.testing.expect(!reader.cancelBuffered(true));
    var partial = Reader.init(invalid_test_fd);
    partial.inject("\x1b[200~unfinished");
    try std.testing.expect(!partial.cancelBuffered(true));
    try std.testing.expectEqualStrings("\x1b[200~unfinished", partial.buf[0..partial.len]);
}

test "session-undo: cancellation waits for split escape and preserves later editor keys" {
    const OhSnap = @import("ohsnap");
    const oh = OhSnap{};
    var reader = Reader.init(invalid_test_fd);
    reader.inject("x\x1b");
    try std.testing.expect(!reader.cancelBuffered(false));
    reader.inject("[");
    try std.testing.expect(!reader.cancelBuffered(true));
    reader.inject("Az\x03y");
    const canceled = reader.cancelBuffered(false);
    try expectKey(reader.next(), .{ .char = 'x' });
    try expectKey(reader.next(), .up);
    try expectKey(reader.next(), .{ .char = 'z' });
    try expectKey(reader.next(), .{ .char = 'y' });
    var trace: [96]u8 = undefined;
    const summary = try std.fmt.bufPrint(&trace, "canceled={any} keys=x,up,z,y remaining={d}", .{ canceled, reader.len - reader.pos });
    try oh.snap(@src(),
        \\[]u8
        \\  "canceled=true keys=x,up,z,y remaining=0"
    ).expectEqual(summary);
}

test "session-undo: partial paste and embedded cancel bytes remain buffered" {
    const OhSnap = @import("ohsnap");
    const oh = OhSnap{};
    var reader = Reader.init(invalid_test_fd);
    reader.inject("\x1b[20");
    const partial = reader.cancelBuffered(true);
    reader.inject("0~pasted\x03\x1b");
    const paste = reader.cancelBuffered(true);
    var trace: [96]u8 = undefined;
    const summary = try std.fmt.bufPrint(&trace, "partial={any} paste={any} unchanged={any}", .{
        partial,
        paste,
        std.mem.eql(u8, reader.buf[0..reader.len], "\x1b[200~pasted\x03\x1b"),
    });
    try oh.snap(@src(),
        \\[]u8
        \\  "partial=false paste=false unchanged=true"
    ).expectEqual(summary);
}

test "PZZ cancel polling skips complete pastes and consumes one outside cancel at a time" {
    var reader = Reader.init(invalid_test_fd);
    defer reader.deinit();
    const body = "a\x03\x1b[27u\x1b[200~\x1b";
    reader.inject("x\x1b[200~" ++ body ++ "\x1b[201~\x1b[27uy\x1b[200~b\x03\x1b[201~\x03z");
    try std.testing.expect(try reader.pollCancel());
    try expectKey(reader.nextWithRead(TestRead.timeout), .{ .char = 'x' });
    try std.testing.expect(try reader.pollCancel());
    try std.testing.expect(!try reader.pollCancel());
    const first = reader.nextWithRead(TestRead.timeout);
    try std.testing.expect(first == .paste);
    try std.testing.expectEqualStrings(body, first.paste);
    try expectKey(reader.nextWithRead(TestRead.timeout), .{ .char = 'y' });
    const second = reader.nextWithRead(TestRead.timeout);
    try std.testing.expect(second == .paste);
    try std.testing.expectEqualStrings("b\x03", second.paste);
    try expectKey(reader.nextWithRead(TestRead.timeout), .{ .char = 'z' });
    try std.testing.expect(reader.nextWithRead(TestRead.timeout) == .none);
}

test "PZZ cancel polling continues a full input buffer through split keys and a lone Escape" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const pipe = try testPipe();
    defer _ = std.c.close(pipe[0]);
    defer _ = std.c.close(pipe[1]);
    var reader = Reader.init(pipe[0]);
    defer reader.deinit();
    const prefix: [255]u8 = @splat('x');
    reader.inject(&prefix);
    reader.inject("\x1b");
    try testWrite(pipe[1], "[A\xe7");
    try std.testing.expect(!try reader.pollCancel());
    try testWrite(pipe[1], "\x95\x8c\x1bO");
    try std.testing.expect(!try reader.pollCancel());
    try testWrite(pipe[1], "Dy\x1b");
    try std.testing.expect(try reader.pollCancel());
    for (prefix) |_| try expectKey(reader.nextWithRead(TestRead.timeout), .{ .char = 'x' });
    try expectKey(reader.nextWithRead(TestRead.timeout), .up);
    try expectKey(reader.nextWithRead(TestRead.timeout), .{ .char = '界' });
    try expectKey(reader.nextWithRead(TestRead.timeout), .left);
    try expectKey(reader.nextWithRead(TestRead.timeout), .{ .char = 'y' });
    try std.testing.expect(reader.nextWithRead(TestRead.timeout) == .none);
}

test "PZZ cancel polling resumes a streaming paste and ignores split terminator lookalikes" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const pipe = try testPipe();
    defer _ = std.c.close(pipe[0]);
    defer _ = std.c.close(pipe[1]);
    var reader = Reader.init(pipe[0]);
    defer reader.deinit();
    reader.inject("\x1b[200~start\x1b[20");
    try std.testing.expect(reader.nextWithRead(TestRead.notify) == .notify);
    const chunk: [768]u8 = @splat('q');
    try testWrite(pipe[1], "1X\x03\x1b[27u");
    try testWrite(pipe[1], &chunk);
    try testWrite(pipe[1], "\x1b[201");
    try std.testing.expect(!try reader.pollCancel());
    try testWrite(pipe[1], "~\x1b[2");
    try std.testing.expect(!try reader.pollCancel());
    try testWrite(pipe[1], "7uz");
    try std.testing.expect(try reader.pollCancel());
    const paste = reader.nextWithRead(TestRead.timeout);
    try std.testing.expect(paste == .paste);
    const prefix = "start\x1b[201X\x03\x1b[27u";
    try std.testing.expectEqual(prefix.len + chunk.len, paste.paste.len);
    try std.testing.expectEqualStrings(prefix, paste.paste[0..prefix.len]);
    try std.testing.expectEqualStrings(&chunk, paste.paste[prefix.len..]);
    try expectKey(reader.nextWithRead(TestRead.timeout), .{ .char = 'z' });
    try std.testing.expect(reader.nextWithRead(TestRead.timeout) == .none);
}

test "PZZ cancel polling reads queued Windows characters after a full paste fragment" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var reader = Reader.init(invalid_test_fd);
    defer reader.deinit();
    reader.inject("\x1b[200~");
    const chunk: [250]u8 = @splat('q');
    reader.inject(&chunk);
    reader.console_text.decode(&.{ 3, 27, '[', '2', '0', '1', '~', 3, '界' });
    try std.testing.expect(try reader.pollCancel());
    const paste = reader.nextWithRead(TestRead.timeout);
    try std.testing.expect(paste == .paste);
    try std.testing.expectEqual(chunk.len + 1, paste.paste.len);
    try std.testing.expectEqualStrings(&chunk, paste.paste[0..chunk.len]);
    try std.testing.expectEqual(@as(u8, 3), paste.paste[chunk.len]);
    try expectKey(reader.nextWithRead(TestRead.timeout), .{ .char = '界' });
}

test "PZZ cancel polling preserves model shortcuts ahead of a real cancel" {
    var reader = Reader.init(invalid_test_fd);
    defer reader.deinit();
    reader.inject("a\x10\x1b[112;6u\x03z");
    try std.testing.expect(try reader.pollCancel());
    try expectKey(reader.nextWithRead(TestRead.timeout), .{ .char = 'a' });
    try expectModelEvent(reader.nextWithRead(TestRead.timeout), .next);
    try expectKey(reader.nextWithRead(TestRead.timeout), .shift_ctrl_p);
    try expectKey(reader.nextWithRead(TestRead.timeout), .{ .char = 'z' });
}

test "PZZ cancel polling keeps a paste that interrupts an unfinished terminal sequence" {
    for ([_][]const u8{ "\x1b[", "\x1b[1;", "\x1bO" }) |fragment| {
        var reader = Reader.init(invalid_test_fd);
        defer reader.deinit();
        reader.inject(fragment);
        try std.testing.expect(!try reader.pollCancel());
        reader.inject("\x1b[200~a\x03\x1b[27u\x1b[201~");
        try std.testing.expect(!try reader.pollCancel());
        reader.inject("\x03z");
        try std.testing.expect(try reader.pollCancel());
        try std.testing.expect(reader.nextWithRead(TestRead.timeout) == .none);
        const paste = reader.nextWithRead(TestRead.timeout);
        try std.testing.expect(paste == .paste);
        try std.testing.expectEqualStrings("a\x03\x1b[27u", paste.paste);
        try expectKey(reader.nextWithRead(TestRead.timeout), .{ .char = 'z' });
    }
}

test "PZZ interrupted input ignores overflowing SGR records before a cancel" {
    var reader = Reader.init(invalid_test_fd);
    defer reader.deinit();
    reader.inject("a\x1b[<1;999999999999999999999999;2M\x03b");
    try std.testing.expect(try reader.pollCancel());
    try expectKey(reader.nextWithRead(TestRead.timeout), .{ .char = 'a' });
    try std.testing.expect(reader.nextWithRead(TestRead.timeout) == .none);
    try expectKey(reader.nextWithRead(TestRead.timeout), .{ .char = 'b' });
}

test "PZZ interrupted input recognizes Ctrl+C immediately after incomplete key bytes" {
    for ([_][]const u8{ "\x1b[", "\x1bO", "\x1b[1;", "\x1b[<", "\x1b[<64;2", "\xe7", "\xf0\x9f" }) |fragment| {
        var reader = Reader.init(invalid_test_fd);
        defer reader.deinit();
        reader.inject("x");
        reader.inject(fragment);
        try std.testing.expect(!try reader.pollCancel());
        reader.inject("\x03");
        try std.testing.expect(try reader.pollCancel());
        reader.inject("f");
        try expectKey(reader.nextWithRead(TestRead.timeout), .{ .char = 'x' });
        try expectKey(reader.nextWithRead(TestRead.timeout), .{ .char = 'f' });
        try std.testing.expect(reader.nextWithRead(TestRead.timeout) == .none);
    }
}

test "PZZ interrupted input never joins an abandoned control to text after cancellation" {
    for ([_][]const u8{ "\x1b[1;\x1b[27uf", "\x1bO\x1b[27uA", "\x1b[<0;\x03f", "\xe7\x03f" }, 0..) |bytes, i| {
        var reader = Reader.init(invalid_test_fd);
        defer reader.deinit();
        reader.inject("x\x1b[D");
        reader.inject(bytes);
        try std.testing.expect(try reader.pollCancel());
        try expectKey(reader.nextWithRead(TestRead.timeout), .{ .char = 'x' });
        try expectKey(reader.nextWithRead(TestRead.timeout), .left);
        try expectKey(reader.nextWithRead(TestRead.timeout), .{ .char = if (i == 1) 'A' else 'f' });
        try std.testing.expect(reader.nextWithRead(TestRead.timeout) == .none);
    }
}

test "PZZ interrupted input recognizes lone and split physical Escape after a fragment" {
    var release = repeatedConsoleKey(27, 1);
    release.event.key.key_down = 0;
    release.event.key.virtual_key_code = 27;
    for ([_][]const u8{ "\xf0", "\x1b[<", "\x1b[1;", "\x1bO" }) |fragment| {
        var reader = Reader.init(invalid_test_fd);
        defer reader.deinit();
        reader.inject(fragment);
        reader.inject("\x1b");
        try std.testing.expect(try reader.pollCancel());
        reader.inject(fragment);
        reader.inject("\x1b");
        reader.console_escape_pending = true;
        try std.testing.expect(!reader.cancelBuffered(false));
        try std.testing.expect(reader.planConsoleRead(&.{release}, 0));
        try std.testing.expect(reader.pending_console_release);
        reader.inject("[27uA");
        try std.testing.expect(try reader.pollCancel());
        try expectKey(reader.nextWithRead(TestRead.timeout), .{ .char = 'A' });
    }
}

test "PZZ interrupted input keeps paste content opaque even after an incomplete mouse sequence" {
    var reader = Reader.init(invalid_test_fd);
    defer reader.deinit();
    const body = "\x1b[\x03\x1bO\x03\x1b[<\x03\xf0\x1b[27u";
    reader.inject("\x1b[<12;\x1b[200~" ++ body ++ "\x1b[201~");
    try std.testing.expect(!try reader.pollCancel());
    reader.inject("\x1b[1;\x03f");
    try std.testing.expect(try reader.pollCancel());
    try std.testing.expect(reader.nextWithRead(TestRead.timeout) == .none);
    const paste = reader.nextWithRead(TestRead.timeout);
    try std.testing.expect(paste == .paste);
    try std.testing.expectEqualStrings(body, paste.paste);
    try expectKey(reader.nextWithRead(TestRead.timeout), .{ .char = 'f' });
}

test "PZZ interrupted input ends a discarded overlong CSI before the next letter" {
    var reader = Reader.init(invalid_test_fd);
    defer reader.deinit();
    @memcpy(reader.buf[0..2], "\x1b[");
    @memset(reader.buf[2..], '9');
    reader.len = reader.buf.len;
    try std.testing.expect(reader.nextWithRead(TestRead.timeout) == .none);
    reader.inject(";99\x03f");
    try std.testing.expect(try reader.pollCancel());
    try expectKey(reader.nextWithRead(TestRead.timeout), .{ .char = 'f' });
}

test "PZZ cancel polling leaves the next terminal bytes unread at the typeahead limit" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const pipe = try testPipe();
    defer _ = std.c.close(pipe[0]);
    defer _ = std.c.close(pipe[1]);
    var reader = Reader.init(pipe[0]);
    defer reader.deinit();
    const opener = "\x1b[200~";
    reader.typeahead = try std.heap.page_allocator.alloc(u8, Reader.max_typeahead);
    @memcpy(reader.typeahead[0..opener.len], opener);
    @memset(reader.typeahead[opener.len..], 'q');
    reader.len = reader.typeahead.len;
    try testWrite(pipe[1], "\x1b[201~\x03z");
    try std.testing.expectError(error.TypeaheadFull, reader.pollCancel());
    const paste = reader.next();
    try std.testing.expect(paste == .paste);
    try std.testing.expectEqual(Reader.max_typeahead - opener.len, paste.paste.len);
    try std.testing.expect(std.mem.allEqual(u8, paste.paste, 'q'));
    try std.testing.expect(try reader.pollCancel());
    try expectKey(reader.nextWithRead(TestRead.timeout), .{ .char = 'z' });
}

test "PZZ cancel polling recognizes a split Windows Escape release behind queued text" {
    var reader = Reader.init(invalid_test_fd);
    defer reader.deinit();
    reader.inject("queued\x1b");
    reader.console_escape_pending = true;
    try std.testing.expect(!reader.cancelBuffered(false));
    var release = repeatedConsoleKey(27, 1);
    release.event.key.key_down = 0;
    release.event.key.virtual_key_code = 27;
    try std.testing.expect(reader.planConsoleRead(&.{release}, 0));
    try std.testing.expect(reader.pending_console_release);
}

test "PZZ cancel polling distinguishes a Windows Escape after a partial control from pasted Escape" {
    const escape = repeatedConsoleKey(27, 1);
    var release = escape;
    release.event.key.key_down = 0;
    release.event.key.virtual_key_code = 27;
    const next = repeatedConsoleKey('f', 1);
    for ([_]struct { []const u8, bool }{
        .{ "queued\x1b[1;", true },
        .{ "\x1b[200~text", false },
        .{ "\x1b[200~text\x1b[201", false },
        .{ "\x1b[200~text\x1b[201~", true },
    }) |case| {
        var reader = Reader.init(invalid_test_fd);
        defer reader.deinit();
        reader.inject(case[0]);
        try std.testing.expect(!reader.cancelBuffered(false));
        try std.testing.expect(reader.planConsoleRead(&.{ escape, release, next }, 0));
        try std.testing.expectEqual(case[1], reader.released_console_escape);
    }
}

test "ux08 windows paste: a console record burst the size of a paste is one paste" {
    // conhost pastes by writing one character record per character; Enter is
    // '\r'. The text of a paste and the record burst are the same bytes.
    const Rec = Reader.ConsoleInputRecord;
    const key = struct {
        fn rec(cp: u16) Rec {
            return .{ .event_type = 1, .event = .{ .key = .{ .key_down = 1, .repeat_count = 1, .unicode_char = cp } } };
        }
        fn fill(buf: []Rec, text: []const u8) []Rec {
            var n: usize = 0;
            for (text) |b| {
                if (n == buf.len) break;
                buf[n] = rec(b);
                n += 1;
            }
            return buf[0..n];
        }
        /// A paste of `n` lines: "l0\rl1\r...\rl<n-1>", Enter between lines.
        fn lines(buf: []u8, n: usize) []const u8 {
            var w = std.Io.Writer.fixed(buf);
            for (0..n) |i| {
                if (i != 0) w.writeByte('\r') catch unreachable;
                w.print("l{d}", .{i}) catch unreachable;
            }
            return w.buffered();
        }
    };

    var text_buf: [1200]u8 = undefined;
    var text = std.Io.Writer.fixed(&text_buf);
    for (0..30) |i| try text.print("line{d:0>2}\r", .{i + 1});
    const pasted = text.buffered();

    var recs: [1200]Rec = undefined;
    var out: [2048]u8 = undefined;

    // `out` is one buffer, refilled by each probe: keep this run's text.
    var burst_copy: [1200]u8 = undefined;
    const burst = try Reader.consolePasteSpan(key.fill(&recs, pasted), &out);
    const burst_text = if (burst) |s| blk: {
        @memcpy(burst_copy[0..s.text_len], out[0..s.text_len]);
        break :blk burst_copy[0..s.text_len];
    } else "";
    const burst_records = if (burst) |s| s.records else 0;

    // Typing is not a burst big enough to hide.
    const typed = try Reader.consolePasteSpan(key.fill(&recs, "hello"), &out);

    // 10 lines is under pi's threshold, 11 is over.
    var ten_buf: [128]u8 = undefined;
    const ten_lines = try Reader.consolePasteSpan(key.fill(&recs, key.lines(&ten_buf, 10)), &out);
    var eleven_buf: [128]u8 = undefined;
    const eleven_lines = try Reader.consolePasteSpan(key.fill(&recs, key.lines(&eleven_buf, 11)), &out);

    // One line of 1001 characters is over pi's char threshold.
    var long_buf: [1001]u8 = undefined;
    @memset(&long_buf, 'x');
    const long_line = try Reader.consolePasteSpan(key.fill(&recs, &long_buf), &out);

    // A terminal that brackets the paste is left to the byte reader.
    var bracketed_buf: [1400]u8 = undefined;
    var bracketed = std.Io.Writer.fixed(&bracketed_buf);
    try bracketed.writeAll("\x1b[200~");
    try bracketed.writeAll(pasted);
    try bracketed.writeAll("\x1b[201~");
    const bracketed_span = try Reader.consolePasteSpan(key.fill(&recs, bracketed.buffered()), &out);

    // One paste burst: every record consumed, the paste text intact.
    try std.testing.expect(burst != null);
    try std.testing.expectEqual(pasted.len, burst_records);
    try std.testing.expectEqualStrings(pasted, burst_text);
    // Typing, a 10-line paste and a bracketed paste are not record bursts.
    try std.testing.expect(typed == null);
    try std.testing.expect(ten_lines == null);
    // 11 lines and a 1001-character line are.
    try std.testing.expect(eleven_lines != null);
    try std.testing.expect(long_line != null);
    try std.testing.expectEqual(@as(usize, 1001), if (long_line) |s| s.records else 0);
    try std.testing.expect(bracketed_span == null);
}

fn repeatedConsoleKey(cp: u16, repeats: u16) Reader.ConsoleInputRecord {
    return .{ .event_type = 1, .event = .{ .key = .{ .key_down = 1, .unicode_char = cp, .repeat_count = repeats } } };
}

test "released Escape is distinct from unframed Alt and VT characters" {
    const escape = repeatedConsoleKey(27, 1);
    var release = escape;
    release.event.key.key_down = 0;
    release.event.key.virtual_key_code = 27;
    const f = repeatedConsoleKey('f', 1);
    var reader = Reader.init(invalid_test_fd);
    try std.testing.expect(reader.planConsoleRead(&.{ escape, release, f }, 0));
    try std.testing.expect(reader.released_console_escape);
    for ([_][]const Reader.ConsoleInputRecord{ &.{ escape, f }, &.{ escape, repeatedConsoleKey('[', 1), f }, &.{escape} }) |batch| {
        reader.released_console_escape = false;
        try std.testing.expect(reader.planConsoleRead(batch, 0));
        try std.testing.expect(!reader.released_console_escape);
        try std.testing.expectEqual(batch.len, reader.console_read_units);
    }
    release.event.key.control_key_state = 2; // LEFT_ALT_PRESSED
    try std.testing.expect(reader.planConsoleRead(&.{ escape, release, f }, 0));
    try std.testing.expect(!reader.released_console_escape);
}

test "released Escape after Unicode prefix or across console reads" {
    const escape = repeatedConsoleKey(27, 1);
    var release = escape;
    release.event.key.key_down = 0;
    release.event.key.virtual_key_code = 27;
    var reader = Reader.init(invalid_test_fd);
    try std.testing.expect(reader.planConsoleRead(&.{
        repeatedConsoleKey(0x754c, 1), repeatedConsoleKey(0xd83d, 1), repeatedConsoleKey(0xde00, 1),
        escape,                        release,                       repeatedConsoleKey('f', 1),
    }, 0));
    try std.testing.expectEqual(@as(u32, 3), reader.console_read_units);
    try std.testing.expect(!reader.released_console_escape);
    reader.inject("\x1b");
    reader.console_escape_pending = true;
    try std.testing.expect(reader.planConsoleRead(&.{release}, 0));
    try std.testing.expect(reader.pending_console_release);
}

test "expired buffered Escape precedes text returned by a late read" {
    const slow = struct {
        fn read(reader: *Reader) !usize {
            reader.esc_since_ns = Reader.nowNs() -% Reader.escape_timeout_ns;
            reader.buf[reader.len] = 'f';
            return 1;
        }
    };
    var reader = Reader.init(invalid_test_fd);
    reader.inject("\x1b");
    try expectKey(reader.nextWithRead(slow.read), .esc);
    try expectKey(reader.parseOne().?, .{ .char = 'f' });
}

test "overlong CSI discards only its continuation and resumes normal input" {
    for ([_][]const u8{ ";999~k", ";999\x1b[Dk" }, 0..) |tail, i| {
        var reader = Reader.init(invalid_test_fd);
        @memcpy(reader.buf[0..2], "\x1b[");
        @memset(reader.buf[2..], '9');
        reader.len = reader.buf.len;
        try std.testing.expect(reader.parseOne().? == .none);
        reader.inject("99");
        try std.testing.expect(reader.parseOne() == null);
        reader.inject(tail);
        if (i == 1) try expectKey(reader.parseOne().?, .left);
        try expectKey(reader.parseOne().?, .{ .char = 'k' });
        try std.testing.expect(reader.parseOne() == null);
    }
}

test "Windows wide console staging joins split surrogates and bounds each UTF-8 batch" {
    var text: Reader.ConsoleText = .{};
    text.decode(&.{ 'A', 0xd83d });
    var one: [1]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 1), text.drain(&one));
    try std.testing.expectEqual(@as(u8, 'A'), one[0]);
    text.decode(&.{ 0xde03, '界', 0xd800 });
    for ("😃界") |byte| {
        try std.testing.expectEqual(@as(usize, 1), text.drain(&one));
        try std.testing.expectEqual(byte, one[0]);
    }
    const worst: [Reader.ConsoleText.batch]u16 = @splat('界');
    text.decode(&worst);
    try std.testing.expectEqual(text.bytes.len, text.len);
    try std.testing.expectEqualStrings("\u{fffd}界", text.bytes[0..6]);
    try std.testing.expectEqualStrings("界", text.bytes[text.len - 3 ..]);
}

test "Windows wide console staging supplies cancellation polling before new input" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var reader = Reader.init(invalid_test_fd);
    reader.console_text.decode(&.{ '界', 3, 'k' });
    try std.testing.expect(try reader.pollCancel());
    try expectKey(reader.next(), .{ .char = '界' });
    try expectKey(reader.next(), .{ .char = 'k' });
}

test "Windows pipe EOF completes a paste including its partial terminator" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const win = struct {
        extern "kernel32" fn CreatePipe(r: *std.os.windows.HANDLE, w: *std.os.windows.HANDLE, attrs: ?*anyopaque, size: u32) callconv(.winapi) c_int;
        extern "kernel32" fn CloseHandle(h: std.os.windows.HANDLE) callconv(.winapi) c_int;
    };
    var read: std.os.windows.HANDLE = undefined;
    var write: std.os.windows.HANDLE = undefined;
    if (win.CreatePipe(&read, &write, null, 0) == 0) return error.CreatePipeFailed;
    defer _ = win.CloseHandle(read);
    var closed = false;
    defer if (!closed) {
        _ = win.CloseHandle(write);
    };
    const data = "\x1b[200~界\x1b[20";
    var written: u32 = 0;
    try std.testing.expect(Reader.WriteFile(write, data, data.len, &written, null).toBool() and written == data.len);
    _ = win.CloseHandle(write);
    closed = true;
    var reader = Reader.init(read);
    defer reader.deinit();
    switch (reader.next()) {
        .paste => |bytes| try std.testing.expectEqualStrings("界\x1b[20", bytes),
        else => return error.ExpectedPasteAtEof,
    }
    try std.testing.expect(reader.next() == .err);
}

test "Windows console paste preserves expanded repeats at exact UTF-8 boundaries" {
    const recs = [_]Reader.ConsoleInputRecord{
        repeatedConsoleKey('x', 1001), repeatedConsoleKey(0xd83d, 1), repeatedConsoleKey(0xde03, 1),
        repeatedConsoleKey(0xe9, 2),   repeatedConsoleKey('\r', 2),   repeatedConsoleKey('z', 1),
    };
    var out: [1012]u8 = undefined;
    const span = try Reader.consolePasteSpan(&recs, &out) orelse return error.ExpectedPaste;
    try std.testing.expectEqual(recs.len, span.records);
    try std.testing.expectEqual(out.len, span.text_len);
    for (out[0..1001]) |b| try std.testing.expectEqual(@as(u8, 'x'), b);
    try std.testing.expectEqualStrings("😃éé\r\rz", out[1001..]);
}

test "Windows console paste keeps an oversized burst and its trailing newline together" {
    const recs = [_]Reader.ConsoleInputRecord{
        repeatedConsoleKey('a', 65535), repeatedConsoleKey('b', 8), repeatedConsoleKey('\r', 1),
        repeatedConsoleKey(0x1b, 1),    repeatedConsoleKey('[', 1),
    };
    const out = try std.testing.allocator.alloc(u8, 65544);
    defer std.testing.allocator.free(out);
    const span = try Reader.consolePasteSpan(&recs, out) orelse return error.ExpectedPaste;
    try std.testing.expectEqual(@as(usize, 3), span.records);
    try std.testing.expectEqual(out.len, span.text_len);
    try std.testing.expectEqualStrings("abbbbbbbb\r", out[65534..]);
}

test "Windows console paste measures before writing and rejects short storage" {
    var records: [1025]Reader.ConsoleInputRecord = undefined;
    @memset(&records, repeatedConsoleKey('x', 1));
    records[1024] = repeatedConsoleKey('\r', 1);
    const measured = (try Reader.consolePasteSpan(&records, null)).?;
    try std.testing.expectEqual(records.len, measured.text_len);
    var out: [1025]u8 = undefined;
    try std.testing.expectError(error.NoSpaceLeft, Reader.consolePasteSpan(&records, out[0..1024]));
    const exact = (try Reader.consolePasteSpan(&records, &out)).?;
    try std.testing.expectEqual(measured.records, exact.records);
    try std.testing.expectEqual(@as(u8, '\r'), out[1024]);
}

test "Windows console paste keeps split UTF-16 pairs and repeat order" {
    const records = [_]Reader.ConsoleInputRecord{
        repeatedConsoleKey('x', 1001), repeatedConsoleKey(0xd83d, 2), repeatedConsoleKey(0xde03, 2),
        repeatedConsoleKey(0xd83d, 1),
    };
    var out: [1011]u8 = undefined;
    const span = (try Reader.consolePasteSpan(&records, &out)).?;
    try std.testing.expectEqual(@as(usize, 3), span.records);
    try std.testing.expectEqualStrings("\u{fffd}😃\u{fffd}", out[1001..span.text_len]);
    try std.testing.expect((try Reader.consolePasteSpan(&.{repeatedConsoleKey('\r', 1)}, null)) == null);
}

test "TURN-NOTIFY focus reports are state and never reach the editor, however they are split" {
    const a = std.testing.allocator;
    const stream = "a\x1b[Ib\x1b[Oc\x1b[?1004;1$yd";
    for (0..stream.len + 1) |cut| {
        var reader = Reader.init(invalid_test_fd);
        var ed = editor.Editor.init(a);
        defer ed.deinit();
        var seen: std.ArrayList(?bool) = .empty;
        defer seen.deinit(a);
        for ([_][]const u8{ stream[0..cut], stream[cut..] }) |part| {
            reader.inject(part);
            while (reader.parseOne()) |event| switch (event) {
                .key => |key| {
                    _ = try ed.apply(key);
                    try seen.append(a, reader.focus.last);
                },
                .none => {},
                else => return error.TestUnexpectedResult,
            };
        }
        try std.testing.expectEqualStrings("abcd", ed.text());
        try std.testing.expectEqualSlices(?bool, &.{ null, true, false, false }, seen.items);
        try std.testing.expect(reader.focus.reports);
    }
}

test "TURN-NOTIFY a terminal is in front when it says so, or when a key comes from one that would tell" {
    const Case = struct { bytes: []const u8, held: bool };
    for ([_]Case{
        .{ .bytes = "", .held = false },
        // This one never says a word about the focus.
        .{ .bytes = "hello", .held = false },
        .{ .bytes = "\x1b[?1004;0$yhello", .held = false },
        .{ .bytes = "\x1b[?1004;2$yhello", .held = false },
        // It knows the mode, and the first key comes before any change.
        .{ .bytes = "\x1b[?1004;1$y", .held = false },
        .{ .bytes = "\x1b[?1004;1$yhello", .held = true },
        .{ .bytes = "\x1b[?1004;1$yhello\x1b[O", .held = false },
        .{ .bytes = "\x1b[I", .held = true },
        .{ .bytes = "\x1b[I\x1b[O", .held = false },
    }) |case| {
        var reader = Reader.init(invalid_test_fd);
        reader.inject(case.bytes);
        while (reader.parseOne()) |_| {}
        std.testing.expectEqual(case.held, reader.focus.held()) catch |err| {
            std.debug.print("focus after {f}\n", .{std.zig.fmtString(case.bytes)});
            return err;
        };
    }
}

test "TURN-NOTIFY a scan for a cancel hears of the focus and leaves the keys" {
    var reader = Reader.init(invalid_test_fd);
    reader.focus.last = true;
    reader.inject("x\x1b[O");
    try std.testing.expect(!reader.cancelBuffered(false));
    try std.testing.expect(!reader.focus.held());
    try expectKey(reader.parseOne().?, .{ .char = 'x' });
}

test "TURN-NOTIFY a console's focus record is read, and the newest wins" {
    const Record = Reader.ConsoleInputRecord;
    const focus = struct {
        fn record(front: bool) Record {
            var raw: [16]u8 = @splat(0);
            raw[0] = @intFromBool(front);
            return .{ .event_type = 0x0010, .event = .{ .raw = raw } };
        }
    }.record;
    var reader = Reader.init(invalid_test_fd);
    reader.noteConsoleFocus(&.{ repeatedConsoleKey('x', 1), .{ .event_type = 0x0004, .event = .{ .raw = @splat(1) } } });
    try std.testing.expectEqual(@as(?bool, null), reader.focus.last);
    reader.noteConsoleFocus(&.{ focus(false), repeatedConsoleKey('x', 1), focus(true) });
    try std.testing.expect(reader.focus.held());
    reader.noteConsoleFocus(&.{focus(false)});
    try std.testing.expect(!reader.focus.held());
}

test "session-undo: console readiness ignores non-character records without consuming keys" {
    const OhSnap = @import("ohsnap");
    const oh = OhSnap{};
    const noise = [_]Reader.ConsoleInputRecord{
        .{ .event_type = 0x0002, .event = .{ .raw = @splat(0) } }, // mouse
        .{ .event_type = 0x0004, .event = .{ .raw = @splat(0) } }, // resize
        .{ .event_type = 0x0010, .event = .{ .raw = @splat(0) } }, // focus
    };
    const key_up = [_]Reader.ConsoleInputRecord{.{ .event_type = 1, .event = .{ .key = .{ .key_down = 0, .unicode_char = 0x1b } } }};
    const modifier = [_]Reader.ConsoleInputRecord{.{ .event_type = 1, .event = .{ .key = .{ .key_down = 1, .unicode_char = 0 } } }};
    const keys = [_]Reader.ConsoleInputRecord{
        noise[0],
        .{ .event_type = 1, .event = .{ .key = .{ .key_down = 1, .unicode_char = 'x' } } },
        noise[1],
        .{ .event_type = 1, .event = .{ .key = .{ .key_down = 1, .unicode_char = 0x1b } } },
    };
    const before = keys;
    var trace: [128]u8 = undefined;
    const summary = try std.fmt.bufPrint(&trace, "noise={any} keyup={any} modifier={any} text={any} escape={any} preserved={any}", .{
        Reader.consoleCharactersPending(&noise, 0),
        Reader.consoleCharactersPending(&key_up, 0),
        Reader.consoleCharactersPending(&modifier, 0),
        Reader.consoleCharactersPending(keys[0..2], 0),
        Reader.consoleCharactersPending(keys[2..], 0),
        std.mem.eql(u8, std.mem.asBytes(&before), std.mem.asBytes(&keys)),
    });
    try oh.snap(@src(),
        \\[]u8
        \\  "noise=false keyup=false modifier=false text=true escape=true preserved=true"
    ).expectEqual(summary);
}

test "ux06 windows lone Esc record is ready and delivered without a following byte" {
    const esc = [_]Reader.ConsoleInputRecord{.{ .event_type = 1, .event = .{ .key = .{ .key_down = 1, .repeat_count = 1, .unicode_char = 0x1b, .virtual_key_code = 0x1b } } }};
    // Console reports Esc as a character in both raw and VT-input modes.
    try std.testing.expect(Reader.consoleCharactersPending(&esc, 0));
    try std.testing.expect(Reader.consoleCharactersPending(&esc, 0x0200));
    // The single byte then surfaces as Esc once the read times out.
    var reader = Reader.init(invalid_test_fd);
    reader.inject("\x1b");
    try expectKey(reader.nextWithRead(TestRead.timeout), .esc);
    try std.testing.expect(reader.nextWithRead(TestRead.timeout) == .none);
}

test "session-undo: console readiness accepts VT navigation but ignores modifiers" {
    const OhSnap = @import("ohsnap");
    const oh = OhSnap{};
    const navigation = [_]u16{
        0x21, 0x22, 0x23, 0x24, // Page Up, Page Down, End, Home
        0x25, 0x26, 0x27, 0x28, // arrows
        0x2d, 0x2e, // Insert, Delete
        0x70, 0x71, 0x72, 0x73, 0x74, 0x75, // F1-F6
        0x76, 0x77, 0x78, 0x79, 0x7a, 0x7b, // F7-F12
    };
    const modifiers = [_]u16{ 0x10, 0x11, 0x12, 0x14, 0x5b, 0x5c, 0x90, 0x91, 0xa0, 0xa1, 0xa2, 0xa3, 0xa4, 0xa5 };
    var vt_ready: usize = 0;
    var raw_ready: usize = 0;
    var key_up_ready: usize = 0;
    var zero_repeat_ready: usize = 0;
    var modifier_ready: usize = 0;
    var unchanged = true;
    for (navigation) |code| {
        var records = [_]Reader.ConsoleInputRecord{.{ .event_type = 1, .event = .{ .key = .{ .key_down = 1, .virtual_key_code = code } } }};
        const before = records;
        vt_ready += @intFromBool(Reader.consoleCharactersPending(&records, 0x0200));
        raw_ready += @intFromBool(Reader.consoleCharactersPending(&records, 0));
        unchanged = unchanged and std.mem.eql(u8, std.mem.asBytes(&before), std.mem.asBytes(&records));
        records[0].event.key.key_down = 0;
        key_up_ready += @intFromBool(Reader.consoleCharactersPending(&records, 0x0200));
        records[0].event.key.key_down = 1;
        records[0].event.key.repeat_count = 0;
        zero_repeat_ready += @intFromBool(Reader.consoleCharactersPending(&records, 0x0200));
    }
    for (modifiers) |code| {
        const records = [_]Reader.ConsoleInputRecord{.{ .event_type = 1, .event = .{ .key = .{ .key_down = 1, .virtual_key_code = code } } }};
        modifier_ready += @intFromBool(Reader.consoleCharactersPending(&records, 0x0200));
    }
    var trace: [128]u8 = undefined;
    const summary = try std.fmt.bufPrint(&trace, "vt={d} raw={d} keyup={d} zero_repeat={d} modifiers={d} unchanged={any}", .{
        vt_ready, raw_ready, key_up_ready, zero_repeat_ready, modifier_ready, unchanged,
    });
    try oh.snap(@src(),
        \\[]u8
        \\  "vt=22 raw=0 keyup=0 zero_repeat=0 modifiers=0 unchanged=true"
    ).expectEqual(summary);
}

test "session-undo: console readiness waits for cooked Enter and excludes processed Ctrl C" {
    const OhSnap = @import("ohsnap");
    const oh = OhSnap{};
    const text = [_]Reader.ConsoleInputRecord{.{ .event_type = 1, .event = .{ .key = .{ .key_down = 1, .unicode_char = 'x' } } }};
    const enter = [_]Reader.ConsoleInputRecord{.{ .event_type = 1, .event = .{ .key = .{ .key_down = 1, .unicode_char = '\r' } } }};
    const enter_up = [_]Reader.ConsoleInputRecord{.{ .event_type = 1, .event = .{ .key = .{ .unicode_char = '\r' } } }};
    const ctrl_c = [_]Reader.ConsoleInputRecord{.{ .event_type = 1, .event = .{ .key = .{ .key_down = 1, .unicode_char = 3 } } }};
    var trace: [160]u8 = undefined;
    const summary = try std.fmt.bufPrint(&trace, "raw_text={any} cooked_text={any} cooked_enter={any} cooked_keyup={any} processed_ctrl_c={any} raw_ctrl_c={any}", .{
        Reader.consoleCharactersPending(&text, 0),
        Reader.consoleCharactersPending(&text, 0x0002),
        Reader.consoleCharactersPending(&enter, 0x0002),
        Reader.consoleCharactersPending(&enter_up, 0x0002),
        Reader.consoleCharactersPending(&ctrl_c, 0x0001),
        Reader.consoleCharactersPending(&ctrl_c, 0),
    });
    try oh.snap(@src(),
        \\[]u8
        \\  "raw_text=true cooked_text=false cooked_enter=true cooked_keyup=false processed_ctrl_c=false raw_ctrl_c=true"
    ).expectEqual(summary);
}

test "session-undo: POSIX cancellation checks ready continuation before lone escape" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const in_pipe = try testPipe();
    defer _ = std.c.close(in_pipe[0]);
    defer _ = std.c.close(in_pipe[1]);
    var reader = Reader.init(in_pipe[0]);
    reader.inject("x\x1b");
    try testWrite(in_pipe[1], "[Ay");
    try std.testing.expect(!try reader.pollCancel());
    try expectKey(reader.next(), .{ .char = 'x' });
    try expectKey(reader.next(), .up);
    try expectKey(reader.next(), .{ .char = 'y' });
    try testWrite(in_pipe[1], "\x1b");
    try std.testing.expect(try reader.pollCancel());
}

test "session-undo: POSIX cancel readiness keeps unrelated pipe input" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const in_pipe = try testPipe();
    defer _ = std.c.close(in_pipe[0]);
    defer _ = std.c.close(in_pipe[1]);
    var reader = Reader.init(in_pipe[0]);
    try testWrite(in_pipe[1], "x\x1b[A\x03y");
    try std.testing.expect(try reader.pollCancel());
    try expectKey(reader.next(), .{ .char = 'x' });
    try expectKey(reader.next(), .up);
    try expectKey(reader.next(), .{ .char = 'y' });
    try std.testing.expect(!try reader.pollCancel());
}

/// Ctrl+P / Shift+Ctrl+P sent as an escape sequence instead of a bare 0x10.
/// xterm modifyOtherKeys uses "27;<mod>;16~"; the CSI-u form is "16;<mod>u",
/// where <mod> is the mod-1 encoding: 5 = Ctrl, 6 = Ctrl+Shift. `seq` is the
/// CSI parameter/final run only (the leading "ESC [" is already stripped).
/// Returns null for anything else, so unrelated CSI sequences are untouched.
fn mapModelCycleSeq(seq: []const u8) ?Event {
    if (std.mem.eql(u8, seq, "27;7;112~") or std.mem.eql(u8, seq, "27;7;80~") or std.mem.eql(u8, seq, "112;7u") or std.mem.eql(u8, seq, "80;7u")) return .{ .key = .ctrl_alt_p };
    // "27;5;16~" = Ctrl+P, "27;6;16~" = Shift+Ctrl+P
    if (seq.len == 8 and std.mem.eql(u8, seq[0..3], "27;")) {
        if (!std.mem.eql(u8, seq[4..8], ";16~")) return null;
        return switch (seq[3]) {
            '5' => .model_next,
            '6' => .model_prev,
            '7' => .{ .key = .ctrl_alt_p },
            else => null,
        };
    }
    // "16;5u" = Ctrl+P, "16;6u" = Shift+Ctrl+P
    if (seq.len == 5 and std.mem.eql(u8, seq[0..3], "16;")) {
        return switch (seq[3]) {
            '5' => .model_next,
            '6' => .model_prev,
            '7' => .{ .key = .ctrl_alt_p },
            else => null,
        };
    }
    return null;
}

fn altKey(cp: u21) ?editor.Key {
    return switch (cp) {
        'a', 'A' => .alt_a,
        'm', 'M' => .alt_m,
        'i', 'I' => .alt_i,
        's', 'S' => .alt_s,
        else => null,
    };
}

fn mapCsiParam(seq: []const u8) Event {
    // Model cycling first: "16;5u"/"16;6u" would otherwise fall through to the
    // kitty branch below, which only knows letter codepoints and would drop them.
    if (mapModelCycleSeq(seq)) |ev| return ev;
    if (std.mem.eql(u8, seq, "20~")) return .{ .key = .f9 };
    if (seq.len == 3 and seq[0] == '1' and seq[2] == '~') {
        return switch (seq[1]) {
            '5' => .{ .key = .f5 },
            '7' => .{ .key = .f6 },
            '8' => .{ .key = .f7 },
            '9' => .{ .key = .f8 },
            else => .none,
        };
    }
    // "3~" = delete, "1~"/"7~" = home, "4~"/"8~" = end, "5~"/"6~" = page up/down
    if (seq.len == 2 and seq[1] == '~') {
        return switch (seq[0]) {
            '3' => .{ .key = .delete },
            '1', '7' => .{ .key = .home },
            '4', '8' => .{ .key = .end },
            '5' => .{ .key = .page_up },
            '6' => .{ .key = .page_down },
            else => .none,
        };
    }
    // Pi's word shortcuts use the existing movement and kill-ring actions.
    if (seq.len == 4 and std.mem.eql(u8, seq[0..3], "1;3")) {
        switch (seq[3]) {
            'A' => return .{ .key = .alt_up },
            'B' => return .{ .key = .alt_down },
            'C' => return .{ .key = .alt_f },
            'D' => return .{ .key = .alt_b },
            else => {},
        }
    }
    if (std.mem.eql(u8, seq, "3;3~")) return .{ .key = .alt_d };
    // xterm modifyOtherKeys.
    if (std.mem.startsWith(u8, seq, "27;3;") and seq[seq.len - 1] == '~') {
        const digits = seq[5 .. seq.len - 1];
        for (digits) |ch| if (!std.ascii.isDigit(ch)) return .none;
        const cp = std.fmt.parseInt(u21, digits, 10) catch return .none;
        if (cp == 127) return .{ .key = .ctrl_w };
        if (altKey(cp)) |key| return .{ .key = key };
        return .none;
    }
    if (std.mem.eql(u8, seq, "27;5;45~")) return .{ .key = .ctrl_z };
    // "1;3P" = Alt+P. The classic xterm form of the reverse model
    // cycle; Windows Terminal sends it neither, so ESC "p" above is the
    // binding that fires there.
    if (seq.len == 4 and std.mem.eql(u8, seq, "1;3P")) {
        return .model_prev;
    }
    // "1;5A" = Ctrl+Up, "1;5B" = Ctrl+Down, "1;5D" = Ctrl+Left,
    // "1;5C" = Ctrl+Right.
    if (seq.len == 4 and std.mem.eql(u8, seq[0..3], "1;5")) {
        return switch (seq[3]) {
            'H' => .{ .key = .ctrl_home },
            'F' => .{ .key = .ctrl_end },
            'A' => .{ .key = .ctrl_up },
            'B' => .{ .key = .ctrl_down },
            'D' => .{ .key = .ctrl_left },
            'C' => .{ .key = .ctrl_right },
            else => .none,
        };
    }
    // "1;6P" = Shift+Ctrl+P: the classic xterm form of the reverse model
    // cycle. It is checked before the "1;6" arrows below.
    if (seq.len == 4 and std.mem.eql(u8, seq, "1;6P")) {
        return .model_prev;
    }
    // "1;6A" = Shift+Ctrl+Up, "1;6B" = Shift+Ctrl+Down: the POSIX chords of
    // the prompt navigation (pi-tui keybindings.ts:184-191).
    if (seq.len == 4 and std.mem.eql(u8, seq[0..3], "1;6")) {
        return switch (seq[3]) {
            'A' => .{ .key = .ctrl_shift_up },
            'B' => .{ .key = .ctrl_shift_down },
            else => .none,
        };
    }
    // Kitty flags report: "ESC [ ? <flags> u". The terminal answers the
    // protocol query, so it speaks the Kitty keyboard protocol and the
    // Kitty-only bindings can be advertised.
    if (seq.len >= 2 and seq[0] == '?' and seq[seq.len - 1] == 'u') {
        hotkeys.noteKittyFlags();
        return .none;
    }
    // Kitty keyboard protocol: "N;Mu" where N=codepoint, M=modifiers
    if (seq.len >= 3 and seq[seq.len - 1] == 'u') {
        if (parseKittyKey(seq[0 .. seq.len - 1])) |k| return .{ .key = k };
    }
    return .none;
}

fn parseKittyKey(params: []const u8) ?editor.Key {
    // Format: "codepoint;modifiers" — modifiers use mod-1 encoding:
    // 2=shift, 3=alt, 5=ctrl, 6=shift+ctrl, 7=alt+ctrl
    var fields = std.mem.splitScalar(u8, params, ';');
    const cp = std.fmt.parseInt(u21, fields.next().?, 10) catch return null;
    var modifier = std.mem.splitScalar(u8, fields.next() orelse "", ':');
    const raw_mods = modifier.next().?;
    const mods = if (raw_mods.len == 0) 1 else std.fmt.parseInt(u8, raw_mods, 10) catch return null;
    // Process key presses only. A release or repeat after closing an overlay
    // must not also cancel the model turn beneath it.
    if (modifier.next()) |event| if (!std.mem.eql(u8, event, "1")) return null;
    if (modifier.next() != null or fields.next() != null) return null;
    const actual = mods -| 1;
    const shift = actual & 1 != 0;
    const alt = actual & 2 != 0;
    const ctrl = actual & 4 != 0;
    // The super (meta) modifier is the eighth bit of the Kitty modifier
    // mask (`pi-tui/dist/keys.js`: `MODIFIERS.super = 8`). The owner's
    // `pi-spark` package binds `ctrl+super+p` and `ctrl+shift+super+p`
    // (`src/features/presets/index.ts:69-78`).
    const super = actual & 8 != 0;

    // Ctrl+Shift+Super combos (the spark preset shortcuts)
    if (shift and ctrl and super and !alt) {
        return switch (cp) {
            'p', 'P' => .ctrl_shift_super_p,
            else => null,
        };
    }

    // Ctrl+Super combos
    if (ctrl and super and !shift and !alt) {
        return switch (cp) {
            'p', 'P' => .ctrl_super_p,
            else => null,
        };
    }

    // Shift+Ctrl combos
    if (shift and ctrl and !alt and !super) {
        return switch (cp) {
            'p', 'P' => .shift_ctrl_p,
            'z', 'Z' => .ctrl_shift_z,
            'f', 'F' => .ctrl_shift_f,
            // P23 part B: the `pi-web-access` shortcuts (`ctrl+shift+s`,
            // `ctrl+shift+w`), which Pi matches with `matchesKey(data,
            // "ctrl+shift+s")` (`index.ts:1783`, `:1798`).
            's', 'S' => .ctrl_shift_s,
            'w', 'W' => .ctrl_shift_w,
            else => null,
        };
    }

    // Ctrl combos
    if (ctrl and !shift and !alt and !super) {
        return switch (cp) {
            'a', 'A' => .ctrl_a,
            'c', 'C' => .ctrl_c,
            'd', 'D' => .ctrl_d,
            'e', 'E' => .ctrl_e,
            'f', 'F' => .ctrl_f,
            'g', 'G' => .ctrl_g,
            'j', 'J' => .ctrl_j,
            'k', 'K' => .ctrl_k,
            'l', 'L' => .ctrl_l,
            'o', 'O' => .ctrl_o,
            'p', 'P' => .ctrl_p,
            'q', 'Q' => .ctrl_q,
            // §6 R-12: the `pi-blackhole` settings keys of `body.ts:371-392`:
            // `ctrl+s` is CSI-u `115;5u`, `ctrl+r` `114;5u`.
            'r', 'R' => .ctrl_r,
            's', 'S' => .ctrl_s,
            't', 'T' => .ctrl_t,
            'u', 'U' => .ctrl_u,
            'v', 'V' => .ctrl_v,
            'w', 'W' => .ctrl_w,
            'y', 'Y' => .ctrl_y,
            'z', 'Z', '-' => .ctrl_z,
            ']' => .ctrl_close_bracket,
            else => null,
        };
    }

    if (shift and !alt and !ctrl) {
        return switch (cp) {
            '\r', '\n' => .ctrl_j,
            else => null,
        };
    }

    // Alt combos
    if (alt and !shift and !ctrl) {
        // Allow Caps Lock and Num Lock, but no other modifier with Alt.
        if (actual & 0x3f == 2) {
            if (altKey(cp)) |key| return key;
        }
        return switch (cp) {
            'b', 'B' => .alt_b,
            'd', 'D' => .alt_d,
            'f', 'F' => .alt_f,
            127 => if (actual == 2) .ctrl_w else null,
            57350, 57417 => if (actual == 2) .alt_b else null,
            57351, 57418 => if (actual == 2) .alt_f else null,
            57349, 57426 => if (actual == 2) .alt_d else null,
            // §6 R-12: `alt+r` is the settings flow's reset beside `ctrl+r`
            // (`body.ts:378`); Kitty reports it as `114;3u`.
            'r', 'R' => .alt_r,
            'v', 'V' => .alt_v,
            'y', 'Y' => .alt_y,
            '\r', '\n' => .alt_enter,
            else => null,
        };
    }

    // Unmodified special keys via Kitty
    if (actual == 0) {
        return switch (cp) {
            13 => .enter,
            9 => .tab,
            27 => .esc,
            127 => .backspace,
            else => null,
        };
    }

    return null;
}

// ============================================================
// Tests
// ============================================================

test "parse plain ASCII char" {
    var r = Reader.init(invalid_test_fd);
    r.buf[0] = 'a';
    r.len = 1;
    const ev = r.parseOne() orelse return error.TestUnexpectedResult;
    switch (ev) {
        .key => |k| switch (k) {
            .char => |cp| try std.testing.expectEqual(@as(u21, 'a'), cp),
            else => return error.TestUnexpectedResult,
        },
        else => return error.TestUnexpectedResult,
    }
}

test "PZZ terminal hangup distinguishes idle polls from EOF with and without notifications" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    for ([_]bool{ false, true }) |watch| {
        const source = try testPipe();
        defer _ = std.c.close(source[0]);
        var open = true;
        defer if (open) {
            _ = std.c.close(source[1]);
        };
        const wake = try testPipe();
        defer _ = std.c.close(wake[0]);
        defer _ = std.c.close(wake[1]);
        var reader = if (watch) Reader.initWithNotify(source[0], wake[0]) else Reader.init(source[0]);
        defer reader.deinit();
        reader.wait_override_ms = 1;
        try std.testing.expect(reader.next() == .none);
        try std.testing.expect(!reader.input_closed);
        try testWrite(source[1], "xy");
        _ = std.c.close(source[1]);
        open = false;
        try expectKey(reader.next(), .{ .char = 'x' });
        try expectKey(reader.next(), .{ .char = 'y' });
        try std.testing.expect(reader.next() == .err);
        try std.testing.expect(reader.input_closed);
        try std.testing.expect(reader.next() == .err);
    }
}

test "PZZ terminal hangup retires a dead wake pipe and prioritizes a closed terminal" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const source = try testPipe();
    defer _ = std.c.close(source[0]);
    var open = true;
    defer if (open) {
        _ = std.c.close(source[1]);
    };
    const ended = try testPipe();
    defer _ = std.c.close(ended[0]);
    _ = std.c.close(ended[1]);
    const wake = try testPipe();
    defer _ = std.c.close(wake[0]);
    defer _ = std.c.close(wake[1]);
    var reader = Reader.initWithNotify2(source[0], ended[0], wake[0]);
    defer reader.deinit();
    reader.wait_override_ms = 1;
    try std.testing.expect(reader.next() == .notify);
    try std.testing.expect(reader.notify_fd_a == null);
    try std.testing.expect(reader.next() == .none);
    try testWrite(wake[1], "a");
    try std.testing.expect(reader.next() == .notify);
    _ = std.c.close(source[1]);
    open = false;
    try testWrite(wake[1], "b");
    try std.testing.expect(reader.next() == .err);
    try std.testing.expect(reader.input_closed);
}

test "PZZ terminal hangup flushes an unfinished bracketed paste once" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const source = try testPipe();
    defer _ = std.c.close(source[0]);
    {
        defer _ = std.c.close(source[1]);
        try testWrite(source[1], "\x1b[200~hi\x1b[20");
    }
    var reader = Reader.init(source[0]);
    defer reader.deinit();
    switch (reader.next()) {
        .paste => |bytes| try std.testing.expectEqualStrings("hi\x1b[20", bytes),
        else => return error.TestUnexpectedResult,
    }
    try std.testing.expect(reader.next() == .err);
}

test "PZZ native compaction polls a redraw failure without consuming input" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const source = try testPipe();
    defer _ = std.c.close(source[0]);
    var reader = Reader.init(source[0]);
    defer reader.deinit();
    {
        defer _ = std.c.close(source[1]);
        try testWrite(source[1], "q");
        try std.testing.expect(!try reader.pollHangup());
        try expectKey(reader.next(), .{ .char = 'q' });
    }
    try std.testing.expect(try reader.pollHangup());
    try std.testing.expect(reader.input_closed);
}

test "PZZ terminal hangup distinguishes an invalid descriptor from a foreground disconnect" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var reader = Reader.init(std.math.maxInt(std.posix.fd_t));
    defer reader.deinit();
    try std.testing.expectError(error.InvalidInput, reader.pollCancel());
    try std.testing.expect(!reader.input_closed);
    try std.testing.expect(reader.next() == .err);
    try std.testing.expect(!reader.input_closed);
}

test "PZZ terminal hangup cancels a foreground job without replaying typeahead" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const source = try testPipe();
    defer _ = std.c.close(source[0]);
    var reader = Reader.init(source[0]);
    defer reader.deinit();
    {
        defer _ = std.c.close(source[1]);
        try std.testing.expect(!try reader.pollCancel());
        try testWrite(source[1], "draft\r");
    }
    try std.testing.expect(try reader.pollCancel());
    try std.testing.expect(reader.input_closed);
    try std.testing.expect(try reader.pollCancel());
    try std.testing.expect(reader.next() == .err);
}

fn testPipe() ![2]std.posix.fd_t {
    var fds: [2]std.posix.fd_t = undefined;
    const rc = std.os.linux.pipe2(&fds, .{ .NONBLOCK = true, .CLOEXEC = true });
    if (std.os.linux.errno(rc) != .SUCCESS) return error.PipeFailed;
    return fds;
}

fn testWrite(fd: std.posix.fd_t, bytes: []const u8) !void {
    if (std.c.write(fd, bytes.ptr, bytes.len) < 0) return error.WriteFailed;
}

fn expectKey(ev: Event, expected: editor.Key) !void {
    switch (ev) {
        .key => |k| try std.testing.expectEqual(expected, k),
        else => return error.TestUnexpectedResult,
    }
}

/// Which direction a model-cycle event points.
const ModelCycle = enum { next, prev };

/// Assert the event is exactly one of the model-cycle variants, and that it is
/// the expected one (so a swap of next/prev is caught, not just "some variant").
fn expectModelEvent(ev: Event, want: ModelCycle) !void {
    switch (ev) {
        .model_next => try std.testing.expectEqual(ModelCycle.next, want),
        .model_prev => try std.testing.expectEqual(ModelCycle.prev, want),
        else => return error.TestUnexpectedResult,
    }
}

test "parse enter" {
    var r = Reader.init(invalid_test_fd);
    r.buf[0] = '\r';
    r.len = 1;
    try expectKey(r.parseOne().?, .enter);
}

test "parse ctrl-j from newline" {
    var r = Reader.init(invalid_test_fd);
    r.buf[0] = '\n';
    r.len = 1;
    try expectKey(r.parseOne().?, .ctrl_j);
}

test "parse ctrl-c" {
    var r = Reader.init(invalid_test_fd);
    r.buf[0] = 0x03;
    r.len = 1;
    try expectKey(r.parseOne().?, .ctrl_c);
}

test "parse backspace" {
    var r = Reader.init(invalid_test_fd);
    r.buf[0] = 0x7f;
    r.len = 1;
    try expectKey(r.parseOne().?, .backspace);
}

test "parse arrow right" {
    var r = Reader.init(invalid_test_fd);
    @memcpy(r.buf[0..3], "\x1b[C");
    r.len = 3;
    try expectKey(r.parseOne().?, .right);
}

test "parse arrow left" {
    var r = Reader.init(invalid_test_fd);
    @memcpy(r.buf[0..3], "\x1b[D");
    r.len = 3;
    try expectKey(r.parseOne().?, .left);
}

test "parse ss3 arrow up" {
    var r = Reader.init(invalid_test_fd);
    @memcpy(r.buf[0..3], "\x1bOA");
    r.len = 3;
    try expectKey(r.parseOne().?, .up);
}

test "parse ss3 arrow down" {
    var r = Reader.init(invalid_test_fd);
    @memcpy(r.buf[0..3], "\x1bOB");
    r.len = 3;
    try expectKey(r.parseOne().?, .down);
}

test "parse delete key" {
    var r = Reader.init(invalid_test_fd);
    @memcpy(r.buf[0..4], "\x1b[3~");
    r.len = 4;
    try expectKey(r.parseOne().?, .delete);
}

test "parse home key" {
    var r = Reader.init(invalid_test_fd);
    @memcpy(r.buf[0..3], "\x1b[H");
    r.len = 3;
    try expectKey(r.parseOne().?, .home);
}

test "parse mouse scroll" {
    var r = Reader.init(invalid_test_fd);
    const seq = "\x1b[<64;10;5M";
    @memcpy(r.buf[0..seq.len], seq);
    r.len = seq.len;
    const ev = r.parseOne().?;
    switch (ev) {
        .mouse => {},
        else => return error.TestUnexpectedResult,
    }
}

test "parse UTF-8 char" {
    var r = Reader.init(invalid_test_fd);
    // é = 0xC3 0xA9
    r.buf[0] = 0xC3;
    r.buf[1] = 0xA9;
    r.len = 2;
    const ev = r.parseOne().?;
    switch (ev) {
        .key => |k| switch (k) {
            .char => |cp| try std.testing.expectEqual(@as(u21, 0xe9), cp),
            else => return error.TestUnexpectedResult,
        },
        else => return error.TestUnexpectedResult,
    }
}

test "incomplete ESC returns null" {
    var r = Reader.init(invalid_test_fd);
    r.buf[0] = 0x1b;
    r.len = 1;
    try std.testing.expect(r.parseOne() == null);
}

test "incomplete UTF-8 returns null" {
    var r = Reader.init(invalid_test_fd);
    // First byte of 3-byte sequence, missing rest
    r.buf[0] = 0xE4;
    r.len = 1;
    try std.testing.expect(r.parseOne() == null);
}

test "parse ctrl-d" {
    var r = Reader.init(invalid_test_fd);
    r.buf[0] = 0x04;
    r.len = 1;
    try expectKey(r.parseOne().?, .ctrl_d);
}

test "parse shift-tab" {
    var r = Reader.init(invalid_test_fd);
    @memcpy(r.buf[0..3], "\x1b[Z");
    r.len = 3;
    try expectKey(r.parseOne().?, .shift_tab);
}

test "parse ctrl-g" {
    var r = Reader.init(invalid_test_fd);
    r.buf[0] = 0x07;
    r.len = 1;
    try expectKey(r.parseOne().?, .ctrl_g);
}

test "parse ctrl-k" {
    var r = Reader.init(invalid_test_fd);
    r.buf[0] = 0x0b;
    r.len = 1;
    try expectKey(r.parseOne().?, .ctrl_k);
}

test "parse ctrl-l" {
    var r = Reader.init(invalid_test_fd);
    r.buf[0] = 0x0c;
    r.len = 1;
    try expectKey(r.parseOne().?, .ctrl_l);
}

test "parse ctrl-v" {
    var r = Reader.init(invalid_test_fd);
    r.buf[0] = 0x16;
    r.len = 1;
    try expectKey(r.parseOne().?, .ctrl_v);
}

test "parse ctrl-z" {
    var r = Reader.init(invalid_test_fd);
    r.buf[0] = 0x1a;
    r.len = 1;
    try expectKey(r.parseOne().?, .ctrl_z);
}

test "VOICE-KEY split Alt shortcuts decode once and leave the draft intact" {
    var ed = editor.Editor.initComposer(std.testing.allocator);
    defer ed.deinit();
    try ed.setText("draft");
    ed.cur = 2;
    ed.jump_mode = true;
    for ([_]struct { []const u8, editor.Key }{
        .{ "\x1bm", .alt_m },
        .{ "\x1bi", .alt_i },
        .{ "\x1bs", .alt_s },
        .{ "\x1b[109;3u", .alt_m },
        .{ "\x1b[105;3u", .alt_i },
        .{ "\x1b[115;3u", .alt_s },
        .{ "\x1b[77;3:1u", .alt_m },
        .{ "\x1b[73;3:1u", .alt_i },
        .{ "\x1b[83;3:1u", .alt_s },
        .{ "\x1b[109;195u", .alt_m },
        .{ "\x1b[27;3;109~", .alt_m },
        .{ "\x1b[27;3;105~", .alt_i },
        .{ "\x1b[27;3;115~", .alt_s },
        .{ "\x1b[20~", .f9 },
    }) |case| {
        const bytes = case[0];
        for (1..bytes.len) |split| {
            var reader = Reader.init(invalid_test_fd);
            defer reader.deinit();
            reader.inject(bytes[0..split]);
            try std.testing.expect(reader.parseOne() == null);
            try std.testing.expect(!reader.cancelBuffered(false));
            reader.inject(bytes[split..]);
            reader.inject("x");
            try std.testing.expect(!reader.cancelBuffered(true));
            const event = reader.parseOne() orelse return error.TestUnexpectedResult;
            try expectKey(event, case[1]);
            try std.testing.expect((try ed.apply(event.key)) == .none);
            try std.testing.expectEqualStrings("draft", ed.text());
            try std.testing.expect(ed.cur == 2 and ed.jump_mode);
            try expectKey(reader.parseOne().?, .{ .char = 'x' });
            try std.testing.expect(reader.parseOne() == null);
        }
    }
}

test "PZZ-23 Alt+A decodes in every encoding and leaves the draft, jump mode and yank alone" {
    var ed = editor.Editor.initComposer(std.testing.allocator);
    defer ed.deinit();
    try ed.setText("draft");
    ed.jump_mode = true;
    for ([_][]const u8{ "\x1ba", "\x1b[97;3u", "\x1b[65;3:1u", "\x1b[97;195u", "\x1b[27;3;97~" }) |bytes| for (1..bytes.len) |split| {
        var reader = Reader.init(invalid_test_fd);
        defer reader.deinit();
        reader.inject(bytes[0..split]);
        try std.testing.expect(reader.parseOne() == null);
        reader.inject(bytes[split..]);
        const event = reader.parseOne() orelse return error.TestUnexpectedResult;
        try expectKey(event, .alt_a);
        try std.testing.expect((try ed.apply(event.key)) == .none);
        try std.testing.expectEqualStrings("draft", ed.text());
        try std.testing.expect(ed.jump_mode);
    };
    // Shift, another modifier, a key that is let go, and a paste are not it.
    for ([_][]const u8{ "97;4u", "97;7u", "97;11u", "97;3:3u", "27;4;97~" }) |seq| try std.testing.expect(mapCsiParam(seq) == .none);
    var reader = Reader.init(invalid_test_fd);
    defer reader.deinit();
    reader.inject("\x1b[200~\x1ba\x1b[201~");
    try std.testing.expectEqualStrings("\x1ba", reader.parseOne().?.paste);
}

test "VOICE-KEY other modifiers, releases, physical Escape and pasted chords stay distinct" {
    for ([_][]const u8{ "109;4u", "105;7u", "115;11u", "109;3:2u", "109;3:3u", "27;7;109~", "27;3;+109~" }) |seq| {
        try std.testing.expect(mapCsiParam(seq) == .none);
    }
    try expectKey(mapCsiParam("115;5u"), .ctrl_s);
    try expectKey(mapCsiParam("114;3u"), .alt_r);
    var reader = Reader.init(invalid_test_fd);
    defer reader.deinit();
    const pasted = "\x1bm\x1bi\x1bs\x1b[109;3u";
    reader.inject("\x1b[27umis\x1b[200~" ++ pasted ++ "\x1b[201~");
    try expectKey(reader.parseOne().?, .esc);
    for ("mis") |ch| try expectKey(reader.parseOne().?, .{ .char = ch });
    const event = reader.parseOne().?;
    try std.testing.expect(event == .paste);
    try std.testing.expectEqualStrings(pasted, event.paste);
    try std.testing.expect(reader.parseOne() == null);
}

test "parse alt-enter" {
    var r = Reader.init(invalid_test_fd);
    r.buf[0] = 0x1b;
    r.buf[1] = '\r';
    r.len = 2;
    try expectKey(r.parseOne().?, .alt_enter);
}

test "parse alt-up" {
    var r = Reader.init(invalid_test_fd);
    const seq = "\x1b[1;3A";
    @memcpy(r.buf[0..seq.len], seq);
    r.len = seq.len;
    try expectKey(r.parseOne().?, .alt_up);
}

test "parse alt-down" {
    var r = Reader.init(invalid_test_fd);
    const seq = "\x1b[1;3B";
    @memcpy(r.buf[0..seq.len], seq);
    r.len = seq.len;
    try expectKey(r.parseOne().?, .alt_down);
}

test "Kitty Escape without modifiers and explicit key presses close once" {
    for ([_][]const u8{ "\x1b[27u", "\x1b[27;1u", "\x1b[27;1:1u", "\x1b[27;:1u" }) |seq| {
        var r = Reader.init(invalid_test_fd);
        @memcpy(r.buf[0..seq.len], seq);
        r.len = seq.len;
        try expectKey(r.parseOne().?, .esc);
    }
    try std.testing.expect(parseKittyKey("27;1:2") == null);
    try std.testing.expect(parseKittyKey("27;1:3") == null);
}

test "parse shift-ctrl-p kitty protocol" {
    var r = Reader.init(invalid_test_fd);
    // Kitty: ESC[112;6u (p=112, modifier 6=shift+ctrl)
    const seq = "\x1b[112;6u";
    @memcpy(r.buf[0..seq.len], seq);
    r.len = seq.len;
    try expectKey(r.parseOne().?, .shift_ctrl_p);
}

test "parse shift-enter kitty as multiline newline" {
    var r = Reader.init(invalid_test_fd);
    // Kitty: ESC[13;2u (enter with shift)
    const seq = "\x1b[13;2u";
    @memcpy(r.buf[0..seq.len], seq);
    r.len = seq.len;
    try expectKey(r.parseOne().?, .ctrl_j);
}

test "parse shift-ctrl-p kitty uppercase" {
    var r = Reader.init(invalid_test_fd);
    // Kitty: ESC[80;6u (P=80, modifier 6=shift+ctrl)
    const seq = "\x1b[80;6u";
    @memcpy(r.buf[0..seq.len], seq);
    r.len = seq.len;
    try expectKey(r.parseOne().?, .shift_ctrl_p);
}

test "parse bracketed paste" {
    var r = Reader.init(invalid_test_fd);
    // Full paste sequence in one buffer: ESC[200~ hello ESC[201~
    const seq = "\x1b[200~hello\x1b[201~";
    @memcpy(r.buf[0..seq.len], seq);
    r.len = seq.len;
    const ev = r.parseOne() orelse return error.TestUnexpectedResult;
    switch (ev) {
        .paste => |text| try std.testing.expectEqualStrings("hello", text),
        else => return error.TestUnexpectedResult,
    }
}

test "parse bracketed paste multi-line" {
    var r = Reader.init(invalid_test_fd);
    const seq = "\x1b[200~line1\nline2\nline3\x1b[201~";
    @memcpy(r.buf[0..seq.len], seq);
    r.len = seq.len;
    const ev = r.parseOne() orelse return error.TestUnexpectedResult;
    switch (ev) {
        .paste => |text| try std.testing.expectEqualStrings("line1\nline2\nline3", text),
        else => return error.TestUnexpectedResult,
    }
}

test "parse ctrl-a ctrl-e ctrl-u ctrl-w" {
    var r = Reader.init(invalid_test_fd);
    r.buf[0] = 0x01;
    r.len = 1;
    try expectKey(r.parseOne().?, .ctrl_a);

    r.pos = 0;
    r.buf[0] = 0x05;
    r.len = 1;
    try expectKey(r.parseOne().?, .ctrl_e);

    r.pos = 0;
    r.buf[0] = 0x15;
    r.len = 1;
    try expectKey(r.parseOne().?, .ctrl_u);

    r.pos = 0;
    r.buf[0] = 0x17;
    r.len = 1;
    try expectKey(r.parseOne().?, .ctrl_w);
}

test "PZZ word shortcut aliases leave real cancellation and key releases distinct" {
    for ([_]struct { []const u8, editor.Key }{
        .{ "\x1b\x7f", .ctrl_w },
        .{ "\x1b\x08", .ctrl_w },
        .{ "\x1b[27;3;127~", .ctrl_w },
        .{ "\x1b[127;3u", .ctrl_w },
        .{ "\x1b[57350;3u", .alt_b },
        .{ "\x1b[57351;3u", .alt_f },
        .{ "\x1b[57349;3u", .alt_d },
        .{ "\x1b[57417;3u", .alt_b },
        .{ "\x1b[57418;3u", .alt_f },
        .{ "\x1b[57426;3u", .alt_d },
        .{ "\x1b[27;5;45~", .ctrl_z },
        .{ "\x1b[45;5u", .ctrl_z },
    }) |case| {
        var reader = Reader.init(invalid_test_fd);
        const bytes = case[0];
        @memcpy(reader.buf[0..bytes.len], bytes);
        reader.len = bytes.len;
        try std.testing.expect(!reader.cancelBuffered(true));
        reader.buf[reader.len] = 0x1b;
        reader.len += 1;
        try std.testing.expect(reader.cancelBuffered(true));
        try expectKey(reader.parseOne().?, case[1]);
        try std.testing.expect(reader.parseOne() == null);
    }
    try std.testing.expect(mapCsiParam("127;3:3u") == .none);
    try std.testing.expect(mapCsiParam("57426;3:2u") == .none);
    try std.testing.expect(mapCsiParam("127;11u") == .none);
}

test "PZZ prompt history accepts CSI-u, pasted Unicode and plain Ctrl+R without expanding draft markers" {
    const alloc = std.testing.allocator;
    var ed = editor.Editor.initComposer(alloc);
    defer ed.deinit();
    ed.pi_markers = true;
    const older = "[paste #1] Ångström\nsecond line";
    try ed.pushHistory(older);
    try ed.pushHistory("Recent ÅNGSTRÖM");
    try ed.paste("a\nb\nc\nd\ne\nf\ng\nh\ni\nj\nk");
    try std.testing.expect(ed.hasPastes());

    const bytes = "\x1b[114;5u\x1b[200~ångström\x1b[201~\x12\r";
    var reader = Reader.init(invalid_test_fd);
    defer reader.deinit();
    @memcpy(reader.buf[0..bytes.len], bytes);
    reader.len = bytes.len;
    while (reader.parseOne()) |ev| switch (ev) {
        .key => |key| try std.testing.expectEqual(editor.Action.none, try ed.apply(key)),
        .paste => |text| try ed.paste(text),
        else => return error.UnexpectedInput,
    };
    try std.testing.expect(!ed.searchingHistory());
    try std.testing.expect(!ed.hasPastes());
    const expanded = try ed.expandPastes(alloc, ed.text());
    defer alloc.free(expanded);
    try std.testing.expectEqualStrings(older, expanded);
    _ = try ed.apply(.{ .char = '!' });
    _ = try ed.apply(.ctrl_z);
    try std.testing.expectEqualStrings(older, ed.text());
}

test "PZZ word shortcuts edit the visible prompt and share undo and yank history" {
    const Ui = @import("harness.zig").Ui;
    const VScreen = @import("vscreen.zig").VScreen;
    const TestBuf = @import("test_buf.zig").TestBuf;
    const a = std.testing.allocator;
    var ui = try Ui.init(a, 60, 16, "m", "p");
    defer ui.deinit();
    var screen = try VScreen.init(a, 60, 16);
    defer screen.deinit();
    const bytes = "apple berry cedar\x1b[1;3D\x1b[1;3D\x1b[3;3~pear\x1b[1;3C\x1b\x7f";
    var reader = Reader.init(invalid_test_fd);
    @memcpy(reader.buf[0..bytes.len], bytes);
    reader.len = bytes.len;
    while (reader.parseOne()) |ev| {
        try std.testing.expect(ev == .key);
        _ = try ui.onKey(ev.key);
    }
    try std.testing.expectEqualStrings("apple cedar", ui.ed.text());
    _ = try ui.onKey(.ctrl_y);
    try std.testing.expectEqualStrings("apple pear cedar", ui.ed.text());
    _ = try ui.onKey(.alt_y);
    try std.testing.expectEqualStrings("apple berrycedar", ui.ed.text());
    _ = try ui.onKey(.ctrl_z);
    try std.testing.expectEqualStrings("apple pear cedar", ui.ed.text());
    reader.buf[0] = 0x1f;
    reader.len = 1;
    reader.pos = 0;
    _ = try ui.onKey(reader.parseOne().?.key);
    try std.testing.expectEqualStrings("apple cedar", ui.ed.text());
    var buf: [32768]u8 = undefined;
    var out = TestBuf.init(&buf);
    try ui.draw(&out);
    screen.feed(out.view());
    const visible = try screen.docText(a);
    defer a.free(visible);
    try std.testing.expect(std.mem.indexOf(u8, visible, "apple cedar") != null);
}

test "parse alt-b alt-f" {
    var r = Reader.init(invalid_test_fd);
    r.buf[0] = 0x1b;
    r.buf[1] = 'b';
    r.len = 2;
    try expectKey(r.parseOne().?, .alt_b);

    r.pos = 0;
    r.buf[0] = 0x1b;
    r.buf[1] = 'f';
    r.len = 2;
    try expectKey(r.parseOne().?, .alt_f);
}

test "parse ctrl-left ctrl-right" {
    var r = Reader.init(invalid_test_fd);
    const left = "\x1b[1;5D";
    @memcpy(r.buf[0..left.len], left);
    r.len = left.len;
    try expectKey(r.parseOne().?, .ctrl_left);

    r.pos = 0;
    const right = "\x1b[1;5C";
    @memcpy(r.buf[0..right.len], right);
    r.len = right.len;
    try expectKey(r.parseOne().?, .ctrl_right);
}

test "parse alt-d" {
    var r = Reader.init(invalid_test_fd);
    r.buf[0] = 0x1b;
    r.buf[1] = 'd';
    r.len = 2;
    try expectKey(r.parseOne().?, .alt_d);
}

test "parse alt-p as reverse model cycle" {
    // Windows Terminal sends alt keys ESC-prefixed; ESC "p" is the reverse
    // model cycle there.
    var r = Reader.init(invalid_test_fd);
    r.buf[0] = 0x1b;
    r.buf[1] = 'p';
    r.len = 2;
    switch (r.parseOne().?) {
        .model_prev => {},
        else => return error.TestUnexpectedResult,
    }
}

test "parse classic shift-ctrl-p as reverse model cycle" {
    // ESC [ 1 ; 6 P - the xterm form of Shift+Ctrl+P.
    var r = Reader.init(invalid_test_fd);
    const seq = "\x1b[1;6P";
    @memcpy(r.buf[0..seq.len], seq);
    r.len = seq.len;
    switch (r.parseOne().?) {
        .model_prev => {},
        else => return error.TestUnexpectedResult,
    }

    r.pos = 0;
    const alt = "\x1b[1;3P";
    @memcpy(r.buf[0..alt.len], alt);
    r.len = alt.len;
    switch (r.parseOne().?) {
        .model_prev => {},
        else => return error.TestUnexpectedResult,
    }
}

test "parse alt-y" {
    var r = Reader.init(invalid_test_fd);
    r.buf[0] = 0x1b;
    r.buf[1] = 'y';
    r.len = 2;
    try expectKey(r.parseOne().?, .alt_y);
}

test "parse ctrl-y" {
    var r = Reader.init(invalid_test_fd);
    r.buf[0] = 0x19;
    r.len = 1;
    try expectKey(r.parseOne().?, .ctrl_y);
}

test "parse ctrl-shift-z kitty protocol" {
    var r = Reader.init(invalid_test_fd);
    const seq = "\x1b[122;6u";
    @memcpy(r.buf[0..seq.len], seq);
    r.len = seq.len;
    try expectKey(r.parseOne().?, .ctrl_shift_z);
}

test "parse ctrl-close-bracket" {
    var r = Reader.init(invalid_test_fd);
    r.buf[0] = 0x1d;
    r.len = 1;
    try expectKey(r.parseOne().?, .ctrl_close_bracket);
}

test "Windows console wait handles standalone readers and committed Alt-numpad characters" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var wait: Reader.ConsoleWait = .{};
    const console = Reader.WSACreateEvent() orelse return error.ReadFailed;
    defer _ = Reader.WSACloseEvent(console);
    // Both the idle input handle and a deliberately excluded cooked line must
    // wait for their deadlines even when this reader has no wake sockets.
    for ([_]?std.os.windows.HANDLE{ console, null }) |maybe_handle| {
        const start = Reader.GetTickCount64();
        try std.testing.expect((try wait.wait(maybe_handle, 32)) == null);
        try std.testing.expect(Reader.GetTickCount64() -% start >= 15);
    }
    var alt = Reader.ConsoleInputRecord{ .event_type = 1, .event = .{ .key = .{
        .key_down = 0,
        .virtual_key_code = 0x12,
        .unicode_char = 0xe9,
    } } };
    try std.testing.expect(Reader.consoleCharactersPending(&.{alt}, 0x0200));
    try std.testing.expect(!Reader.consoleCharactersPending(&.{alt}, 0x0002));
    alt.event.key.virtual_key_code = 'E';
    try std.testing.expect(!Reader.consoleCharactersPending(&.{alt}, 0x0200));
}

test "Windows console wait wakes for either socket and detaches while leaving pending datagrams intact" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const a = try wake_pair.make();
    defer for (a) |fd| wake_pair.close(fd);
    const b = try wake_pair.make();
    defer for (b) |fd| wake_pair.close(fd);
    const sockets = [_]Reader.WsaPollFd{
        .{ .fd = a[0], .events = Reader.POLL_IN, .revents = 0 },
        .{ .fd = b[0], .events = Reader.POLL_IN, .revents = 0 },
    };
    const console = Reader.WSACreateEvent() orelse return error.ReadFailed;
    defer _ = Reader.WSACloseEvent(console);
    {
        var wait: Reader.ConsoleWait = .{};
        defer wait.deinit(&sockets);
        try wait.register(&sockets);
        try std.testing.expect((try wait.wait(console, 0)) == null);
        wake_pair.signal(b[1]);
        try std.testing.expectEqual(@as(usize, 1), (try wait.wait(console, 500)).?);
        // A simultaneous key can make the reader return without draining b.
    }
    {
        var next: Reader.ConsoleWait = .{};
        defer next.deinit(&sockets);
        try next.register(&sockets);
        try std.testing.expectEqual(@as(usize, 1), (try next.wait(console, 500)).?);
        wake_pair.drain(b[0]);
    }
    var last: Reader.ConsoleWait = .{};
    defer last.deinit(&sockets);
    try last.register(&sockets);
    wake_pair.signal(a[1]);
    try std.testing.expectEqual(@as(usize, 0), (try last.wait(console, 500)).?);
    wake_pair.drain(a[0]);
}

test "Windows paste batches service a ready wake without losing queued or following text" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const producer = struct {
        fn body(r: *Reader) !usize {
            const bytes = r.buf[r.len..];
            @memset(bytes, 'q');
            return bytes.len;
        }
    };
    const wake = try wake_pair.make();
    defer for (wake) |fd| wake_pair.close(fd);
    var r = Reader.initWithNotify(invalid_test_fd, wake[0]);
    defer r.deinit();
    r.inject("\x1b[200~");
    for (1..4) |batch| {
        wake_pair.signal(wake[1]);
        try std.testing.expect(r.nextWithRead(producer.body) == .notify);
        try std.testing.expectEqual(batch * 16 * 1024, r.paste_len);
    }
    r.inject("\x1b[201~z");
    const pasted = r.nextWithRead(producer.body);
    try std.testing.expect(pasted == .paste and pasted.paste.len == 48 * 1024);
    try std.testing.expect(std.mem.allEqual(u8, pasted.paste, 'q'));
    try expectKey(r.nextWithRead(producer.body), .{ .char = 'z' });
}

test "Windows input arriving between socket wakes is delivered before the idle deadline" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const win = struct {
        extern "kernel32" fn CreatePipe(r: *std.os.windows.HANDLE, w: *std.os.windows.HANDLE, attrs: ?*anyopaque, size: u32) callconv(.winapi) c_int;
        extern "kernel32" fn CloseHandle(handle: std.os.windows.HANDLE) callconv(.winapi) c_int;
        fn sendKey(write: std.os.windows.HANDLE) void {
            Reader.Sleep(50);
            var written: u32 = 0;
            _ = Reader.WriteFile(write, "x", 1, &written, null);
        }
    };
    var read: std.os.windows.HANDLE = undefined;
    var write: std.os.windows.HANDLE = undefined;
    if (win.CreatePipe(&read, &write, null, 0) == 0) return error.CreatePipeFailed;
    defer _ = win.CloseHandle(read);
    defer _ = win.CloseHandle(write);
    const wake = try wake_pair.make();
    defer wake_pair.close(wake[0]);
    defer wake_pair.close(wake[1]);

    var reader = Reader.initWithNotify(read, wake[0]);
    reader.wait_ms = 2000;
    const writer = try std.Thread.spawn(.{}, win.sendKey, .{write});
    defer writer.join();
    const started = Reader.GetTickCount64();
    try std.testing.expectEqual(@as(usize, 1), try reader.readReadyWindows());
    try std.testing.expectEqual(@as(u8, 'x'), reader.buf[0]);
    try std.testing.expect(Reader.GetTickCount64() -% started < 1000);

    // A ready wake is serviced ahead of redirected stdin, including EOF.
    var written: u32 = 0;
    try std.testing.expect(Reader.WriteFile(write, "y", 1, &written, null).toBool());
    wake_pair.signal(wake[1]);
    try std.testing.expectEqual(Reader.read_notify, try reader.readReadyWindows());
    // A second ready datagram cannot keep starved pipe bytes or EOF queued.
    wake_pair.signal(wake[1]);
    try std.testing.expectEqual(@as(usize, 1), try reader.readReadyWindows());
    try std.testing.expectEqual(@as(u8, 'y'), reader.buf[0]);
    try std.testing.expectEqual(Reader.read_notify, try reader.readReadyWindows());
    reader.wait_ms = 64;
    const idle_start = Reader.GetTickCount64();
    try std.testing.expectError(error.WouldBlock, reader.readReadyWindows());
    try std.testing.expect(Reader.GetTickCount64() -% idle_start >= reader.wait_ms);
}

test "reader emits notify event from notify fd" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    // posix.pipe2 harness mechanics; windows console input is term.zig territory.
    const in_pipe = try testPipe();
    defer _ = std.c.close(in_pipe[0]);
    defer _ = std.c.close(in_pipe[1]);

    const notify_pipe = try testPipe();
    defer _ = std.c.close(notify_pipe[0]);
    defer _ = std.c.close(notify_pipe[1]);

    var r = Reader.initWithNotify(in_pipe[0], notify_pipe[0]);
    const b = [_]u8{1};
    try testWrite(notify_pipe[1], &b);

    const ev = r.next();
    switch (ev) {
        .notify => {},
        else => return error.TestUnexpectedResult,
    }
}

test "reader notify does not drop stdin bytes" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    // posix.pipe2 harness mechanics; windows console input is term.zig territory.
    const in_pipe = try testPipe();
    defer _ = std.c.close(in_pipe[0]);
    defer _ = std.c.close(in_pipe[1]);

    const notify_pipe = try testPipe();
    defer _ = std.c.close(notify_pipe[0]);
    defer _ = std.c.close(notify_pipe[1]);

    var r = Reader.initWithNotify(in_pipe[0], notify_pipe[0]);

    const n = [_]u8{1};
    try testWrite(notify_pipe[1], &n);
    try testWrite(in_pipe[1], "x");

    const ev1 = r.next();
    switch (ev1) {
        .notify => {},
        else => return error.TestUnexpectedResult,
    }
    try expectKey(r.next(), .{ .char = 'x' });
}

test "reader emits notify from either notify fd" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    // posix.pipe2 harness mechanics; windows console input is term.zig territory.
    const in_pipe = try testPipe();
    defer _ = std.c.close(in_pipe[0]);
    defer _ = std.c.close(in_pipe[1]);

    const notify_a = try testPipe();
    defer _ = std.c.close(notify_a[0]);
    defer _ = std.c.close(notify_a[1]);

    const notify_b = try testPipe();
    defer _ = std.c.close(notify_b[0]);
    defer _ = std.c.close(notify_b[1]);

    var r = Reader.initWithNotify2(in_pipe[0], notify_a[0], notify_b[0]);
    const b = [_]u8{1};

    try testWrite(notify_a[1], &b);
    switch (r.next()) {
        .notify => {},
        else => return error.TestUnexpectedResult,
    }

    try testWrite(notify_b[1], &b);
    switch (r.next()) {
        .notify => {},
        else => return error.TestUnexpectedResult,
    }
}

test "parse multi-byte sequence: ctrl-c then arrow then char" {
    var r = Reader.init(invalid_test_fd);
    // Ctrl-C (0x03) + ESC[A (up) + 'z'
    const seq = "\x03\x1b[Az";
    @memcpy(r.buf[0..seq.len], seq);
    r.len = seq.len;
    try expectKey(r.parseOne().?, .ctrl_c);
    try expectKey(r.parseOne().?, .up);
    try expectKey(r.parseOne().?, .{ .char = 'z' });
}

test "parse CSI param sequences: delete, page-up, page-down" {
    var r = Reader.init(invalid_test_fd);
    // Delete (ESC[3~) + PageUp (ESC[5~) + PageDown (ESC[6~)
    const seq = "\x1b[3~\x1b[5~\x1b[6~";
    @memcpy(r.buf[0..seq.len], seq);
    r.len = seq.len;
    try expectKey(r.parseOne().?, .delete);
    try expectKey(r.parseOne().?, .page_up);
    try expectKey(r.parseOne().?, .page_down);
}

test "parse mixed ctrl keys and alt keys" {
    var r = Reader.init(invalid_test_fd);
    // Ctrl-A (0x01) + Alt-f (ESC f) + Tab (0x09)
    const seq = "\x01\x1bf\x09";
    @memcpy(r.buf[0..seq.len], seq);
    r.len = seq.len;
    try expectKey(r.parseOne().?, .ctrl_a);
    try expectKey(r.parseOne().?, .alt_f);
    try expectKey(r.parseOne().?, .tab);
}

// ============================================================
// Model cycling: Ctrl+P / Shift+Ctrl+P (slice m8)
// ============================================================

test "parse ctrl-p byte as model_next" {
    var r = Reader.init(invalid_test_fd);
    // Ctrl+P is C0 control code 16 (0x10), sent bare when the terminal has no
    // enhanced key protocol. One byte consumed, one model_next event.
    r.buf[0] = 0x10;
    r.len = 1;
    const ev = r.parseOne() orelse return error.TestUnexpectedResult;
    try expectModelEvent(ev, .next);
    try std.testing.expectEqual(@as(usize, 1), r.pos);
    try std.testing.expect(r.parseOne() == null); // buffer fully consumed
}

test "parse ctrl-p xterm modifyOtherKeys as model_next" {
    var r = Reader.init(invalid_test_fd);
    // xterm modifyOtherKeys: ESC [ 27 ; 5 ; 16 ~  (5 = Ctrl, 16 = C0 for P)
    const seq = "\x1b[27;5;16~";
    @memcpy(r.buf[0..seq.len], seq);
    r.len = seq.len;
    const ev = r.parseOne() orelse return error.TestUnexpectedResult;
    try expectModelEvent(ev, .next);
    try std.testing.expectEqual(seq.len, r.pos); // whole sequence consumed
    try std.testing.expect(r.parseOne() == null);
}

test "parse ctrl-p csi-u as model_next" {
    var r = Reader.init(invalid_test_fd);
    // CSI-u form: ESC [ 16 ; 5 u  (16 = C0 code for P, 5 = Ctrl)
    const seq = "\x1b[16;5u";
    @memcpy(r.buf[0..seq.len], seq);
    r.len = seq.len;
    const ev = r.parseOne() orelse return error.TestUnexpectedResult;
    try expectModelEvent(ev, .next);
    try std.testing.expectEqual(seq.len, r.pos);
    try std.testing.expect(r.parseOne() == null);
}

test "parse shift-ctrl-p xterm modifyOtherKeys as model_prev" {
    var r = Reader.init(invalid_test_fd);
    // ESC [ 27 ; 6 ; 16 ~  (6 = Shift+Ctrl, 16 = C0 code for P)
    const seq = "\x1b[27;6;16~";
    @memcpy(r.buf[0..seq.len], seq);
    r.len = seq.len;
    const ev = r.parseOne() orelse return error.TestUnexpectedResult;
    try expectModelEvent(ev, .prev);
    try std.testing.expectEqual(seq.len, r.pos);
    try std.testing.expect(r.parseOne() == null);
}

test "parse shift-ctrl-p csi-u as model_prev" {
    var r = Reader.init(invalid_test_fd);
    // ESC [ 16 ; 6 u  (16 = C0 code for P, 6 = Shift+Ctrl)
    const seq = "\x1b[16;6u";
    @memcpy(r.buf[0..seq.len], seq);
    r.len = seq.len;
    const ev = r.parseOne() orelse return error.TestUnexpectedResult;
    try expectModelEvent(ev, .prev);
    try std.testing.expectEqual(seq.len, r.pos);
    try std.testing.expect(r.parseOne() == null);
}

test "model cycle sequences do not eat following keys" {
    var r = Reader.init(invalid_test_fd);
    // Ctrl+P + 'a' + Shift+Ctrl+P + Ctrl+C: each model event must stop at the
    // sequence boundary so the next key still decodes as itself.
    const seq = "\x10" ++ "a" ++ "\x1b[27;6;16~" ++ "\x03";
    @memcpy(r.buf[0..seq.len], seq);
    r.len = seq.len;
    try expectModelEvent(r.parseOne().?, .next);
    try expectKey(r.parseOne().?, .{ .char = 'a' });
    try expectModelEvent(r.parseOne().?, .prev);
    try expectKey(r.parseOne().?, .ctrl_c);
    try std.testing.expectEqual(seq.len, r.pos);
    try std.testing.expect(r.parseOne() == null);
}

test "model cycle sequences wait for the rest of the sequence" {
    // A partial escape sequence must not be decoded as a model key; it has to
    // return null so the reader waits for more bytes, and must consume none.
    var r = Reader.init(invalid_test_fd);
    const seq = "\x1b[16;";
    @memcpy(r.buf[0..seq.len], seq);
    r.len = seq.len;
    try std.testing.expect(r.parseOne() == null);
    try std.testing.expectEqual(@as(usize, 0), r.pos);

    // Completing the sequence then yields the model event.
    const rest = "6u";
    @memcpy(r.buf[r.len..][0..rest.len], rest);
    r.len += rest.len;
    try expectModelEvent(r.parseOne().?, .prev);
    try std.testing.expectEqual(@as(usize, 7), r.pos);
}

test "incomplete model cycle modifyOtherKeys sequence returns null" {
    var r = Reader.init(invalid_test_fd);
    // Missing the trailing '~' of ESC [ 27 ; 6 ; 16 ~
    const seq = "\x1b[27;6;16";
    @memcpy(r.buf[0..seq.len], seq);
    r.len = seq.len;
    try std.testing.expect(r.parseOne() == null);
    try std.testing.expectEqual(@as(usize, 0), r.pos);
}

test "unrelated csi-u control codes are not model keys" {
    // Control code 18 (Ctrl+R) and other modifier values on control code 16 must
    // not be mistaken for Ctrl+P: they fall through to existing kitty handling.
    const cases = [_][]const u8{ "\x1b[18;5u", "\x1b[16;7u", "\x1b[16;1u", "\x1b[16;2u" };
    for (cases) |seq| {
        var r = Reader.init(invalid_test_fd);
        @memcpy(r.buf[0..seq.len], seq);
        r.len = seq.len;
        const ev = r.parseOne() orelse return error.TestUnexpectedResult;
        switch (ev) {
            .model_next, .model_prev => return error.TestUnexpectedResult,
            else => {},
        }
    }
}

test "existing key decoding still works after model cycle additions" {
    var r = Reader.init(invalid_test_fd);
    // A representative sample of every pre-existing decode path, to prove the
    // model-cycle work did not disturb them: control chars, arrows, SS3 arrows,
    // CSI-final keys, CSI params, alt keys, kitty CSI-u, mouse and UTF-8.
    const seq = "\x01" ++ "\x03" ++ "\x7f" ++ "\x1b[A" ++ "\x1b[B" ++ "\x1bOD" ++ "\x1bOC" ++
        "\x1b[3~" ++ "\x1b[H" ++ "\x1b[6~" ++ "\x1b[1;3A" ++ "\x1b[1;5D" ++
        "\x1bf" ++ "\x1b[112;6u" ++ "\x1b[<64;10;5M" ++ "z";
    @memcpy(r.buf[0..seq.len], seq);
    r.len = seq.len;

    try expectKey(r.parseOne().?, .ctrl_a);
    try expectKey(r.parseOne().?, .ctrl_c);
    try expectKey(r.parseOne().?, .backspace);
    try expectKey(r.parseOne().?, .up);
    try expectKey(r.parseOne().?, .down);
    try expectKey(r.parseOne().?, .left); // SS3 arrow left (ESC O D)
    try expectKey(r.parseOne().?, .right); // SS3 arrow right (ESC O C)
    try expectKey(r.parseOne().?, .delete);
    try expectKey(r.parseOne().?, .home);
    try expectKey(r.parseOne().?, .page_down);
    try expectKey(r.parseOne().?, .alt_up);
    try expectKey(r.parseOne().?, .ctrl_left);
    try expectKey(r.parseOne().?, .alt_f); // ESC f
    try expectKey(r.parseOne().?, .shift_ctrl_p); // kitty CSI-u, unchanged
    switch (r.parseOne().?) {
        .mouse => {},
        else => return error.TestUnexpectedResult,
    }
    try expectKey(r.parseOne().?, .{ .char = 'z' }); // UTF-8 tail after mouse event
    try std.testing.expect(r.parseOne() == null);
    try std.testing.expectEqual(seq.len, r.pos);
}

test "bracketed paste survives notifications, partial markers and overflow" {
    var r = Reader.init(invalid_test_fd);
    defer r.deinit();
    r.inject("\x1b[200~start\x1b[20");
    try std.testing.expect(r.nextWithRead(TestRead.notify) == .notify);
    r.inject("X");
    const chunk: [256]u8 = @splat('q');
    try std.testing.expect(r.nextWithRead(TestRead.timeout) == .none);
    for (0..257) |_| {
        r.inject(&chunk);
        try std.testing.expect(r.nextWithRead(TestRead.timeout) == .none);
    }
    r.inject("\xf0\x9f\x8c\xb1\x1b[201");
    try std.testing.expect(r.nextWithRead(TestRead.notify) == .notify);
    r.inject("~z");
    const ev = r.nextWithRead(TestRead.timeout);
    try std.testing.expect(ev == .paste);
    const prefix = "start\x1b[20X";
    try std.testing.expectEqualStrings(prefix, ev.paste[0..prefix.len]);
    const body_end = prefix.len + 257 * chunk.len;
    try std.testing.expect(std.mem.allEqual(u8, ev.paste[prefix.len..body_end], 'q'));
    try std.testing.expectEqualStrings("\xf0\x9f\x8c\xb1", ev.paste[body_end..]);
    try expectKey(r.nextWithRead(TestRead.timeout), .{ .char = 'z' });
}

test "bracketed paste still bypasses key decoding" {
    var r = Reader.init(invalid_test_fd);
    // A paste containing raw 0x10 must come back as paste content, never as a
    // model_next event: paste accumulation keeps its own path.
    const seq = "\x1b[200~a\x10b\x1b[201~";
    @memcpy(r.buf[0..seq.len], seq);
    r.len = seq.len;
    const ev = r.parseOne() orelse return error.TestUnexpectedResult;
    switch (ev) {
        .paste => |text| try std.testing.expectEqualStrings("a\x10b", text),
        else => return error.TestUnexpectedResult,
    }
    try std.testing.expect(!r.in_paste);
    try std.testing.expect(r.parseOne() == null);
}

test "every advertised hotkey is recognised by the input decoder" {
    // The hotkeys screen is rendered from hotkeys.entries. Each entry
    // carries the bytes that must trigger it, so a binding the decoder does
    // not know cannot be advertised.
    for (hotkeys.entries) |b| {
        var r = Reader.init(invalid_test_fd);
        @memcpy(r.buf[0..b.bytes.len], b.bytes);
        r.len = b.bytes.len;
        switch (b.expect) {
            .key => |expected| {
                const ev = r.parseOne() orelse {
                    std.debug.print("hotkey '{s}' produced no event\n", .{b.keys orelse "?"});
                    return error.TestUnexpectedResult;
                };
                switch (ev) {
                    .key => |got| {
                        // Key is a tagged union: compare the tags.
                        if (std.meta.activeTag(got) != std.meta.activeTag(expected)) {
                            std.debug.print("hotkey '{s}' decoded to the wrong key\n", .{b.keys orelse "?"});
                            return error.TestUnexpectedResult;
                        }
                    },
                    else => {
                        std.debug.print("hotkey '{s}' did not decode to a key\n", .{b.keys orelse "?"});
                        return error.TestUnexpectedResult;
                    },
                }
            },
            .model_next => {
                const ev = r.parseOne() orelse return error.TestUnexpectedResult;
                switch (ev) {
                    .model_next => {},
                    else => {
                        std.debug.print("hotkey '{s}' did not decode to model_next\n", .{b.keys orelse "?"});
                        return error.TestUnexpectedResult;
                    },
                }
            },
            .model_prev => {
                const ev = r.parseOne() orelse return error.TestUnexpectedResult;
                switch (ev) {
                    .model_prev => {},
                    else => {
                        std.debug.print("hotkey '{s}' did not decode to model_prev\n", .{b.keys orelse "?"});
                        return error.TestUnexpectedResult;
                    },
                }
            },
            .lone_esc => {
                // A lone ESC stays pending in the buffer; `next` delivers it
                // as the ESC key once no further input follows.
                try std.testing.expect(r.parseOne() == null);
                try std.testing.expect(r.buf[0] == 0x1b and r.len - r.pos == 1);
            },
        }
    }
}

test "every advertised hotkey of this host has a decoder" {
    // The screen shows the chords the registry picked for this host, and
    // every one of them must be a chord the decoder knows (KEY-09).
    const h = hotkeys.host();
    for (hotkeys.entries) |e| {
        if (!hotkeys.advertisedOn(e, h)) continue;
        if (e.id != null and !hotkeys.isCanonical(e, h)) continue;
        var r = Reader.init(invalid_test_fd);
        @memcpy(r.buf[0..e.bytes.len], e.bytes);
        r.len = e.bytes.len;
        switch (e.expect) {
            .key => |expected| {
                const ev = r.parseOne() orelse return error.TestUnexpectedResult;
                switch (ev) {
                    .key => |got| {
                        if (std.meta.activeTag(got) != std.meta.activeTag(expected)) {
                            std.debug.print("hotkey '{s}' decoded to the wrong key\n", .{e.keys orelse "?"});
                            return error.TestUnexpectedResult;
                        }
                    },
                    else => return error.TestUnexpectedResult,
                }
            },
            .model_next => {
                const ev = r.parseOne() orelse return error.TestUnexpectedResult;
                switch (ev) {
                    .model_next => {},
                    else => return error.TestUnexpectedResult,
                }
            },
            .model_prev => {
                const ev = r.parseOne() orelse return error.TestUnexpectedResult;
                switch (ev) {
                    .model_prev => {},
                    else => return error.TestUnexpectedResult,
                }
            },
            .lone_esc => {
                try std.testing.expect(r.parseOne() == null);
            },
        }
    }
}

/// Drive the decoder with the bytes of a case and check the event.
fn expectCase(c: hotkeys.Case, what: []const u8) !void {
    var r = Reader.init(invalid_test_fd);
    @memcpy(r.buf[0..c.bytes.len], c.bytes);
    r.len = c.bytes.len;
    switch (c.expect) {
        .key => |expected| {
            const ev = r.parseOne() orelse {
                std.debug.print("'{s}' produced no event\n", .{what});
                return error.TestUnexpectedResult;
            };
            switch (ev) {
                .key => |got| try std.testing.expectEqual(expected, got),
                else => {
                    std.debug.print("'{s}' did not decode to a key\n", .{what});
                    return error.TestUnexpectedResult;
                },
            }
        },
        .model_next => {
            const ev = r.parseOne() orelse return error.TestUnexpectedResult;
            switch (ev) {
                .model_next => {},
                else => {
                    std.debug.print("'{s}' did not decode to model_next\n", .{what});
                    return error.TestUnexpectedResult;
                },
            }
        },
        .model_prev => {
            const ev = r.parseOne() orelse return error.TestUnexpectedResult;
            switch (ev) {
                .model_prev => {},
                else => {
                    std.debug.print("'{s}' did not decode to model_prev\n", .{what});
                    return error.TestUnexpectedResult;
                },
            }
        },
        .lone_esc => {
            // A lone ESC stays pending in the buffer; `next` delivers it as
            // the ESC key once no further input follows.
            try std.testing.expect(r.parseOne() == null);
            try std.testing.expect(r.buf[0] == 0x1b and r.len - r.pos == 1);
        },
    }
}

test "every binding the startup hotkeys panel lists has a decoder" {
    // The startup panel is rendered from hotkeys.startup_rows, so every row
    // it prints names a binding the decoder can produce (KEY-09, S2-28).
    const h = hotkeys.host();
    for (hotkeys.startup_rows) |row| {
        if (row.ids.len > 0) {
            for (row.ids) |id| {
                const c = hotkeys.canonicalCase(id, h) orelse {
                    std.debug.print("the startup row '{s}' has no canonical binding\n", .{row.action});
                    return error.TestUnexpectedResult;
                };
                try expectCase(c, row.action);
            }
            continue;
        }
        // A row without an action must still carry the bytes that prove it
        // can fire.
        try std.testing.expect(row.cases.len > 0);
        for (row.cases) |c| try expectCase(c, row.action);
    }
}

test "parse alt-q as the dequeue chord" {
    var r = Reader.init(invalid_test_fd);
    const seq = "\x1bq";
    @memcpy(r.buf[0..seq.len], seq);
    r.len = seq.len;
    try expectKey(r.parseOne().?, .alt_q);
}

test "parse alt-z as the undo chord" {
    var r = Reader.init(invalid_test_fd);
    const seq = "\x1bz";
    @memcpy(r.buf[0..seq.len], seq);
    r.len = seq.len;
    try expectKey(r.parseOne().?, .alt_z);
}

test "parse ctrl-f as the search chord" {
    var r = Reader.init(invalid_test_fd);
    const seq = "\x06";
    @memcpy(r.buf[0..seq.len], seq);
    r.len = seq.len;
    try expectKey(r.parseOne().?, .ctrl_f);
}

test "parse ctrl-x as the copy chord" {
    var r = Reader.init(invalid_test_fd);
    const seq = "\x18";
    @memcpy(r.buf[0..seq.len], seq);
    r.len = seq.len;
    try expectKey(r.parseOne().?, .ctrl_x);
}

test "P17-D parse ctrl-s, ctrl-r and alt+r as the blackhole settings' chords" {
    // §6 R-12: the bare C0 bytes a terminal without the Kitty keyboard
    // protocol sends (`body.ts:371`, `:378`).
    var s = Reader.init(invalid_test_fd);
    const ctrl_s = "\x13";
    @memcpy(s.buf[0..ctrl_s.len], ctrl_s);
    s.len = ctrl_s.len;
    try expectKey(s.parseOne().?, .ctrl_s);

    var r = Reader.init(invalid_test_fd);
    const ctrl_r = "\x12";
    @memcpy(r.buf[0..ctrl_r.len], ctrl_r);
    r.len = ctrl_r.len;
    try expectKey(r.parseOne().?, .ctrl_r);

    // Windows Terminal sends the Alt form ESC-prefixed.
    var alt = Reader.init(invalid_test_fd);
    const alt_r = "\x1br";
    @memcpy(alt.buf[0..alt_r.len], alt_r);
    alt.len = alt_r.len;
    try expectKey(alt.parseOne().?, .alt_r);
}

test "P17-D parse ctrl-s, ctrl-r and alt+r in the Kitty keyboard protocol" {
    // §6 R-12: CSI-u `115;5u` = ctrl+s, `114;5u` = ctrl+r, `114;3u` = alt+r.
    const cases = [_]struct { seq: []const u8, want: editor.Key }{
        .{ .seq = "\x1b[115;5u", .want = .ctrl_s },
        .{ .seq = "\x1b[114;5u", .want = .ctrl_r },
        .{ .seq = "\x1b[114;3u", .want = .alt_r },
    };
    for (cases) |case| {
        var r = Reader.init(invalid_test_fd);
        @memcpy(r.buf[0..case.seq.len], case.seq);
        r.len = case.seq.len;
        try expectKey(r.parseOne().?, case.want);
    }
}

test "UX33 parse ctrl-home and ctrl-end" {
    var r = Reader.init(invalid_test_fd);
    const seq = "\x1b[1;5H";
    @memcpy(r.buf[0..seq.len], seq);
    r.len = seq.len;
    try expectKey(r.parseOne().?, .ctrl_home);
    var r2 = Reader.init(invalid_test_fd);
    const seq2 = "\x1b[1;5F";
    @memcpy(r2.buf[0..seq2.len], seq2);
    r2.len = seq2.len;
    try expectKey(r2.parseOne().?, .ctrl_end);
}

test "parse ctrl-up and ctrl-down as the prompt navigation chords" {
    var r = Reader.init(invalid_test_fd);
    const seq = "\x1b[1;5A";
    @memcpy(r.buf[0..seq.len], seq);
    r.len = seq.len;
    try expectKey(r.parseOne().?, .ctrl_up);

    var r2 = Reader.init(invalid_test_fd);
    const seq2 = "\x1b[1;5B";
    @memcpy(r2.buf[0..seq2.len], seq2);
    r2.len = seq2.len;
    try expectKey(r2.parseOne().?, .ctrl_down);
}

test "parse shift-ctrl-up and shift-ctrl-down as the POSIX prompt navigation chords" {
    var r = Reader.init(invalid_test_fd);
    const seq = "\x1b[1;6A";
    @memcpy(r.buf[0..seq.len], seq);
    r.len = seq.len;
    try expectKey(r.parseOne().?, .ctrl_shift_up);

    var r2 = Reader.init(invalid_test_fd);
    const seq2 = "\x1b[1;6B";
    @memcpy(r2.buf[0..seq2.len], seq2);
    r2.len = seq2.len;
    try expectKey(r2.parseOne().?, .ctrl_shift_down);
}

test "parse the kitty shift-ctrl-f as the search chord" {
    var r = Reader.init(invalid_test_fd);
    const seq = "\x1b[70;6u";
    @memcpy(r.buf[0..seq.len], seq);
    r.len = seq.len;
    try expectKey(r.parseOne().?, .ctrl_shift_f);
}

test "the kitty flags report is swallowed and notes the protocol" {
    // ESC [ ? 1 u is the answer to the protocol query: the terminal speaks
    // the Kitty keyboard protocol.
    const before = hotkeys.kitty_supported;
    defer hotkeys.kitty_supported = before;
    var r = Reader.init(invalid_test_fd);
    const seq = "\x1b[?1u";
    @memcpy(r.buf[0..seq.len], seq);
    r.len = seq.len;
    switch (r.parseOne().?) {
        .none => {},
        else => return error.TestUnexpectedResult,
    }
    try std.testing.expect(hotkeys.kitty_supported);
}

test "shortcut editor reads unmodified function keys from VT and Windows function key records" {
    inline for (.{ "15~", "17~", "18~", "19~", "20~" }, .{ .f5, .f6, .f7, .f8, .f9 }, 0..) |seq, key, i| {
        try expectKey(mapCsiParam(seq), key);
        if (builtin.os.tag == .windows) {
            const record = Reader.ConsoleInputRecord{ .event_type = 1, .event = .{ .key = .{ .key_down = 1, .repeat_count = 1, .virtual_key_code = 0x74 + i } } };
            try std.testing.expect(Reader.consoleCharactersPending(&.{record}, 0x0200));
        }
    }
}
