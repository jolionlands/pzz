//! Real-binary PTY test: the Pi-profile TUI must paint streamed text while the
//! provider stream is still open, not only after it ends.
//!
//! The provider is a loopback chat-completions stub that flushes one SSE event
//! per `gap_ms`. Each snapshot is the vscreen grid (not the accumulated plain
//! text), so a word counts as visible only if it is on screen at that moment.
//!
//! The Pi TUI needs a real terminal on both ends: P-55 (pi's
//! `resolveAppMode`) runs a Pi-profile child in print mode when its stdin or
//! its stdout is not a terminal, and a print-mode run draws no TUI at all.
//! The Windows pipe pair is not a terminal, so the harness is picked per
//! host: the ConPTY on Windows (genuine console handles), the forkpty pty on
//! POSIX.
const std = @import("std");
const builtin = @import("builtin");
const core = @import("../core.zig");
const iog = @import("iog");
const harness = @import("pty_harness.zig");

const is_win = builtin.os.tag == .windows;

/// The harness that gives the child a terminal on both ends.
const H = harness.tui;
const InteractiveStep = H.InteractiveStep;

/// The startup needle: the Pi profile shows its short help line, the ConPTY
/// screen the footer.
const ready = if (is_win) "%/" else "startup help";
/// The key that submits a line: a console wants CR, a pty wants LF.
const enter = if (is_win) "\r" else "\n";

/// The ConPTY screen the test reads: 120x40, set here so the test does not
/// inherit the size another test left behind. The dump then carries the
/// stub's counters (Windows only).
fn setupConpty() void {
    if (comptime is_win) {
        harness.conpty.screen_cols = 120;
        harness.conpty.screen_rows = 40;
        harness.conpty.diag_hook = SlowSse.diag;
    }
}

fn teardownConpty() void {
    if (comptime is_win) harness.conpty.diag_hook = null;
}

/// Loopback chat-completions server that flushes one SSE event per `gap_ms`.
pub const SlowSse = struct {
    server: std.Io.net.Server,
    gap_ms: u64 = 500,
    header_delay_ms: u64 = 0,
    words: []const []const u8,
    /// Pre-JSON-escaped content chunks sent verbatim (no trailing space),
    /// before `words`. Lets a test stream CRLF, code fences, unicode.
    raw: []const []const u8 = &.{},
    /// Reasoning deltas sent before the answer words.
    thinking: []const []const u8 = &.{},
    /// Set before the unblock poke; serve drops the poke connection.
    stop: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    /// How many connections to serve. A queued steering or follow-up message
    /// starts a turn of its own, so a test that checks delivery needs a second
    /// answer.
    serves: usize = 1,
    first_tool_event: ?[]const u8 = null,
    /// The second connection's request, head and body, whole, for the delivery test. The steered
    /// text is near the end of the body, after the system prompt, and that prompt carries the
    /// context files pz finds above its working directory: a test runs inside the checkout, so
    /// the repository's own AGENTS.md is in it. A request that does not fit is not cut short;
    /// the stub stops answering and `second_len` stays 0.
    second_request: [128 * 1024]u8 = undefined,
    second_len: usize = 0,
    // Break only this fixture's session target after reading the request.
    refuse_session_in: ?std.Io.Dir = null,

    pub fn port(self: *const SlowSse) u16 {
        return self.server.socket.address.getPort();
    }

    fn send(fd: std.posix.fd_t, bytes: []const u8) !void {
        var off: usize = 0;
        while (off < bytes.len) off += try core.providers.oauth_callback.sockWrite(fd, bytes[off..]);
    }

    // Globals so the context-free ConPTY dump hook can report them.
    var g_accepted: std.atomic.Value(u32) = std.atomic.Value(u32).init(0);
    var g_req_bytes: std.atomic.Value(usize) = std.atomic.Value(usize).init(0);

    pub fn diag(alloc: std.mem.Allocator, out: *std.ArrayList(u8)) void {
        out.print(alloc, "stub: accepted={d} request_bytes={d}\n", .{
            g_accepted.load(.acquire), g_req_bytes.load(.acquire),
        }) catch {};
    }

    /// 0.17 Windows: accept cannot be interrupted and closing the listener
    /// trips `unreachable`, so poke it with a throwaway connection (same as
    /// http_mock.zig) and let serve drop it because `stop` is set.
    pub fn pokeJoin(self: *SlowSse, thread: std.Thread) void {
        self.stop.store(true, .release);
        var addr: std.Io.net.IpAddress = self.server.socket.address;
        if (addr.connect(iog.get(), .{ .mode = .stream })) |poke| {
            poke.close(iog.get());
        } else |_| {}
        thread.join();
    }

    pub fn serve(self: *SlowSse) void {
        var index: usize = 0;
        while (index < self.serves) : (index += 1) {
            if (!self.serveOnce(index)) return;
        }
    }

    fn serveOnce(self: *SlowSse, index: usize) bool {
        var conn = self.server.accept(iog.get()) catch return false;
        defer conn.socket.close(iog.get());
        if (self.stop.load(.acquire)) return false;
        _ = g_accepted.fetchAdd(1, .acq_rel);
        const fd = conn.socket.handle;
        var req: [128 * 1024]u8 = undefined;
        var len: usize = 0;
        var want: usize = std.math.maxInt(usize);
        while (len < req.len) {
            const n = core.providers.oauth_callback.sockRead(fd, req[len..], 30_000) catch return false;
            if (n == 0) break;
            len += n;
            _ = g_req_bytes.fetchAdd(n, .acq_rel);
            if (want == std.math.maxInt(usize)) {
                if (std.mem.indexOf(u8, req[0..len], "\r\n\r\n")) |he| {
                    const head = req[0..he];
                    const at = std.ascii.findIgnoreCase(head, "content-length:") orelse return false;
                    const rest = head[at + "content-length:".len ..];
                    const line = rest[0 .. std.mem.indexOfScalar(u8, rest, '\r') orelse rest.len];
                    want = he + 4 + (std.fmt.parseInt(usize, std.mem.trim(u8, line, " \t"), 10) catch return false);
                }
            }
            if (len >= want) break;
        }
        if (index == 0) if (self.refuse_session_in) |dir| {
            if (len < want) return false;
            dir.rename("save.jsonl", dir, "before.jsonl", iog.get()) catch |err| {
                std.debug.print("could not move fixture session: {s}\n", .{@errorName(err)});
                return false;
            };
            dir.createDir(iog.get(), "save.jsonl", .default_dir) catch |err| {
                std.debug.print("could not block fixture save: {s}\n", .{@errorName(err)});
                return false;
            };
        };
        if (index == 1) {
            // Cut at the buffer, the request would lose the steered text at its end, and the
            // test would blame steering for the stub's buffer.
            if (len < want or len > self.second_request.len) return false;
            self.second_len = len;
            @memcpy(self.second_request[0..len], req[0..len]);
        }
        if (self.header_delay_ms != 0) iog.sleepNs(self.header_delay_ms * std.time.ns_per_ms) catch return false;
        send(fd, "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nConnection: close\r\n\r\n") catch return false;
        if (index == 0) if (self.first_tool_event) |event| {
            send(fd, event) catch return false;
            send(fd, "\n\ndata: [DONE]\n\n") catch return false;
            conn.shutdown(iog.get(), .send) catch |err| {
                std.debug.print("fixture shutdown failed: {s}\n", .{@errorName(err)});
                return false;
            };
            return true;
        };
        var buf: [256]u8 = undefined;
        for (self.thinking) |w| {
            const ev = std.fmt.bufPrint(&buf, "data: {{\"choices\":[{{\"index\":0,\"delta\":{{\"role\":\"assistant\",\"reasoning_content\":\"{s} \"}}}}]}}\n\n", .{w}) catch return false;
            send(fd, ev) catch return false;
            iog.sleepNs(self.gap_ms * std.time.ns_per_ms) catch return false;
        }
        for (self.raw) |w| {
            var big: [8192]u8 = undefined;
            const ev = std.fmt.bufPrint(&big, "data: {{\"choices\":[{{\"index\":0,\"delta\":{{\"role\":\"assistant\",\"content\":\"{s}\"}}}}]}}\n\n", .{w}) catch return false;
            send(fd, ev) catch return false;
            iog.sleepNs(self.gap_ms * std.time.ns_per_ms) catch return false;
        }
        for (self.words) |w| {
            // With several connections the answer says which one it is, so a
            // test can wait for the queued turn's reply on screen.
            const ev = if (self.serves > 1)
                std.fmt.bufPrint(&buf, "data: {{\"choices\":[{{\"index\":0,\"delta\":{{\"role\":\"assistant\",\"content\":\"{s}{d} \"}}}}]}}\n\n", .{ w, index }) catch return false
            else
                std.fmt.bufPrint(&buf, "data: {{\"choices\":[{{\"index\":0,\"delta\":{{\"role\":\"assistant\",\"content\":\"{s} \"}}}}]}}\n\n", .{w}) catch return false;
            send(fd, ev) catch return false;
            iog.sleepNs(self.gap_ms * std.time.ns_per_ms) catch return false;
        }
        send(fd, "data: {\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"stop\"}]}\n\ndata: [DONE]\n\n") catch return false;
        conn.shutdown(iog.get(), .send) catch {};
        // A complete request has nothing to drain. Waiting for the peer
        // to close after [DONE] can time out and stop serving later turns.
        if (len >= want) return true;
        var drain: [256]u8 = undefined;
        _ = core.providers.oauth_callback.sockRead(fd, &drain, 2_000) catch return false;
        return true;
    }
};

test "MEM-PTY: a complete SSE reply does not require the client to close before the next turn" {
    // The Windows stdio socket reader has no receive timeout.
    if (is_win) return error.SkipZigTest;
    var stub = SlowSse{
        .server = try (try iog.net.parseIp("127.0.0.1", 0)).listen(iog.get(), .{ .reuse_address = true }),
        .words = &.{"marker"},
        .gap_ms = 0,
        .serves = 2,
    };
    defer stub.server.deinit(iog.get());
    const thread = try std.Thread.spawn(.{}, SlowSse.serve, .{&stub});
    defer stub.pokeJoin(thread);
    var addr = stub.server.socket.address;
    const first = try addr.connect(iog.get(), .{ .mode = .stream });
    defer first.close(iog.get());
    const second = try addr.connect(iog.get(), .{ .mode = .stream });
    defer second.close(iog.get());
    for ([_]std.posix.fd_t{ first.socket.handle, second.socket.handle }, [_][]const u8{ "marker0", "marker1" }) |fd, marker| {
        try SlowSse.send(fd, "POST / HTTP/1.1\r\nContent-Length: 2\r\n\r\n{}");
        var buf: [2048]u8 = undefined;
        var len: usize = 0;
        while (len < buf.len and std.mem.indexOf(u8, buf[0..len], "[DONE]") == null) {
            const n = try core.providers.oauth_callback.sockRead(fd, buf[len..], 4000);
            if (n == 0) break;
            len += n;
        }
        try std.testing.expect(std.mem.indexOf(u8, buf[0..len], marker) != null);
        try std.testing.expect(std.mem.indexOf(u8, buf[0..len], "[DONE]") != null);
    }
}

test "PTY Pi profile TUI shows streamed text progressively from a slow SSE stub" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try iog.makePath(tmp.dir, "home/.pz");
    try iog.makePath(tmp.dir, "profile");
    const cwd = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(cwd);
    const home = try iog.realpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    const profile = try iog.realpathAlloc(alloc, tmp.dir, "profile");
    defer alloc.free(profile);

    const words = [_][]const u8{ "alpha", "bravo", "charlie", "delta", "echo", "foxtrot" };
    var stub = SlowSse{
        .server = try (try iog.net.parseIp("127.0.0.1", 0)).listen(iog.get(), .{ .reuse_address = true }),
        .words = &words,
    };
    defer stub.server.deinit(iog.get());
    const models = try std.fmt.allocPrint(
        alloc,
        "{{\"providers\":{{\"acme\":{{\"baseUrl\":\"http://127.0.0.1:{d}/v1\",\"api\":\"openai-completions\",\"apiKey\":\"sk-x\"," ++
            "\"models\":[{{\"id\":\"m\",\"contextWindow\":32000,\"maxTokens\":4096}}]}}}}}}",
        .{stub.port()},
    );
    defer alloc.free(models);
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "profile/settings.json", .data = "{}" });
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "profile/models.json", .data = models });

    var env = try H.baseEnv(alloc, home);
    defer env.deinit();

    setupConpty();
    defer teardownConpty();

    const thread = try std.Thread.spawn(.{}, SlowSse.serve, .{&stub});
    const steps = [_]InteractiveStep{
        .{ .wait_for = .{ .text = ready, .timeout_ms = 15000 } },
        .{ .inject = "go" ++ enter },
        .{ .wait_for = .{ .text = "alpha", .timeout_ms = 10000 } },
        .{ .snapshot = "first" },
        .{ .wait_for = .{ .text = "charlie", .timeout_ms = 10000 } },
        .{ .snapshot = "mid" },
        .{ .wait_for = .{ .text = "foxtrot", .timeout_ms = 10000 } },
        .{ .snapshot = "end" },
        .{ .inject = "\x03\x03" },
        .{ .sleep = 500 },
    };
    var out = H.runPtyInteractive(alloc, cwd, &env, &.{
        "--pi-profile", profile, "--provider", "acme", "--model", "m", "--no-session",
    }, &steps) catch |err| {
        stub.pokeJoin(thread);
        return err;
    };
    defer out.deinit(alloc);
    stub.pokeJoin(thread);

    try std.testing.expectEqual(@as(usize, 3), out.snapshots.len);
    const g = out.snapshots;
    // First delta is on screen while five more are still to come.
    try std.testing.expect(std.mem.indexOf(u8, g[0].grid, "alpha") != null);
    try std.testing.expect(std.mem.indexOf(u8, g[0].grid, "foxtrot") == null);
    // Mid-stream: a later delta is on screen and the last one is not.
    try std.testing.expect(std.mem.indexOf(u8, g[1].grid, "charlie") != null);
    try std.testing.expect(std.mem.indexOf(u8, g[1].grid, "foxtrot") == null);
    try std.testing.expect(std.mem.indexOf(u8, g[2].grid, "foxtrot") != null);
}

test "UXR2-38 PTY: the first Esc during a slow stream aborts the turn" {
    // Pi (pi-escstream-120x40/02-three-seconds-after-esc): `Operation aborted`
    // and the spinner gone three seconds after one Esc. pz kept streaming
    // (`tok070 … tok074`, `── ⠋ Working ───`) because the lone 0x1b byte waited
    // in the decoder for a read timeout that a streaming turn never reaches.
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try iog.makePath(tmp.dir, "home/.pz");
    try iog.makePath(tmp.dir, "profile");
    const cwd = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(cwd);
    const home = try iog.realpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    const profile = try iog.realpathAlloc(alloc, tmp.dir, "profile");
    defer alloc.free(profile);

    // One delta every 60 ms: shorter than the reader's 100 ms poll timeout, so
    // a streaming turn's wake socket returns from every wait and the read path
    // never times out (pz's own `slow stream` runs one token every 50 ms).
    var word_buf: [80][8]u8 = undefined;
    var words: [80][]const u8 = undefined;
    for (&words, &word_buf, 0..) |*w, *buf, i| {
        w.* = try std.fmt.bufPrint(buf, "w{d:0>3}", .{i});
    }
    var stub = SlowSse{
        .server = try (try iog.net.parseIp("127.0.0.1", 0)).listen(iog.get(), .{ .reuse_address = true }),
        .gap_ms = 60,
        .words = &words,
    };
    defer stub.server.deinit(iog.get());
    const models = try std.fmt.allocPrint(
        alloc,
        "{{\"providers\":{{\"acme\":{{\"baseUrl\":\"http://127.0.0.1:{d}/v1\",\"api\":\"openai-completions\",\"apiKey\":\"sk-x\"," ++
            "\"models\":[{{\"id\":\"m\",\"contextWindow\":32000,\"maxTokens\":4096}}]}}}}}}",
        .{stub.port()},
    );
    defer alloc.free(models);
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "profile/settings.json", .data = "{}" });
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "profile/models.json", .data = models });

    var env = try H.baseEnv(alloc, home);
    defer env.deinit();

    setupConpty();
    defer teardownConpty();

    const thread = try std.Thread.spawn(.{}, SlowSse.serve, .{&stub});
    const steps = [_]InteractiveStep{
        .{ .wait_for = .{ .text = ready, .timeout_ms = 15000 } },
        .{ .inject = "go" ++ enter },
        .{ .wait_for = .{ .text = "w000", .timeout_ms = 10000 } },
        .{ .inject = "\x1b" },
        .{ .sleep = 3000 },
        .{ .snapshot = "three-seconds-after-esc" },
        .{ .inject = "\x03\x03" },
        .{ .sleep = 500 },
    };
    var out = H.runPtyInteractive(alloc, cwd, &env, &.{
        "--pi-profile", profile, "--provider", "acme", "--model", "m", "--no-session",
    }, &steps) catch |err| {
        stub.pokeJoin(thread);
        return err;
    };
    defer out.deinit(alloc);
    stub.pokeJoin(thread);

    try std.testing.expectEqual(@as(usize, 1), out.snapshots.len);
    const grid = out.snapshots[0].grid;
    try std.testing.expect(std.mem.indexOf(u8, grid, "Operation aborted") != null);
    try std.testing.expect(std.mem.indexOf(u8, grid, "Working") == null);
    // The stream stopped where the Esc found it; no later word arrived.
    try std.testing.expect(std.mem.indexOf(u8, grid, "w079") == null);
}

test "UXR2-32 PTY: Enter queues steering during a stream, Alt+Enter a follow-up, Alt+Up restores both" {
    // Pi (pi-steer-120x40/02-enter-while-streaming): ` Steering: steer me` and
    // ` ↳ Alt+Up to edit all queued messages` with the stream still running,
    // no `Operation aborted`. 03 adds ` Follow-up: follow up`; 04 says
    // ` Restored 2 queued messages to editor` and the editor holds
    // `steer me` / `follow up`. pz aborted the turn on Enter instead, and its
    // Alt+Up said `(queue is empty)`.
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try iog.makePath(tmp.dir, "home/.pz");
    try iog.makePath(tmp.dir, "profile");
    const cwd = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(cwd);
    const home = try iog.realpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    const profile = try iog.realpathAlloc(alloc, tmp.dir, "profile");
    defer alloc.free(profile);

    var word_buf: [40][8]u8 = undefined;
    var words: [40][]const u8 = undefined;
    for (&words, &word_buf, 0..) |*w, *buf, i| {
        w.* = try std.fmt.bufPrint(buf, "t{d:0>2}", .{i});
    }
    var stub = SlowSse{
        .server = try (try iog.net.parseIp("127.0.0.1", 0)).listen(iog.get(), .{ .reuse_address = true }),
        .gap_ms = 150,
        .words = &words,
    };
    defer stub.server.deinit(iog.get());
    const models = try std.fmt.allocPrint(
        alloc,
        "{{\"providers\":{{\"acme\":{{\"baseUrl\":\"http://127.0.0.1:{d}/v1\",\"api\":\"openai-completions\",\"apiKey\":\"sk-x\"," ++
            "\"models\":[{{\"id\":\"m\",\"contextWindow\":32000,\"maxTokens\":4096}}]}}}}}}",
        .{stub.port()},
    );
    defer alloc.free(models);
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "profile/settings.json", .data = "{}" });
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "profile/models.json", .data = models });

    var env = try H.baseEnv(alloc, home);
    defer env.deinit();

    setupConpty();
    defer teardownConpty();

    const thread = try std.Thread.spawn(.{}, SlowSse.serve, .{&stub});
    const steps = [_]InteractiveStep{
        .{ .wait_for = .{ .text = ready, .timeout_ms = 15000 } },
        .{ .inject = "go" ++ enter },
        .{ .wait_for = .{ .text = "t00", .timeout_ms = 10000 } },
        .{ .inject = "steer me" },
        .{ .inject = enter },
        .{ .sleep = 800 },
        .{ .snapshot = "enter-while-streaming" },
        .{ .inject = "follow up" },
        .{ .inject = "\x1b\r" }, // Alt+Enter
        .{ .sleep = 500 },
        .{ .snapshot = "alt-enter" },
        .{ .inject = "\x1b[1;3A" }, // Alt+Up
        .{ .sleep = 500 },
        .{ .snapshot = "alt-up-restore" },
        .{ .inject = "\x03\x03" },
        .{ .sleep = 500 },
    };
    var out = H.runPtyInteractive(alloc, cwd, &env, &.{
        "--pi-profile", profile, "--provider", "acme", "--model", "m", "--no-session",
    }, &steps) catch |err| {
        stub.pokeJoin(thread);
        return err;
    };
    defer out.deinit(alloc);
    stub.pokeJoin(thread);

    try std.testing.expectEqual(@as(usize, 3), out.snapshots.len);
    const g = out.snapshots;
    // Enter queued a steering message: Pi's pending area, and the turn runs on.
    try std.testing.expect(std.mem.indexOf(u8, g[0].grid, "Steering: steer me") != null);
    const restore_hint = if (@import("../modes/tui/hotkeys.zig").host().windowsKeybindings())
        "Alt+Q to edit all queued messages"
    else
        "Alt+Up to edit all queued messages";
    try std.testing.expect(std.mem.indexOf(u8, g[0].grid, restore_hint) != null);
    try std.testing.expect(std.mem.indexOf(u8, g[0].grid, "Operation aborted") == null);
    // Alt+Enter added a follow-up line next to it.
    try std.testing.expect(std.mem.indexOf(u8, g[1].grid, "Steering: steer me") != null);
    try std.testing.expect(std.mem.indexOf(u8, g[1].grid, "Follow-up: follow up") != null);
    // Alt+Up put both back into the editor, as Pi's status line says.
    try std.testing.expect(std.mem.indexOf(u8, g[2].grid, "Restored 2 queued messages to editor") != null);
    try std.testing.expect(std.mem.indexOf(u8, g[2].grid, "steer me") != null);
    try std.testing.expect(std.mem.indexOf(u8, g[2].grid, "follow up") != null);
    try std.testing.expect(std.mem.indexOf(u8, g[2].grid, "Steering:") == null);
}

test "UXR2-32 PTY: a queued steering message reaches the model after the turn" {
    // Pi queues the text into the run (`agent-session.js:1778` steer ->
    // `agent.steer`, delivered as a user message before the next LLM call,
    // `agent-loop.js:191-201`); either way the model sees `steer me` next.
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try iog.makePath(tmp.dir, "home/.pz");
    try iog.makePath(tmp.dir, "profile");
    const cwd = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(cwd);
    const home = try iog.realpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    const profile = try iog.realpathAlloc(alloc, tmp.dir, "profile");
    defer alloc.free(profile);

    const words = [_][]const u8{ "alpha", "bravo", "charlie", "delta", "echo" };
    var stub = SlowSse{
        .server = try (try iog.net.parseIp("127.0.0.1", 0)).listen(iog.get(), .{ .reuse_address = true }),
        .gap_ms = 150,
        .words = &words,
        .serves = 2,
    };
    defer stub.server.deinit(iog.get());
    const models = try std.fmt.allocPrint(
        alloc,
        "{{\"providers\":{{\"acme\":{{\"baseUrl\":\"http://127.0.0.1:{d}/v1\",\"api\":\"openai-completions\",\"apiKey\":\"sk-x\"," ++
            "\"models\":[{{\"id\":\"m\",\"contextWindow\":32000,\"maxTokens\":4096}}]}}}}}}",
        .{stub.port()},
    );
    defer alloc.free(models);
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "profile/settings.json", .data = "{}" });
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "profile/models.json", .data = models });

    var env = try H.baseEnv(alloc, home);
    defer env.deinit();

    setupConpty();
    defer teardownConpty();

    const thread = try std.Thread.spawn(.{}, SlowSse.serve, .{&stub});
    const steps = [_]InteractiveStep{
        .{ .wait_for = .{ .text = ready, .timeout_ms = 15000 } },
        .{ .inject = "go" ++ enter },
        .{ .wait_for = .{ .text = "alpha", .timeout_ms = 10000 } },
        .{ .inject = "steer me" },
        .{ .inject = enter },
        // The queued turn's answer is `alpha1` (the stub tags each connection).
        .{ .wait_for = .{ .text = "alpha1", .timeout_ms = 15000 } },
        .{ .snapshot = "steered-turn" },
        .{ .inject = "\x03\x03" },
        .{ .sleep = 500 },
    };
    var out = H.runPtyInteractive(alloc, cwd, &env, &.{
        "--pi-profile", profile, "--provider", "acme", "--model", "m", "--no-session",
    }, &steps) catch |err| {
        stub.pokeJoin(thread);
        return err;
    };
    defer out.deinit(alloc);
    stub.pokeJoin(thread);

    try std.testing.expect(stub.second_len > 0);
    try std.testing.expect(std.mem.indexOf(u8, stub.second_request[0..stub.second_len], "steer me") != null);
    try std.testing.expectEqual(@as(usize, 1), out.snapshots.len);
    try std.testing.expect(std.mem.indexOf(u8, out.snapshots[0].grid, "Operation aborted") == null);
}

test "PTY Pi profile TUI shows streamed thinking progressively from a slow SSE stub" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try iog.makePath(tmp.dir, "home/.pz");
    try iog.makePath(tmp.dir, "profile");
    const cwd = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(cwd);
    const home = try iog.realpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    const profile = try iog.realpathAlloc(alloc, tmp.dir, "profile");
    defer alloc.free(profile);

    const think = [_][]const u8{ "ponder", "muse", "reflect", "weigh", "deduce" };
    const words = [_][]const u8{ "alpha", "bravo" };
    var stub = SlowSse{
        .server = try (try iog.net.parseIp("127.0.0.1", 0)).listen(iog.get(), .{ .reuse_address = true }),
        .words = &words,
        .thinking = &think,
    };
    defer stub.server.deinit(iog.get());
    const models = try std.fmt.allocPrint(
        alloc,
        "{{\"providers\":{{\"acme\":{{\"baseUrl\":\"http://127.0.0.1:{d}/v1\",\"api\":\"openai-completions\",\"apiKey\":\"sk-x\"," ++
            "\"models\":[{{\"id\":\"m\",\"reasoning\":true,\"contextWindow\":32000,\"maxTokens\":4096}}]}}}}}}",
        .{stub.port()},
    );
    defer alloc.free(models);
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "profile/settings.json", .data = "{}" });
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "profile/models.json", .data = models });

    var env = try H.baseEnv(alloc, home);
    defer env.deinit();

    setupConpty();
    defer teardownConpty();

    const thread = try std.Thread.spawn(.{}, SlowSse.serve, .{&stub});
    const steps = [_]InteractiveStep{
        .{ .wait_for = .{ .text = ready, .timeout_ms = 15000 } },
        .{ .inject = "go" ++ enter },
        .{ .wait_for = .{ .text = "ponder", .timeout_ms = 10000 } },
        .{ .snapshot = "first" },
        .{ .wait_for = .{ .text = "reflect", .timeout_ms = 10000 } },
        .{ .snapshot = "mid" },
        .{ .wait_for = .{ .text = "bravo", .timeout_ms = 10000 } },
        .{ .snapshot = "end" },
        .{ .inject = "\x03\x03" },
        .{ .sleep = 500 },
    };
    var out = H.runPtyInteractive(alloc, cwd, &env, &.{
        "--pi-profile", profile, "--provider", "acme", "--model", "m", "--no-session",
    }, &steps) catch |err| {
        stub.pokeJoin(thread);
        return err;
    };
    defer out.deinit(alloc);
    stub.pokeJoin(thread);

    try std.testing.expectEqual(@as(usize, 3), out.snapshots.len);
    const g = out.snapshots;
    try std.testing.expect(std.mem.indexOf(u8, g[0].grid, "ponder") != null);
    try std.testing.expect(std.mem.indexOf(u8, g[0].grid, "deduce") == null);
    try std.testing.expect(std.mem.indexOf(u8, g[1].grid, "reflect") != null);
    try std.testing.expect(std.mem.indexOf(u8, g[1].grid, "deduce") == null);
    try std.testing.expect(std.mem.indexOf(u8, g[2].grid, "bravo") != null);
}

/// UXR2-44: the number of rows of a snapshot grid that are a full-width rule
/// (`─` only), and the indexes of the first and the last one.
fn ux44Rules(grid: []const u8, w: usize, first: *usize, last: *usize) usize {
    var n: usize = 0;
    first.* = 0;
    last.* = 0;
    var it = std.mem.splitScalar(u8, grid, '\n');
    var i: usize = 0;
    while (it.next()) |line| : (i += 1) {
        if (line.len == 0) continue;
        var view = std.unicode.Utf8View.init(line) catch continue;
        var cps = view.iterator();
        var cells: usize = 0;
        var all_rule = true;
        while (cps.nextCodepoint()) |cp| {
            cells += 1;
            if (cp != 0x2500) all_rule = false;
        }
        if (!all_rule or cells != w) continue;
        if (n == 0) first.* = i;
        last.* = i;
        n += 1;
    }
    return n;
}

/// UXR2-44: the grid of the snapshot `name` of a run at `cols`x`rows`, for the
/// two sizes the audit captured.
fn ux44Pin(cols: u16, rows: u16) void {
    if (comptime is_win) {
        harness.conpty.screen_cols = cols;
        harness.conpty.screen_rows = rows;
    } else {
        H.initial_cols = cols;
        H.initial_rows = rows;
    }
}

fn ux44Unpin() void {
    ux44Pin(120, 40);
}

test "UXR2-44 PTY 60x20: /settings is pi's panel and no chat cell is inside it" {
    // The audit (`pz-narrow-60x20/04-settings`) read ` Done.` between the
    // count and the description: the chat showed through the floating box.
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try iog.makePath(tmp.dir, "home/.pz");
    try iog.makePath(tmp.dir, "profile");
    const cwd = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(cwd);
    const home = try iog.realpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    const profile = try iog.realpathAlloc(alloc, tmp.dir, "profile");
    defer alloc.free(profile);

    const chunks = [_][]const u8{"Done. MARKERAA\\n\\n"};
    var stub = SlowSse{
        .server = try (try iog.net.parseIp("127.0.0.1", 0)).listen(iog.get(), .{ .reuse_address = true }),
        .gap_ms = 15,
        .words = &.{},
        .raw = &chunks,
    };
    defer stub.server.deinit(iog.get());
    const models = try std.fmt.allocPrint(
        alloc,
        "{{\"providers\":{{\"acme\":{{\"baseUrl\":\"http://127.0.0.1:{d}/v1\",\"api\":\"openai-completions\",\"apiKey\":\"sk-x\"," ++
            "\"models\":[{{\"id\":\"m\",\"contextWindow\":32000,\"maxTokens\":4096}}]}}}}}}",
        .{stub.port()},
    );
    defer alloc.free(models);
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "profile/settings.json", .data = "{}" });
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "profile/models.json", .data = models });

    var env = try H.baseEnv(alloc, home);
    defer env.deinit();
    ux44Pin(60, 20);
    defer ux44Unpin();

    const thread = try std.Thread.spawn(.{}, SlowSse.serve, .{&stub});
    const steps = [_]InteractiveStep{
        .{ .wait_for = .{ .text = ready, .timeout_ms = 20000 } },
        .{ .inject = "go" ++ enter },
        .{ .wait_for = .{ .text = "MARKERAA", .timeout_ms = 20000 } },
        .{ .sleep = 500 },
        .{ .inject = "/settings" ++ enter },
        .{ .wait_for = .{ .text = "Auto-compact", .timeout_ms = 10000 } },
        .{ .sleep = 500 },
        .{ .snapshot = "settings" },
        .{ .inject = "\x03\x03" },
        .{ .sleep = 500 },
    };
    var out = H.runPtyInteractive(alloc, cwd, &env, &.{
        "--pi-profile", profile, "--provider", "acme", "--model", "m", "--no-session",
    }, &steps) catch |err| {
        stub.pokeJoin(thread);
        return err;
    };
    defer out.deinit(alloc);
    stub.pokeJoin(thread);

    try std.testing.expectEqual(@as(usize, 1), out.snapshots.len);
    const grid = out.snapshots[0].grid;
    // Pi's settings selector: the labels are there.
    try std.testing.expect(std.mem.indexOf(u8, grid, "Auto-compact") != null);
    // Pi's `DynamicBorder`: a full-width rule, not a box's corner.
    var first: usize = 0;
    var last: usize = 0;
    try std.testing.expect(ux44Rules(grid, 60, &first, &last) >= 2);
    // The panel takes the whole slot at this size, so the chat's last line is
    // not on the screen at all — and certainly not inside the picker.
    try std.testing.expect(std.mem.indexOf(u8, grid, "Done.") == null);
}

test "UXR2-44 PTY 120x40: /tree sits below the chat and nothing of it is inside" {
    // The audit (`pz-cmds/08-tree`) read ` (2/2)emo-name`: the panel was
    // painted over the frame's top rows and the chat stayed under it.
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try iog.makePath(tmp.dir, "home/.pz");
    try iog.makePath(tmp.dir, "profile");
    const cwd = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(cwd);
    const home = try iog.realpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    const profile = try iog.realpathAlloc(alloc, tmp.dir, "profile");
    defer alloc.free(profile);

    const chunks = [_][]const u8{"MARKERAA from the stub\\n\\n"};
    var stub = SlowSse{
        .server = try (try iog.net.parseIp("127.0.0.1", 0)).listen(iog.get(), .{ .reuse_address = true }),
        .gap_ms = 15,
        .words = &.{},
        .raw = &chunks,
    };
    defer stub.server.deinit(iog.get());
    const models = try std.fmt.allocPrint(
        alloc,
        "{{\"providers\":{{\"acme\":{{\"baseUrl\":\"http://127.0.0.1:{d}/v1\",\"api\":\"openai-completions\",\"apiKey\":\"sk-x\"," ++
            "\"models\":[{{\"id\":\"m\",\"contextWindow\":32000,\"maxTokens\":4096}}]}}}}}}",
        .{stub.port()},
    );
    defer alloc.free(models);
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "profile/settings.json", .data = "{}" });
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "profile/models.json", .data = models });

    var env = try H.baseEnv(alloc, home);
    defer env.deinit();
    ux44Pin(120, 40);
    defer ux44Unpin();

    const thread = try std.Thread.spawn(.{}, SlowSse.serve, .{&stub});
    const steps = [_]InteractiveStep{
        .{ .wait_for = .{ .text = ready, .timeout_ms = 20000 } },
        .{ .inject = "hello" ++ enter },
        .{ .wait_for = .{ .text = "MARKERAA", .timeout_ms = 20000 } },
        // MARKERAA arrives in a delta. The provider can still be streaming
        // or the session finishing, when /name correctly refuses to run.
        if (is_win) .{ .wait_gone = .{ .text = "Streaming" } } else .{ .wait_for = .{ .text = "Streaming", .visible = false } },
        if (is_win) .{ .wait_gone = .{ .text = "Working" } } else .{ .wait_for = .{ .text = "Working", .visible = false } },
        if (is_win) .{ .wait_gone = .{ .text = "Finishing" } } else .{ .wait_for = .{ .text = "Finishing", .visible = false } },
        // A transcript line the tree does not repeat: the audit's leftover.
        .{ .inject = "/name demo-name" ++ enter },
        .{ .wait_for = .{ .text = "Session name set", .timeout_ms = 10000 } },
        .{ .sleep = 400 },
        .{ .inject = "/tree" ++ enter },
        .{ .wait_for = .{ .text = "Session Tree", .timeout_ms = 10000 } },
        .{ .sleep = 500 },
        .{ .snapshot = "tree" },
        .{ .inject = "\x03\x03" },
        .{ .sleep = 500 },
    };
    var out = H.runPtyInteractive(alloc, cwd, &env, &.{
        "--pi-profile", profile, "--provider", "acme", "--model", "m",
    }, &steps) catch |err| {
        stub.pokeJoin(thread);
        return err;
    };
    defer out.deinit(alloc);
    stub.pokeJoin(thread);

    try std.testing.expectEqual(@as(usize, 1), out.snapshots.len);
    const grid = out.snapshots[0].grid;
    var first: usize = 0;
    var last: usize = 0;
    const rules = ux44Rules(grid, 120, &first, &last);
    try std.testing.expect(rules >= 2);

    // The chat keeps the rows above the panel: its last line is above the
    // panel's opening rule, the panel's title below it.
    var it = std.mem.splitScalar(u8, grid, '\n');
    var i: usize = 0;
    var name_row: ?usize = null;
    var title_row: ?usize = null;
    while (it.next()) |line| : (i += 1) {
        // The footer repeats the session name; only the transcript's line
        // carries the whole `Session name set: …` sentence.
        if (std.mem.indexOf(u8, line, "Session name set") != null) name_row = i;
        if (std.mem.indexOf(u8, line, "Session Tree") != null) title_row = i;
    }
    try std.testing.expect(name_row != null);
    try std.testing.expect(title_row != null);
    try std.testing.expect(name_row.? < first);
    try std.testing.expect(title_row.? > first and title_row.? < last);

    // No row between the panel's two rules carries a line of the chat.
    it = std.mem.splitScalar(u8, grid, '\n');
    i = 0;
    while (it.next()) |line| : (i += 1) {
        if (i <= first or i >= last) continue;
        try std.testing.expect(std.mem.indexOf(u8, line, "Session name set") == null);
        try std.testing.expect(std.mem.indexOf(u8, line, "MARKERAA chat") == null);
    }
}

test "UXR2-46 PTY: /hotkeys on screen is pi's table, not a two-column list" {
    // The audit's snapshot of pz showed a plain two-column list; Pi prints a
    // bordered markdown table (`├───────┼──────…┤`,
    // `Ctrl+X │ Copy selection or last assistant message`).
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try iog.makePath(tmp.dir, "home/.pz");
    try iog.makePath(tmp.dir, "profile");
    const cwd = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(cwd);
    const home = try iog.realpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    const profile = try iog.realpathAlloc(alloc, tmp.dir, "profile");
    defer alloc.free(profile);
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "profile/settings.json", .data = "{}" });
    // A model, so the run starts: /hotkeys never reaches the provider.
    const models = try std.fmt.allocPrint(
        alloc,
        "{{\"providers\":{{\"acme\":{{\"baseUrl\":\"http://127.0.0.1:1/v1\",\"api\":\"openai-completions\",\"apiKey\":\"sk-x\"," ++
            "\"models\":[{{\"id\":\"m\",\"contextWindow\":32000,\"maxTokens\":4096}}]}}}}}}",
        .{},
    );
    defer alloc.free(models);
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "profile/models.json", .data = models });

    var env = try H.baseEnv(alloc, home);
    defer env.deinit();
    ux44Pin(120, 40);
    defer ux44Unpin();

    const steps = [_]InteractiveStep{
        .{ .wait_for = .{ .text = ready, .timeout_ms = 20000 } },
        .{ .inject = "/hotkeys" ++ enter },
        .{ .wait_for = .{ .text = "Copy selection or last assistant message", .timeout_ms = 10000 } },
        .{ .sleep = 500 },
        .{ .snapshot = "hotkeys" },
        .{ .inject = "\x03\x03" },
        .{ .sleep = 500 },
    };
    var out = H.runPtyInteractive(alloc, cwd, &env, &.{
        "--pi-profile", profile, "--offline", "--provider", "acme", "--model", "m", "--no-session",
    }, &steps) catch |err| return err;
    defer out.deinit(alloc);

    try std.testing.expectEqual(@as(usize, 1), out.snapshots.len);
    const grid = out.snapshots[0].grid;
    // Pi's table chrome and pi's texts.
    try std.testing.expect(std.mem.indexOf(u8, grid, "\xe2\x94\x9c") != null); // ├
    try std.testing.expect(std.mem.indexOf(u8, grid, "\xe2\x94\xbc") != null); // ┼
    try std.testing.expect(std.mem.indexOf(u8, grid, "\xe2\x94\x82 Ctrl+X") != null); // │ Ctrl+X
    try std.testing.expect(std.mem.indexOf(u8, grid, "Copy selection or last assistant message") != null);
    try std.testing.expect(std.mem.indexOf(u8, grid, "unreliable under ConPTY") == null);
    try std.testing.expect(std.mem.indexOf(u8, grid, "Copy message to clipboard") == null);
}

/// UXR2-46b: the grid a Pi-profile `/hotkeys` run leaves on screen at
/// `cols`x`rows`, newline-separated, owned by the caller.
///
/// The screen is tall enough for the whole document: at 120x40 only its tail
/// (the Other table and the closing rule) is on screen, which is what the
/// audit's snapshots showed.
fn ux46bGrid(alloc: std.mem.Allocator, cols: u16, rows: u16) ![]u8 {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try iog.makePath(tmp.dir, "home/.pz");
    try iog.makePath(tmp.dir, "profile");
    const cwd = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(cwd);
    const home = try iog.realpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    const profile = try iog.realpathAlloc(alloc, tmp.dir, "profile");
    defer alloc.free(profile);
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "profile/settings.json", .data = "{}" });
    const models = try std.fmt.allocPrint(
        alloc,
        "{{\"providers\":{{\"acme\":{{\"baseUrl\":\"http://127.0.0.1:1/v1\",\"api\":\"openai-completions\",\"apiKey\":\"sk-x\"," ++
            "\"models\":[{{\"id\":\"m\",\"contextWindow\":32000,\"maxTokens\":4096}}]}}}}}}",
        .{},
    );
    defer alloc.free(models);
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "profile/models.json", .data = models });

    var env = try H.baseEnv(alloc, home);
    defer env.deinit();
    ux44Pin(cols, rows);
    defer ux44Unpin();

    const steps = [_]InteractiveStep{
        .{ .wait_for = .{ .text = ready, .timeout_ms = 20000 } },
        .{ .inject = "/hotkeys" ++ enter },
        // The last row of pi's Other table, so the whole document is drawn.
        .{ .wait_for = .{ .text = "Run bash command (excluded from context)", .timeout_ms = 10000 } },
        .{ .sleep = 500 },
        .{ .snapshot = "hotkeys" },
        .{ .inject = "\x03\x03" },
        .{ .sleep = 500 },
    };
    var out = try H.runPtyInteractive(alloc, cwd, &env, &.{
        "--pi-profile", profile, "--offline", "--provider", "acme", "--model", "m", "--no-session",
    }, &steps);
    defer out.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), out.snapshots.len);
    return alloc.dupe(u8, out.snapshots[0].grid);
}

/// UXR2-46b: the 0-based cell column of the first `cp` in a grid row.
fn ux46bCol(line: []const u8, cp: u21) ?usize {
    var view = std.unicode.Utf8View.init(line) catch return null;
    var it = view.iterator();
    var col: usize = 0;
    while (it.nextCodepoint()) |c| : (col += 1) {
        if (c == cp) return col;
    }
    return null;
}

/// UXR2-46b: the 0-based cell column of the last `cp` in a grid row.
fn ux46bLastCol(line: []const u8, cp: u21) ?usize {
    var view = std.unicode.Utf8View.init(line) catch return null;
    var it = view.iterator();
    var col: usize = 0;
    var found: ?usize = null;
    while (it.nextCodepoint()) |c| : (col += 1) {
        if (c == cp) found = col;
    }
    return found;
}

/// UXR2-46b: the 0-based cell column the text `needle` starts at in a row.
fn ux46bTextCol(line: []const u8, needle: []const u8) ?usize {
    const at = std.mem.indexOf(u8, line, needle) orelse return null;
    var view = std.unicode.Utf8View.init(line[0..at]) catch return null;
    var it = view.iterator();
    var col: usize = 0;
    while (it.nextCodepoint()) |_| col += 1;
    return col;
}

/// UXR2-46b: one row of a grid.
fn ux46bRowAt(grid: []const u8, idx: usize) ?[]const u8 {
    var it = std.mem.splitScalar(u8, grid, '\n');
    var i: usize = 0;
    while (it.next()) |line| : (i += 1) {
        if (i == idx) return line;
    }
    return null;
}

/// UXR2-46b: the index of the first grid row that draws `cp`.
fn ux46bRowWith(grid: []const u8, cp: u21) ?usize {
    var it = std.mem.splitScalar(u8, grid, '\n');
    var i: usize = 0;
    while (it.next()) |line| : (i += 1) {
        if (ux46bCol(line, cp) != null) return i;
    }
    return null;
}

/// UXR2-46b: the index of the first grid row that carries `needle`.
fn ux46bRowText(grid: []const u8, needle: []const u8) ?usize {
    var it = std.mem.splitScalar(u8, grid, '\n');
    var i: usize = 0;
    while (it.next()) |line| : (i += 1) {
        if (std.mem.indexOf(u8, line, needle) != null) return i;
    }
    return null;
}

test "UXR2-46b PTY: /hotkeys is drawn where pi's DynamicBorder and Markdown put it" {
    // pi's `handleHotkeysCommand` (`interactive-mode.js:5765-5771`) adds six
    // components to the chat container:
    //   this.chatContainer.addChild(new Spacer(1));
    //   this.chatContainer.addChild(new DynamicBorder());
    //   this.chatContainer.addChild(new ThemedText(() => theme.bold(theme.fg("accent", "Keyboard Shortcuts")), 1, 0));
    //   this.chatContainer.addChild(new Spacer(1));
    //   this.chatContainer.addChild(new Markdown(hotkeys.trim(), 1, 1, this.getMarkdownThemeWithSettings()));
    //   this.chatContainer.addChild(new DynamicBorder());
    // `DynamicBorder.render` (`components/dynamic-border.js`) is
    //   return [this.color("─".repeat(Math.max(1, width)))];
    // so both rules span the terminal from column 0, and `Markdown.render`
    // (`pi-tui/dist/components/markdown.js:209`, `:253-262`)
    //   const contentWidth = Math.max(1, width - this.paddingX * 2);
    //   const leftMargin = " ".repeat(this.paddingX);
    //   const rightMargin = " ".repeat(this.paddingX);
    //   const lineWithMargins = leftMargin + line + rightMargin;
    // puts every markdown row — the title, the section headings and the
    // table's `┌` — at column 1, with a content width of `width - 2`. pz drew
    // the whole document one column in (the transcript's own left padding on
    // top of the markdown one) and its rules one column short of the width.
    const alloc = std.testing.allocator;
    const Case = struct {
        cols: u16,
        rows: u16,
        /// The 0-based column of the Navigation table's right border. pi's
        /// `renderTable` (`markdown.js:696-838`) gives the Key column its
        /// natural 53 cells and the Action column 28 at 120 columns (53 + 28
        /// + the 3 * 2 + 1 cells of the borders = 88), both fitted naturally
        /// out of a content width of 118; at 80 columns (content width 78)
        /// the longest-word minimums 26 + 9 grow to 48 + 23, so the table's
        /// last cell is column 78.
        right: usize,
    };
    inline for ([_]Case{
        .{ .cols = 120, .rows = 130, .right = 88 },
        .{ .cols = 80, .rows = 130, .right = 78 },
    }) |c| {
        const grid = try ux46bGrid(alloc, c.cols, c.rows);
        defer alloc.free(grid);

        // Both DynamicBorder rules: nothing but `─`, from column 0 across the
        // full terminal width. `ux44Rules` counts only rows that are exactly
        // `cols` rule cells, so a rule that starts at column 1 or is one
        // column short does not count.
        var first: usize = 0;
        var last: usize = 0;
        try std.testing.expect(ux44Rules(grid, c.cols, &first, &last) >= 2);

        // The title: pi's `ThemedText(…, 1, 0)` is the markdown's
        // one-column padding, so the text starts at column 1.
        const title_row = ux46bRowText(grid, "Keyboard Shortcuts") orelse return error.TestUnexpectedResult;
        try std.testing.expectEqual(
            @as(usize, 1),
            ux46bTextCol(ux46bRowAt(grid, title_row).?, "Keyboard Shortcuts").?,
        );

        // The section heading: markdown's left margin, column 1.
        const nav_row = ux46bRowText(grid, "Navigation") orelse return error.TestUnexpectedResult;
        try std.testing.expectEqual(
            @as(usize, 1),
            ux46bTextCol(ux46bRowAt(grid, nav_row).?, "Navigation").?,
        );

        // The Navigation table: `┌` at column 1, `┐` at pi's last column.
        const top_idx = ux46bRowWith(grid, 0x250c) orelse return error.TestUnexpectedResult;
        const top = ux46bRowAt(grid, top_idx).?;
        try std.testing.expectEqual(@as(usize, 1), ux46bCol(top, 0x250c).?);
        try std.testing.expectEqual(c.right, ux46bCol(top, 0x2510).?);

        // Its header row: `│ Key │ Action │` from column 1 to the same last
        // column, with one space of padding inside the borders.
        const header = ux46bRowAt(grid, top_idx + 1) orelse return error.TestUnexpectedResult;
        try std.testing.expect(std.mem.indexOf(u8, header, "Key") != null);
        try std.testing.expectEqual(@as(usize, 1), ux46bCol(header, 0x2502).?);
        try std.testing.expectEqual(c.right, ux46bLastCol(header, 0x2502).?);
    }
}

/// UXR2-55/UXR2-46c: the grid a Pi-profile run of the slash command `cmd`
/// leaves on screen at `cols`x`rows`, newline-separated, owned by the caller.
///
/// The screen is tall enough for the whole document, so the rows the finding is
/// about (the leading rule, the title and the first markdown row) are on it.
fn ux55Grid(alloc: std.mem.Allocator, cols: u16, rows: u16, cmd: []const u8, needle: []const u8) ![]u8 {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try iog.makePath(tmp.dir, "home/.pz");
    try iog.makePath(tmp.dir, "profile");
    const cwd = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(cwd);
    const home = try iog.realpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    const profile = try iog.realpathAlloc(alloc, tmp.dir, "profile");
    defer alloc.free(profile);
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "profile/settings.json", .data = "{}" });
    const models = try std.fmt.allocPrint(
        alloc,
        "{{\"providers\":{{\"acme\":{{\"baseUrl\":\"http://127.0.0.1:1/v1\",\"api\":\"openai-completions\",\"apiKey\":\"sk-x\"," ++
            "\"models\":[{{\"id\":\"m\",\"contextWindow\":32000,\"maxTokens\":4096}}]}}}}}}",
        .{},
    );
    defer alloc.free(models);
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "profile/models.json", .data = models });

    var env = try H.baseEnv(alloc, home);
    defer env.deinit();
    ux44Pin(cols, rows);
    defer ux44Unpin();

    const line = try std.fmt.allocPrint(alloc, "{s}{s}", .{ cmd, enter });
    defer alloc.free(line);

    const steps = [_]InteractiveStep{
        .{ .wait_for = .{ .text = ready, .timeout_ms = 20000 } },
        .{ .inject = line },
        .{ .wait_for = .{ .text = needle, .timeout_ms = 20000 } },
        .{ .sleep = 700 },
        .{ .snapshot = "document" },
        .{ .inject = "\x03\x03" },
        .{ .sleep = 500 },
    };
    var out = try H.runPtyInteractive(alloc, cwd, &env, &.{
        "--pi-profile", profile, "--offline", "--provider", "acme", "--model", "m", "--no-session",
    }, &steps);
    defer out.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), out.snapshots.len);
    return alloc.dupe(u8, out.snapshots[0].grid);
}

/// UXR2-55: the 0-based indexes of the grid rows that are a full-width rule
/// (`─` only, `w` cells), ascending. Returns how many were stored.
fn ux55RuleRows(grid: []const u8, w: usize, rows: []usize) usize {
    var n: usize = 0;
    var it = std.mem.splitScalar(u8, grid, '\n');
    var i: usize = 0;
    while (it.next()) |line| : (i += 1) {
        if (line.len == 0) continue;
        var view = std.unicode.Utf8View.init(line) catch continue;
        var cps = view.iterator();
        var cells: usize = 0;
        var all_rule = true;
        while (cps.nextCodepoint()) |cp| {
            cells += 1;
            if (cp != 0x2500) all_rule = false;
        }
        if (!all_rule or cells != w) continue;
        if (n == rows.len) return n;
        rows[n] = i;
        n += 1;
    }
    return n;
}

/// UXR2-55: a grid row is blank (spaces only).
fn ux55Blank(line: []const u8) bool {
    return std.mem.trim(u8, line, " ").len == 0;
}

/// UXR2-55: the 0-based cell column of the first non-space codepoint, or null.
fn ux55FirstTextCol(line: []const u8) ?usize {
    var view = std.unicode.Utf8View.init(line) catch return null;
    var it = view.iterator();
    var col: usize = 0;
    while (it.nextCodepoint()) |cp| : (col += 1) {
        if (cp != ' ') return col;
    }
    return null;
}

test "UXR2-55 PTY: /changelog is pi's document: rules, the title and the markdown" {
    // pi's `handleChangelogCommand` (`modes/interactive/interactive-mode.js:5634-5650`):
    //   const allEntries = parseChangelog(changelogPath);
    //   const changelogMarkdown = allEntries.length > 0
    //       ? allEntries
    //           .reverse()
    //           .map((e) => normalizeChangelogLinks(e.content, e))
    //           .join("\n\n")
    //       : "No changelog entries found.";
    //   this.chatContainer.addChild(new Spacer(1));
    //   this.chatContainer.addChild(new DynamicBorder());
    //   this.chatContainer.addChild(new ThemedText(() => theme.bold(theme.fg("accent", "What's New")), 1, 0));
    //   this.chatContainer.addChild(new Spacer(1));
    //   this.chatContainer.addChild(new Markdown(changelogMarkdown, 1, 1, this.getMarkdownThemeWithSettings()));
    //   this.chatContainer.addChild(new DynamicBorder());
    // `DynamicBorder.render` is `this.color("─".repeat(Math.max(1, width)))`
    // (`components/dynamic-border.js`), so both rules run from column 0 across
    // the whole terminal; `Markdown.render` (`pi-tui/dist/components/markdown.js:253-262`)
    //   const leftMargin = " ".repeat(this.paddingX);
    //   const lineWithMargins = leftMargin + line + rightMargin;
    // puts the title and every markdown row at column 1, with `paddingY = 1`
    // adding one blank row above and below the markdown (`:274-281`). pz printed
    // `[What's New]` and a formatted list as dim info text instead: no rules, no
    // title row, the markdown at the transcript's own padding.
    const alloc = std.testing.allocator;
    const Case = struct { cols: u16, rows: u16 };
    inline for ([_]Case{
        .{ .cols = 120, .rows = 260 },
        .{ .cols = 80, .rows = 260 },
    }) |c| {
        const grid = try ux55Grid(alloc, c.cols, c.rows, "/changelog", "What's New");
        defer alloc.free(grid);

        // Nothing of pz's own line survives.
        try std.testing.expect(std.mem.indexOf(u8, grid, "[What's New]") == null);

        var rules: [64]usize = undefined;
        const rule_n = ux55RuleRows(grid, c.cols, &rules);
        const title_row = ux46bRowText(grid, "What's New") orelse return error.TestUnexpectedResult;

        // The title: `ThemedText(…, 1, 0)`, column 1, directly under pi's
        // first `DynamicBorder`.
        try std.testing.expectEqual(
            @as(usize, 1),
            ux46bTextCol(ux46bRowAt(grid, title_row).?, "What's New").?,
        );
        var first_rule: ?usize = null;
        for (rules[0..rule_n]) |r| {
            if (r < title_row) first_rule = r;
        }
        const fr = first_rule orelse return error.TestUnexpectedResult;
        try std.testing.expectEqual(fr + 1, title_row);

        // `Spacer(1)` and the markdown's `paddingY = 1`: the first markdown row
        // is two blank rows under the title, one column in.
        const gap1 = ux46bRowAt(grid, title_row + 1) orelse return error.TestUnexpectedResult;
        const gap2 = ux46bRowAt(grid, title_row + 2) orelse return error.TestUnexpectedResult;
        try std.testing.expect(ux55Blank(gap1));
        try std.testing.expect(ux55Blank(gap2));
        const md_row = title_row + 3;
        const md_line = ux46bRowAt(grid, md_row) orelse return error.TestUnexpectedResult;
        try std.testing.expect(!ux55Blank(md_line));
        try std.testing.expectEqual(@as(usize, 1), ux55FirstTextCol(md_line).?);

        // The closing `DynamicBorder`: the next full-width rule after the
        // markdown, one blank row (`paddingY`) under the last markdown row.
        var closing: ?usize = null;
        for (rules[0..rule_n]) |r| {
            if (r > md_row) {
                closing = r;
                break;
            }
        }
        const cr = closing orelse return error.TestUnexpectedResult;
        const above = ux46bRowAt(grid, cr - 1) orelse return error.TestUnexpectedResult;
        try std.testing.expect(ux55Blank(above));
        // pi keeps the `### ` prefix of a level-3 heading (`markdown.js:380`),
        // so the sections of the entries are on the screen as markdown.
        try std.testing.expect(std.mem.indexOf(u8, grid, "### ") != null);
    }
}

test "UXR2-46c PTY: a document leaves pi's one blank row above its first rule" {
    // pi's `/hotkeys` and `/changelog` add `Spacer(1)` before their first
    // `DynamicBorder` (`interactive-mode.js:5643-5644`, `:5766-5767`), so the
    // row above the rule is blank and the row above *that* is the previous
    // content. pz added its own one-row inter-block gap on top of the
    // document's spacer: two blank rows.
    const alloc = std.testing.allocator;
    const Case = struct { cols: u16, rows: u16, cmd: []const u8, title: []const u8 };
    inline for ([_]Case{
        .{ .cols = 120, .rows = 130, .cmd = "/hotkeys", .title = "Keyboard Shortcuts" },
        .{ .cols = 120, .rows = 260, .cmd = "/changelog", .title = "What's New" },
        .{ .cols = 80, .rows = 320, .cmd = "/changelog", .title = "What's New" },
    }) |c| {
        const grid = try ux55Grid(alloc, c.cols, c.rows, c.cmd, c.title);
        defer alloc.free(grid);

        var rules: [64]usize = undefined;
        const rule_n = ux55RuleRows(grid, c.cols, &rules);
        const title_row = ux46bRowText(grid, c.title) orelse return error.TestUnexpectedResult;
        var first_rule: ?usize = null;
        for (rules[0..rule_n]) |r| {
            if (r < title_row) first_rule = r;
        }
        const fr = first_rule orelse return error.TestUnexpectedResult;
        try std.testing.expect(fr >= 2);
        // `DynamicBorder` then `ThemedText`: no row between them.
        try std.testing.expectEqual(fr + 1, title_row);

        const spacer = ux46bRowAt(grid, fr - 1) orelse return error.TestUnexpectedResult;
        try std.testing.expect(ux55Blank(spacer));
        const previous = ux46bRowAt(grid, fr - 2) orelse return error.TestUnexpectedResult;
        try std.testing.expect(!ux55Blank(previous));
    }
}

fn exitCodeOf(term: anytype) u8 {
    // The ConPTY harness reports `?Term` (no term when the run timed out), the POSIX one `Term`.
    const t: std.process.Child.Term = if (@typeInfo(@TypeOf(term)) == .optional)
        (term orelse return 255)
    else
        term;
    return switch (t) {
        .exited => |code| code,
        else => 255,
    };
}

test "UXR2-03 PTY: a --session that matches nothing prints pi's line and exits 1" {
    // Pi (`main.js:308-326`): `--session` is resolved to a session file or an
    // id prefix; when neither matches,
    //   console.error(chalk.red(`No session found matching '${resolved.arg}'`));
    //   process.exit(1);
    // pz answered with its own multi-line report (`error: run command failed
    // / reason: session was not found / ...`). The hint pi prints names the
    // session id, so `pz --session <id>` is the line a user pastes back.
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try iog.makePath(tmp.dir, "home/.pz");
    try iog.makePath(tmp.dir, "profile");
    const cwd = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(cwd);
    const home = try iog.realpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    const profile = try iog.realpathAlloc(alloc, tmp.dir, "profile");
    defer alloc.free(profile);
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "profile/settings.json", .data = "{}" });
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "profile/models.json", .data = "{\"providers\":{}}" });

    var env = try H.baseEnv(alloc, home);
    defer env.deinit();
    if (comptime is_win) {
        harness.conpty.screen_cols = 120;
        harness.conpty.screen_rows = 40;
    } else {
        harness.tui.initial_cols = 120;
        harness.tui.initial_rows = 40;
    }

    const steps = [_]InteractiveStep{.{ .sleep = 1500 }};
    var out = try H.runPtyInteractive(alloc, cwd, &env, &.{
        "--pi-profile", profile, "--session", "01a1b52b-0000-0000",
    }, &steps);
    defer out.deinit(alloc);

    const bytes = if (comptime is_win) out.output else out.raw;
    try std.testing.expectEqual(@as(u8, 1), exitCodeOf(out.term));
    try std.testing.expect(std.mem.indexOf(u8, bytes, "No session found matching '01a1b52b-0000-0000'") != null);
    // Pi's one line replaces pz's report, which names the error code instead.
    try std.testing.expect(std.mem.indexOf(u8, bytes, "error: run command failed") == null);
    try std.testing.expect(std.mem.indexOf(u8, bytes, "SessionNotFound") == null);
}

test "UXR2-03 PTY: Ctrl+C twice keeps the last frame and footer, then pi's hint" {
    // Pi's alt screen leaves nothing behind, so `TuiAltScreen.afterTerminalStop`
    // (`pi-tui/dist/tui-alt-screen.js:205-228`) prints its last document — the
    // frame, footer included — on the main screen before `shutdown` writes the
    // hint:
    //   for (let row = 0; row < this.lastDocument.length; row++) {
    //       if (row > 0) buffer += "\r\n";
    //       buffer += `\r\x1b[2K${this.lastDocument[row] ?? ""}`;
    //   }
    //   buffer += `\x1b[0m${ENABLE_AUTOWRAP}\r\n\x1b[?25h`;
    // pz left the alt screen and replayed the transcript blocks instead: no
    // footer, and the hint came after a different document.
    if (comptime is_win) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try iog.makePath(tmp.dir, "home/.pz");
    try iog.makePath(tmp.dir, "profile");
    const cwd = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(cwd);
    const home = try iog.realpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    const profile = try iog.realpathAlloc(alloc, tmp.dir, "profile");
    defer alloc.free(profile);

    const words = [_][]const u8{"EXITFRAME"};
    var stub = SlowSse{
        .server = try (try iog.net.parseIp("127.0.0.1", 0)).listen(iog.get(), .{ .reuse_address = true }),
        .words = &words,
    };
    defer stub.server.deinit(iog.get());
    const models = try std.fmt.allocPrint(
        alloc,
        "{{\"providers\":{{\"acme\":{{\"baseUrl\":\"http://127.0.0.1:{d}/v1\",\"api\":\"openai-completions\",\"apiKey\":\"sk-x\"," ++
            "\"models\":[{{\"id\":\"m\",\"contextWindow\":32000,\"maxTokens\":4096}}]}}}}}}",
        .{stub.port()},
    );
    defer alloc.free(models);
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "profile/settings.json", .data = "{}" });
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "profile/models.json", .data = models });

    var env = try H.baseEnv(alloc, home);
    defer env.deinit();
    harness.tui.initial_cols = 120;
    harness.tui.initial_rows = 40;

    const thread = try std.Thread.spawn(.{}, SlowSse.serve, .{&stub});
    // No `--no-session`: the run persists a session, so pi's hint has an id.
    const steps = [_]InteractiveStep{
        .{ .wait_for = .{ .text = ready, .timeout_ms = 20000 } },
        .{ .inject = "go" ++ enter },
        .{ .wait_for = .{ .text = "EXITFRAME", .timeout_ms = 20000 } },
        .{ .sleep = 400 },
        .{ .inject = "\x03\x03" },
        .{ .sleep = 900 },
    };
    var out = H.runPtyInteractive(alloc, cwd, &env, &.{
        "--pi-profile", profile, "--provider", "acme", "--model", "m",
    }, &steps) catch |err| {
        stub.pokeJoin(thread);
        return err;
    };
    defer out.deinit(alloc);
    stub.pokeJoin(thread);

    try std.testing.expectEqual(@as(u8, 0), exitCodeOf(out.term));
    // Everything after the last alt-screen leave is what the shell is left
    // with: pi's frame first, then the hint.
    const bytes = out.raw;
    const leave_at = std.mem.lastIndexOf(u8, bytes, "\x1b[?1049l") orelse {
        std.debug.print("UXR2-03: no alt-screen leave in the run's bytes\n", .{});
        return error.TestUnexpectedResult;
    };
    const tail = bytes[leave_at..];
    const footer_at = std.mem.indexOf(u8, tail, "0.0%") orelse {
        std.debug.print("UXR2-03: the footer is not on the screen the run leaves:\n{s}\n", .{tail});
        return error.TestUnexpectedResult;
    };
    const hint_at = std.mem.indexOf(u8, tail, "To resume this session:") orelse {
        std.debug.print("UXR2-03: no resume hint after the frame:\n{s}\n", .{tail});
        return error.TestUnexpectedResult;
    };
    try std.testing.expect(footer_at < hint_at);
    // The frame is the document: the answer the user watched is in it.
    try std.testing.expect(std.mem.indexOf(u8, tail[0..hint_at], "EXITFRAME") != null);
    // pi rewrites each row in place (`\r\x1b[2K`), so stale shell text under
    // the frame does not survive.
    try std.testing.expect(std.mem.indexOf(u8, tail[0..footer_at], "\r\x1b[2K") != null);
    // The hint is the last line and names the session id, not the session
    // file's `<timestamp>_<id>` stem (`interactive-mode.js:172-190`).
    try std.testing.expect(std.mem.endsWith(u8, tail, "\r\n"));
    const hint_line = tail[(std.mem.lastIndexOfScalar(u8, tail[0 .. tail.len - 2], '\n') orelse 0) + 1 ..];
    const marker = "pz --session ";
    const arg_at = std.mem.indexOf(u8, hint_line, marker) orelse {
        std.debug.print("UXR2-03: the hint names no session:\n{s}\n", .{hint_line});
        return error.TestUnexpectedResult;
    };
    const id = std.mem.trimEnd(u8, hint_line[arg_at + marker.len ..], "\r\n");
    if (id.len != 36 or std.mem.indexOfScalar(u8, id, '_') != null) {
        std.debug.print("UXR2-03: the hint does not name pi's session id: '{s}'\n", .{id});
        return error.TestUnexpectedResult;
    }
}

test "B4-START ConPTY: the first screen is the crest, centred, then the compact startup; a key snaps the intro" {
    // Batch 4 on a real Windows console (ConPTY, 120x40: the wide crest). The
    // POSIX twin is in pty_posix.zig. `/startup` is typed the moment the hints
    // show, inside the 1.8 s intro: the tagline finishes typing 1476 ms after
    // the intro's clock starts, so it is on screen within 800 ms of the first
    // key only if that key snapped the intro; `/startup` then runs, so the key
    // was not swallowed either.
    if (comptime !is_win) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try iog.makePath(tmp.dir, "home/.pz");
    const cwd = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(cwd);
    const home = try iog.realpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);

    var env = try H.baseEnv(alloc, home);
    defer env.deinit();
    // The crest's gates: the harness turns the intro off for every other
    // test, and the developer's shell or a CI runner may close it
    // (`NO_COLOR`, `CI`, `FORCE_COLOR=0`, `TERM=dumb`; `color_detect.zig`).
    for ([_][]const u8{ "PZ_NO_ANIM", "NO_COLOR", "CI", "FORCE_COLOR" }) |key| _ = env.swapRemove(key);
    try env.put("TERM", "xterm-256color");
    try env.put("COLORTERM", "truecolor");
    ux44Pin(120, 40);
    defer ux44Unpin();

    const steps = [_]InteractiveStep{
        .{ .wait_for = .{ .text = "clear/exit", .timeout_ms = 20000 } },
        .{ .inject = "/startup" },
        .{ .wait_for = .{ .text = "native zig coding harness", .timeout_ms = 800 } },
        .{ .settle = .{} },
        .{ .snapshot = "settled" },
        .{ .inject = enter },
        .{ .wait_for = .{ .text = "to paste image", .timeout_ms = 10000 } },
        .{ .inject = "\x03\x03" },
        .{ .sleep = 500 },
    };
    var out = try H.runPtyInteractive(alloc, cwd, &env, &.{ "--no-config", "--no-session" }, &steps);
    defer out.deinit(alloc);

    try std.testing.expectEqual(@as(usize, 1), out.snapshots.len);
    const grid = out.snapshots[0].grid;
    errdefer std.debug.print("B4-START ConPTY first screen:\n{s}\n", .{grid});
    var rows: [64][]const u8 = undefined;
    var h: usize = 0;
    var it = std.mem.splitScalar(u8, grid, '\n');
    while (it.next()) |row| {
        if (h == rows.len) break;
        rows[h] = std.mem.trimEnd(u8, row, "\r");
        h += 1;
    }
    // Row 0 is the wide crest's top row (36 columns of art and the shadow's
    // column), centred in 120.
    if (h == 0) return error.TestUnexpectedResult;
    const lead = std.mem.indexOfNone(u8, rows[0], " ") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(usize, (120 - 37) / 2), lead);
    try std.testing.expect(std.mem.startsWith(u8, rows[0][lead..], "\xe2\x96\x84"));
    // The version line in the welcome panel (row 8: six rows of art, the
    // wave row, the panel's top border), then the hints and `@path`, then the
    // editor's rule. A landmark that is missing fails the test by name.
    var title: ?usize = null;
    var hints: ?usize = null;
    var attach: ?usize = null;
    var rule: ?usize = null;
    for (rows[0..h], 0..) |row, y| {
        if (title == null and std.mem.indexOf(u8, row, "pz v") != null) title = y;
        if (hints == null and std.mem.indexOf(u8, row, "clear/exit") != null) hints = y;
        if (attach == null and std.mem.indexOf(u8, row, "@path to attach a file") != null) attach = y;
        if (rule == null and attach != null and std.mem.indexOf(u8, row, "\xe2\x94\x80\xe2\x94\x80\xe2\x94\x80") != null) rule = y;
    }
    try std.testing.expectEqual(@as(?usize, 8), title);
    const title_y = title orelse return error.TestUnexpectedResult;
    const hints_y = hints orelse return error.TestUnexpectedResult;
    const attach_y = attach orelse return error.TestUnexpectedResult;
    const rule_y = rule orelse return error.TestUnexpectedResult;
    try std.testing.expect(hints_y > title_y);
    try std.testing.expectEqual(hints_y + 1, attach_y);
    try std.testing.expect(rule_y > attach_y);
    // The old hotkey panel is not on the first screen.
    try std.testing.expect(std.mem.indexOf(u8, grid, "to start/end of line") == null);
}
