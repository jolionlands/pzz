//! Test mock: scripted provider with canned responses.
const builtin = @import("builtin");
const std = @import("std");
const providers = @import("../core/providers.zig");
const wake_pair = @import("../core/wake_pair.zig");

pub const Step = union(enum) {
    ev: providers.Event,
    block: void,
};

/// One image the provider saw.
///
/// The request is gone by the time a test looks at it, so the mock copies
/// what it needs out of it: the media type and the size of the payload.
pub const CapturedImage = struct {
    mime_type: [64]u8 = std.mem.zeroes([64]u8),
    mime_len: usize = 0,
    data_len: usize = 0,
};

pub const ScriptedProvider = struct {
    provider: providers.Provider = .{ .vt = &provider_vt },
    stream: providers.Stream = .{ .vt = &StreamBind.vt },
    aborter: providers.Aborter = .{ .vt = &StreamBind.aborter_vt },
    steps: []const Step,
    idx: usize = 0,
    wake_r: std.posix.fd_t,
    wake_w: std.posix.fd_t,
    /// The image parts of the last request, in the order they were sent.
    captured: [8]CapturedImage = std.mem.zeroes([8]CapturedImage),
    captured_len: usize = 0,

    const provider_vt = providers.Provider.Vt{
        .start = providerStart,
    };

    const StreamBind = providers.Stream.BindAbortable(ScriptedProvider, streamNextImpl, streamDeinitImpl, streamAbortImpl);

    pub fn init(steps: []const Step) !ScriptedProvider {
        // wake_pair.make() is pipe2(NONBLOCK|CLOEXEC) on POSIX and the loopback
        // UDP socketpair on windows; identical wake semantics on both.
        const pipe = try wake_pair.make();
        return .{
            .steps = steps,
            .wake_r = pipe[0],
            .wake_w = pipe[1],
        };
    }

    pub fn deinit(self: *ScriptedProvider) void {
        wake_pair.close(self.wake_r);
        wake_pair.close(self.wake_w);
        self.* = undefined;
    }

    fn providerStart(p: *providers.Provider, req: providers.Request) !*providers.Stream {
        const self: *ScriptedProvider = @fieldParentPtr("provider", p);
        self.reset();
        self.capture(req);
        return &self.stream;
    }

    /// Copy the image parts of the request, so a test can ask what the model
    /// was shown.
    fn capture(self: *ScriptedProvider, req: providers.Request) void {
        self.captured_len = 0;
        for (req.msgs) |msg| {
            for (msg.parts) |part| {
                switch (part) {
                    .image => |img| {
                        if (self.captured_len >= self.captured.len) return;
                        const slot = &self.captured[self.captured_len];
                        const n = @min(img.mime_type.len, slot.mime_type.len);
                        @memcpy(slot.mime_type[0..n], img.mime_type[0..n]);
                        slot.mime_len = img.mime_type.len;
                        slot.data_len = img.data.len;
                        self.captured_len += 1;
                    },
                    else => {},
                }
            }
        }
    }

    fn streamNextImpl(self: *ScriptedProvider) anyerror!?providers.Event {
        if (self.idx >= self.steps.len) return null;
        const step = self.steps[self.idx];
        self.idx += 1;
        return switch (step) {
            .ev => |ev| ev,
            .block => blk: {
                // Block until the abort byte lands on the wake channel.
                // 0.17 dropped std.posix.poll/pollfd on windows (ws2_32 lost
                // the decls), so wait through WSAPoll there (same shim as
                // src/core/event_loop.zig).
                _ = try waitReadable(wake_pair.asSocket(self.wake_r), -1);
                wake_pair.drain(self.wake_r);
                break :blk null;
            },
        };
    }

    pub fn streamAbortImpl(self: *ScriptedProvider) void {
        wake_pair.signal(self.wake_w);
    }

    fn streamDeinitImpl(_: *ScriptedProvider) void {}

    fn reset(self: *ScriptedProvider) void {
        self.idx = 0;
        wake_pair.drain(self.wake_r);
    }
};

/// Readable-wait shim for the wake channel: WSAPoll on windows (0.17 std
/// removed the pollfd decls), poll(2) elsewhere.
const PollFd = extern struct { fd: wake_pair.Socket, events: i16, revents: i16 };
extern "ws2_32" fn WSAPoll(fdArray: [*]PollFd, fds: u32, timeout: i32) callconv(.winapi) i32;

fn waitReadable(fd: wake_pair.Socket, timeout_ms: i32) !usize {
    if (builtin.os.tag == .windows) {
        var fds = [_]PollFd{.{ .fd = fd, .events = 0x0300, .revents = 0 }}; // POLLRDNORM|POLLRDBAND
        const rc = WSAPoll(&fds, 1, timeout_ms);
        if (rc < 0) return error.PollFailed;
        return @intCast(rc);
    }
    var fds = [_]std.posix.pollfd{.{ .fd = fd, .events = std.posix.POLL.IN, .revents = 0 }};
    return std.posix.poll(fds[0..], timeout_ms);
}

test "scripted provider emits events then aborts blocked stream" {
    const steps = [_]Step{
        .{ .ev = .{ .text = "hello" } },
        .{ .block = {} },
    };
    var provider = try ScriptedProvider.init(steps[0..]);
    defer provider.deinit();

    var stream = try provider.provider.start(.{
        .model = "m",
        .provider = null,
        .msgs = &.{},
        .tools = &.{},
        .opts = .{},
    });
    defer stream.deinit();

    const one = (try stream.next()) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("hello", one.text);

    const thr = try std.Thread.spawn(.{}, ScriptedProvider.streamAbortImpl, .{&provider});
    defer thr.join();
    try std.testing.expect((try stream.next()) == null);
}
