//! PZZ-10: the idle limit of a request whose body is still on its way.
//!
//! The kernel takes the whole body of a request long before a slow uplink has
//! carried it. These run the real request path (a provider client over
//! `http_client.retryLoopWithPolicy`, under a `Deadline`) against a loopback
//! peer that decides how fast the body leaves.
const std = @import("std");
const builtin = @import("builtin");
const iog = @import("iog");
const api = @import("api.zig");
const compat = @import("openai_compat.zig");
const callback = @import("oauth_callback.zig");
const timing = @import("deadline.zig");
const testing = std.testing;

pub const idle_ms = 800;
/// Long past the idle limit, so a request that waits for the peer shows.
const late_ms = 4 * idle_ms;
pub const body_bytes = 1_100_000;

const head = "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nConnection: close\r\n\r\n";
const answer = head ++
    "data: {\"choices\":[{\"index\":0,\"delta\":{\"role\":\"assistant\",\"content\":\"UPLOAD_DONE\"}}]}\n\n" ++
    "data: {\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"stop\"}]}\n\n" ++
    "data: [DONE]\n\n";

fn setRecvBuffer(handle: std.posix.fd_t, bytes: c_int) !void {
    if (builtin.os.tag == .windows) {
        const ws2 = struct {
            extern "ws2_32" fn setsockopt(s: usize, level: c_int, optname: c_int, optval: [*]const u8, optlen: c_int) callconv(.winapi) c_int;
        };
        if (ws2.setsockopt(@intFromPtr(handle), 0xffff, 0x1002, std.mem.asBytes(&bytes), @sizeOf(c_int)) != 0) return error.SetSockOpt;
        return;
    }
    try std.posix.setsockopt(handle, std.posix.SOL.SOCKET, std.posix.SO.RCVBUF, std.mem.asBytes(&bytes));
}

pub const SlowPeer = struct {
    const Mode = enum {
        /// Reads the body over several idle limits, then answers.
        slow,
        /// Reads the body at once, then says nothing until `late_ms`.
        silent,
        /// Reads a part of the body and then nothing more until `late_ms`.
        stalled,
        /// Answers before it has read the body.
        early,
    };

    listen: callback.Loopback,
    mode: Mode,
    done: std.Io.Event = .unset,
    /// Body bytes read when the client was done.
    got: usize = 0,
    want: usize = 0,
    failed: ?anyerror = null,
    /// What the user is told is left to send, read at each step of `slow`.
    clock: ?*const timing.RequestClock = null,
    shown: [64]u64 = undefined,
    shown_len: usize = 0,

    pub fn init(mode: Mode) !SlowPeer {
        var self = SlowPeer{ .listen = try callback.Loopback.init(0), .mode = mode };
        errdefer self.listen.deinit();
        // Accepted sockets inherit it. A small window keeps the body on the
        // sender's side, as a slow link does.
        try setRecvBuffer(if (builtin.os.tag == .windows) self.listen.listen.sock else self.listen.listen.server.socket.handle, 32 * 1024);
        return self;
    }

    /// True once the client is done: nothing more to wait for.
    fn pause(self: *SlowPeer, ms: i64) bool {
        self.done.waitTimeout(iog.get(), .{ .duration = .{ .raw = .fromMilliseconds(ms), .clock = .awake } }) catch return false;
        return true;
    }

    pub fn run(self: *SlowPeer) void {
        self.serve() catch |err| {
            // A client that gave up resets the connection under the peer.
            if (!self.done.isSet()) self.failed = err;
        };
    }

    fn serve(self: *SlowPeer) !void {
        if (!try self.listen.waitReadable(10_000)) return error.NoRequest;
        var peer = try self.listen.accept();
        defer peer.close();
        var buf: [32 * 1024]u8 = undefined;
        var len: usize = 0;
        const end = while (true) {
            if (len == buf.len) return error.HeadTooLong;
            const n = try peer.read(buf[len..][0..@min(1024, buf.len - len)], 10_000);
            if (n == 0) return error.NoRequest;
            len += n;
            if (std.mem.indexOf(u8, buf[0..len], "\r\n\r\n")) |at| break at + 4;
        };
        const name = "content-length: ";
        const at = (std.ascii.findIgnoreCase(buf[0..end], name) orelse return error.NoLength) + name.len;
        const eol = std.mem.indexOfPos(u8, buf[0..end], at, "\r\n").?;
        self.want = try std.fmt.parseInt(usize, buf[at..eol], 10);
        self.got = len - end;
        if (self.mode == .early) {
            try peer.writeAll(answer);
            _ = self.pause(late_ms);
            return;
        }
        while (self.got < self.want) {
            if (self.mode == .stalled and self.got > 128 * 1024) {
                _ = self.pause(late_ms);
                return;
            }
            const n = try peer.read(&buf, 10_000);
            if (n == 0) return error.ShortBody;
            self.got += n;
            // The client counts a part once its write has returned, which can be
            // after this thread has read the part: the count starts with it.
            if (self.clock) |clock| if (self.shown_len < self.shown.len) {
                const left = clock.unsent.load(.acquire);
                if (left != 0 or self.shown_len != 0) {
                    self.shown[self.shown_len] = left;
                    self.shown_len += 1;
                }
            };
            // Each step is a small part of the idle limit, all of them several.
            if (self.mode == .slow and self.pause(@intCast(n * 3 * idle_ms / self.want))) return;
        }
        if (self.mode == .silent and self.pause(late_ms)) return;
        try peer.writeAll(answer);
    }
};

const Outcome = struct {
    text: std.ArrayList(u8) = .empty,
    /// What the loop shows for a request the watcher ended.
    timeout: ?[]const u8 = null,
    failure: ?anyerror = null,
    elapsed_ms: i64 = 0,

    fn deinit(self: *Outcome) void {
        self.text.deinit(testing.allocator);
    }
};

/// One request of `bytes` of prompt, driven the way `core/loop.zig` does.
fn request(peer: *SlowPeer, bytes: usize, limit_ms: u64, clock: *timing.RequestClock, slot: ?*api.AbortSlot, cancel: ?*api.CancelSrc) !Outcome {
    const a = testing.allocator;
    var url: [64]u8 = undefined;
    const base = try std.fmt.bufPrint(&url, "http://127.0.0.1:{d}/v1", .{peer.listen.port()});
    var client = try compat.Client.init(a, .{
        .dialect = .chat_completions,
        .base_url = base,
        .api_key = "loopback-only",
        .pi = .{ .id = "m", .provider = "p", .base_url = base, .context_window = 32000, .max_tokens = 4096 },
    });
    defer client.deinit();
    const prompt = try a.alloc(u8, bytes);
    defer a.free(prompt);
    @memset(prompt, 'x');

    var out: Outcome = .{};
    errdefer out.deinit();
    const thread = try std.Thread.spawn(.{}, SlowPeer.run, .{peer});
    defer {
        peer.done.set(iog.get());
        thread.join();
    }
    const start = timing.nowMs();
    try drive(&out, &client.provider, prompt, limit_ms, clock, slot, cancel);
    out.elapsed_ms = timing.nowMs() - start;
    return out;
}

fn drive(out: *Outcome, provider: *api.Provider, prompt: []const u8, limit_ms: u64, clock: *timing.RequestClock, slot: ?*api.AbortSlot, cancel: ?*api.CancelSrc) !void {
    var d: timing.Deadline = .{};
    try d.begin(null, limit_ms, clock, slot, cancel);
    defer d.end();
    const stream = d.open(provider, .{
        .model = "m",
        .provider = "p",
        .msgs = &.{.{ .role = .user, .parts = &.{.{ .text = prompt }} }},
        .tools = &.{},
        .opts = .{},
    }, .{ .slot = d.slot, .cancel = d.poll(), .provider_retry = .{ .max_retries = 0 } }) catch |err| {
        if (d.expired()) out.timeout = d.message() else out.failure = err;
        return;
    };
    defer stream.deinit();
    d.slot.?.set(stream.aborter());
    defer d.slot.?.set(null);
    while (true) {
        const event = d.next(stream) catch |err| {
            if (d.expired()) out.timeout = d.message() else out.failure = err;
            return;
        };
        switch (event orelse break) {
            .text => |text| try out.text.appendSlice(testing.allocator, text),
            .err => return error.ProviderError,
            else => {},
        }
    }
}

const idle_message = "HTTP idle timeout. Retry or increase httpIdleTimeoutMs.";

fn expectAnswer(out: *const Outcome) !void {
    if (out.timeout) |message| {
        std.debug.print("the request ended after {d} ms: {s}\n", .{ out.elapsed_ms, message });
        return error.RequestTimedOut;
    }
    if (out.failure) |err| return err;
    try testing.expectEqualStrings("UPLOAD_DONE", out.text.items);
}

test "PZZ-10 a body that leaves slowly does not use up the idle limit of the answer" {
    var peer = try SlowPeer.init(.slow);
    defer peer.listen.deinit();
    var clock: timing.RequestClock = .{};
    peer.clock = &clock;
    var out = try request(&peer, body_bytes, idle_ms, &clock, null, null);
    defer out.deinit();
    if (peer.failed) |err| return err;
    try expectAnswer(&out);
    try testing.expectEqual(peer.want, peer.got);
    // The body alone outlasted the limit, or this proves nothing.
    try testing.expect(out.elapsed_ms > 2 * idle_ms);

    // The display counts down from about the whole body to nothing.
    const shown = peer.shown[0..peer.shown_len];
    try testing.expect(shown.len > 8);
    try testing.expect(shown[0] > body_bytes / 2 and shown[shown.len / 2] > 0);
    try testing.expect(shown[shown.len / 2] < shown[0]);
    for (shown[0 .. shown.len - 1], shown[1..]) |before, after| try testing.expect(after <= before);
    try testing.expectEqual(@as(u64, 0), clock.unsent.load(.acquire));
}

test "PZZ-10 a peer that took the whole body and stays silent still hits the idle limit" {
    var peer = try SlowPeer.init(.silent);
    defer peer.listen.deinit();
    var clock: timing.RequestClock = .{};
    var out = try request(&peer, body_bytes, idle_ms, &clock, null, null);
    defer out.deinit();
    if (peer.failed) |err| return err;
    try testing.expectEqualStrings(idle_message, out.timeout orelse return error.NoTimeout);
    try testing.expectEqual(peer.want, peer.got);
    try testing.expect(out.elapsed_ms >= idle_ms and out.elapsed_ms < late_ms);
}

// The first body fits in the send buffer, so the wait is for the answer. The
// second does not, so the wait is inside the write.
test "PZZ-10 a peer that stops reading the body ends in the idle timeout" {
    for ([_]usize{ body_bytes, 12 * body_bytes }) |bytes| {
        var peer = try SlowPeer.init(.stalled);
        defer peer.listen.deinit();
        var clock: timing.RequestClock = .{};
        var out = try request(&peer, bytes, idle_ms, &clock, null, null);
        defer out.deinit();
        if (peer.failed) |err| return err;
        try testing.expectEqualStrings(idle_message, out.timeout orelse return error.NoTimeout);
        try testing.expect(peer.got < peer.want);
        try testing.expect(out.elapsed_ms >= idle_ms and out.elapsed_ms < late_ms);
    }
}

test "PZZ-10 an answer that comes before the body has left is read at once" {
    var peer = try SlowPeer.init(.early);
    defer peer.listen.deinit();
    var clock: timing.RequestClock = .{};
    var out = try request(&peer, body_bytes, idle_ms, &clock, null, null);
    defer out.deinit();
    if (peer.failed) |err| return err;
    try expectAnswer(&out);
    try testing.expect(peer.got < peer.want);
    try testing.expect(out.elapsed_ms < idle_ms);
}

test "PZZ-10 canceling while the body leaves ends the request at once" {
    const User = struct {
        cancel_src: api.CancelSrc = .{ .vt = &api.CancelSrc.Bind(@This(), canceled).vt },
        flag: std.atomic.Value(bool) = .init(false),
        slot: api.AbortSlot = .{},

        fn canceled(self: *@This()) bool {
            return self.flag.load(.acquire);
        }
        fn stop(self: *@This()) void {
            iog.sleepNs(300 * std.time.ns_per_ms) catch return;
            self.flag.store(true, .release);
            self.slot.abort();
        }
    };
    for ([_]usize{ body_bytes, 12 * body_bytes }) |bytes| {
        var peer = try SlowPeer.init(.stalled);
        defer peer.listen.deinit();
        var user: User = .{};
        var clock: timing.RequestClock = .{};
        const thread = try std.Thread.spawn(.{}, User.stop, .{&user});
        defer thread.join();
        var out = try request(&peer, bytes, 60_000, &clock, &user.slot, &user.cancel_src);
        defer out.deinit();
        if (peer.failed) |err| return err;
        try testing.expect(out.timeout == null and out.failure != null);
        try testing.expect(out.elapsed_ms >= 250 and out.elapsed_ms < late_ms / 2);
    }
}
