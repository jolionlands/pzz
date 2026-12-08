//! Streaming matrix: for every streaming API dialect and transport framing, a
//! loopback server writes the first text delta, then HOLDS the remaining
//! events until the consumer has seen that first delta. If the provider layer
//! batched, the consumer would never see the delta before the server's wait
//! runs out, and `released_before_final` stays false.
const std = @import("std");
const iog = @import("iog");
const api = @import("api.zig");
const oc = @import("openai_compat.zig");
const anthropic = @import("anthropic.zig");
const google = @import("google.zig");
const cb = @import("oauth_callback.zig");

const Kind = enum { chat, chat_pi, responses, anthropic, google };
const Framing = enum { chunked, content_length };

const Srv = struct {
    server: std.Io.net.Server,
    kind: Kind,
    framing: Framing,
    crlf: bool,
    release: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    released_before_final: bool = false,
    asked: bool = false,
    force_json: bool = false,
    stop: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

    fn send(fd: std.posix.fd_t, bytes: []const u8) !void {
        var off: usize = 0;
        while (off < bytes.len) off += try cb.sockWrite(fd, bytes[off..]);
    }

    fn event(self: *Srv, buf: []u8, text: ?[]const u8, final: bool) ![]const u8 {
        const nl: []const u8 = if (self.crlf) "\r\n" else "\n";
        var w: std.Io.Writer = .fixed(buf);
        switch (self.kind) {
            .chat, .chat_pi => if (final)
                try w.print("data: {{\"choices\":[{{\"index\":0,\"delta\":{{}},\"finish_reason\":\"stop\"}}]}}{s}{s}data: [DONE]{s}{s}", .{ nl, nl, nl, nl })
            else
                try w.print("data: {{\"choices\":[{{\"index\":0,\"delta\":{{\"role\":\"assistant\",\"content\":\"{s}\"}}}}]}}{s}{s}", .{ text.?, nl, nl }),
            .responses => if (final)
                try w.print("event: response.completed{s}data: {{\"type\":\"response.completed\",\"response\":{{\"status\":\"completed\",\"usage\":{{\"input_tokens\":1,\"output_tokens\":1}}}}}}{s}{s}", .{ nl, nl, nl })
            else
                try w.print("event: response.output_text.delta{s}data: {{\"type\":\"response.output_text.delta\",\"delta\":\"{s}\"}}{s}{s}", .{ nl, text.?, nl, nl }),
            .anthropic => if (final)
                try w.print("event: message_delta{s}data: {{\"type\":\"message_delta\",\"delta\":{{\"stop_reason\":\"end_turn\"}},\"usage\":{{\"output_tokens\":1}}}}{s}{s}", .{ nl, nl, nl })
            else
                try w.print("event: content_block_delta{s}data: {{\"type\":\"content_block_delta\",\"delta\":{{\"type\":\"text_delta\",\"text\":\"{s}\"}}}}{s}{s}", .{ nl, text.?, nl, nl }),
            .google => if (final)
                try w.print("data: {{\"candidates\":[{{\"content\":{{\"parts\":[{{\"text\":\"\"}}]}},\"finishReason\":\"STOP\"}}],\"usageMetadata\":{{\"promptTokenCount\":1,\"candidatesTokenCount\":1,\"totalTokenCount\":2}}}}{s}{s}", .{ nl, nl })
            else
                try w.print("data: {{\"candidates\":[{{\"content\":{{\"parts\":[{{\"text\":\"{s}\"}}]}}}}]}}{s}{s}", .{ text.?, nl, nl }),
        }
        return w.buffered();
    }

    fn piece(self: *Srv, fd: std.posix.fd_t, data: []const u8) !void {
        if (self.framing == .chunked) {
            var hdr: [32]u8 = undefined;
            try send(fd, try std.fmt.bufPrint(&hdr, "{x}\r\n", .{data.len}));
            try send(fd, data);
            try send(fd, "\r\n");
        } else try send(fd, data);
    }

    fn serve(self: *Srv) void {
        var conn = self.server.accept(iog.get()) catch return;
        defer conn.socket.close(iog.get());
        if (self.stop.load(.acquire)) return;
        const fd = conn.socket.handle;
        var req: [128 * 1024]u8 = undefined;
        var len: usize = 0;
        var want: usize = std.math.maxInt(usize);
        while (len < req.len) {
            const n = cb.sockRead(fd, req[len..], 30_000) catch return;
            if (n == 0) break;
            len += n;
            if (want == std.math.maxInt(usize)) {
                if (std.mem.indexOf(u8, req[0..len], "\r\n\r\n")) |he| {
                    const head = req[0..he];
                    const at = std.ascii.findIgnoreCase(head, "content-length:") orelse return;
                    const rest = head[at + "content-length:".len ..];
                    const line = rest[0 .. std.mem.indexOfScalar(u8, rest, '\r') orelse rest.len];
                    want = he + 4 + (std.fmt.parseInt(usize, std.mem.trim(u8, line, " \t"), 10) catch return);
                }
            }
            if (len >= want) break;
        }
        // A real server streams only when the request asks for it.
        const head_end = std.mem.indexOf(u8, req[0..len], "\r\n\r\n") orelse return;
        const line_end = std.mem.indexOfScalar(u8, req[0..len], '\r') orelse return;
        self.asked = switch (self.kind) {
            .google => std.mem.indexOf(u8, req[0..line_end], "streamGenerateContent") != null and
                std.mem.indexOf(u8, req[0..line_end], "alt=sse") != null,
            else => std.mem.indexOf(u8, req[head_end..len], "\"stream\":true") != null,
        };
        if (!self.asked or self.force_json) {
            iog.sleepNs(300 * std.time.ns_per_ms) catch return;
            const json = switch (self.kind) {
                .chat, .chat_pi => "{\"choices\":[{\"index\":0,\"message\":{\"role\":\"assistant\",\"content\":\"alpha\"},\"finish_reason\":\"stop\"}]}",
                .responses => "{\"status\":\"completed\",\"output\":[{\"type\":\"message\",\"content\":[{\"type\":\"output_text\",\"text\":\"alpha\"}]}]}",
                .anthropic => "{\"type\":\"message\",\"content\":[{\"type\":\"text\",\"text\":\"alpha\"}],\"stop_reason\":\"end_turn\"}",
                .google => "{\"candidates\":[{\"content\":{\"parts\":[{\"text\":\"alpha\"}]},\"finishReason\":\"STOP\"}]}",
            };
            var hb: [160]u8 = undefined;
            const h = std.fmt.bufPrint(&hb, "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {d}\r\n\r\n", .{json.len}) catch return;
            send(fd, h) catch return;
            send(fd, json) catch return;
            conn.shutdown(iog.get(), .send) catch {};
            return;
        }
        var b1: [512]u8 = undefined;
        var b2: [512]u8 = undefined;
        var b3: [512]u8 = undefined;
        var b4: [512]u8 = undefined;
        const e1 = self.event(&b1, "alpha", false) catch return;
        const e2 = self.event(&b2, "beta", false) catch return;
        const e3 = self.event(&b3, "gamma", false) catch return;
        const e4 = self.event(&b4, null, true) catch return;
        var head_buf: [200]u8 = undefined;
        const head = if (self.framing == .chunked)
            std.fmt.bufPrint(&head_buf, "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nTransfer-Encoding: chunked\r\n\r\n", .{}) catch return
        else
            std.fmt.bufPrint(&head_buf, "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nContent-Length: {d}\r\n\r\n", .{e1.len + e2.len + e3.len + e4.len}) catch return;
        send(fd, head) catch return;
        self.piece(fd, e1) catch return;
        // Hold the rest until the consumer has the first delta (bounded).
        var waited: u32 = 0;
        while (!self.release.load(.acquire) and waited < 3000) : (waited += 1)
            iog.sleepNs(std.time.ns_per_ms) catch return;
        self.released_before_final = self.release.load(.acquire);
        self.piece(fd, e2) catch return;
        self.piece(fd, e3) catch return;
        self.piece(fd, e4) catch return;
        if (self.framing == .chunked) send(fd, "0\r\n\r\n") catch return;
        conn.shutdown(iog.get(), .send) catch {};
    }

    fn pokeJoin(self: *Srv, thread: std.Thread) void {
        self.stop.store(true, .release);
        var addr: std.Io.net.IpAddress = self.server.socket.address;
        if (addr.connect(iog.get(), .{ .mode = .stream })) |poke| {
            poke.close(iog.get());
        } else |_| {}
        thread.join();
    }
};

fn run(kind: Kind, framing: Framing, crlf: bool) !void {
    return runOpt(kind, framing, crlf, false);
}

fn runOpt(kind: Kind, framing: Framing, crlf: bool, force_json: bool) !void {
    const alloc = std.testing.allocator;
    const addr = try iog.net.parseIp("127.0.0.1", 0);
    var srv: Srv = .{
        .force_json = force_json,
        .server = try addr.listen(iog.get(), .{ .reuse_address = true }),
        .kind = kind,
        .framing = framing,
        .crlf = crlf,
    };
    defer srv.server.deinit(iog.get());
    const thread = try std.Thread.spawn(.{}, Srv.serve, .{&srv});
    var joined = false;
    defer if (!joined) srv.pokeJoin(thread);

    var url_buf: [64]u8 = undefined;
    const url = try std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/v1", .{srv.server.socket.address.getPort()});
    const msgs = [_]api.Msg{.{ .role = .user, .parts = &.{.{ .text = "go" }} }};
    const req: api.Request = .{ .model = "m", .msgs = &msgs };

    var first_seen = false;
    var texts: usize = 0;
    var stopped = false;
    switch (kind) {
        .chat, .responses, .chat_pi => {
            var c = try oc.Client.init(alloc, .{
                .dialect = if (kind == .responses) .responses else .chat_completions,
                .base_url = url,
                .api_key = "k",
                .pi = if (kind == .chat_pi) .{ .id = "m", .provider = "acme", .base_url = url, .context_window = 32000, .max_tokens = 4096 } else null,
            });
            defer c.deinit();
            try drain(try c.provider.start(req), &srv, &first_seen, &texts, &stopped);
        },
        .anthropic => {
            var c = try anthropic.CompatClient.init(alloc, .{ .base_url = url, .api_key = "k" });
            defer c.deinit();
            try drain(try c.provider.start(req), &srv, &first_seen, &texts, &stopped);
        },
        .google => {
            var c = try google.Client.init(alloc, .{ .base_url = url, .api_key = "k" });
            defer c.deinit();
            try drain(try c.provider.start(req), &srv, &first_seen, &texts, &stopped);
        },
    }
    thread.join();
    joined = true;
    try std.testing.expect(srv.asked);
    if (force_json) {
        std.debug.print("JSONBODY {s}: texts={d} first={} stopped={}\n", .{ @tagName(kind), texts, first_seen, stopped });
        return;
    }
    try std.testing.expect(srv.released_before_final);
    try std.testing.expect(first_seen);
    try std.testing.expectEqual(@as(usize, 3), texts);
    try std.testing.expect(stopped);
}

fn drain(stream: *api.Stream, srv: *Srv, first_seen: *bool, texts: *usize, stopped: *bool) !void {
    defer stream.deinit();
    while (try stream.next()) |ev| switch (ev) {
        .text => |t| {
            if (t.len == 0) continue;
            texts.* += 1;
            if (!first_seen.*) {
                first_seen.* = true;
                srv.release.store(true, .release);
            }
        },
        .stop => stopped.* = true,
        else => {},
    };
}

fn all(kind: Kind) !void {
    inline for (.{ Framing.chunked, Framing.content_length }) |f| {
        inline for (.{ false, true }) |crlf| try run(kind, f, crlf);
    }
}

test "stream matrix chat_completions first delta precedes final event" {
    try all(.chat);
}

test "stream matrix pi-profile chat_completions decoder first delta precedes final event" {
    try all(.chat_pi);
}

test "stream matrix openai_responses first delta precedes final event" {
    try all(.responses);
}

test "stream matrix anthropic_messages first delta precedes final event" {
    try all(.anthropic);
}

test "stream matrix json body on streaming path ends cleanly" {
    inline for (.{ Kind.chat, Kind.chat_pi, Kind.responses, Kind.anthropic, Kind.google }) |k|
        try runOpt(k, .content_length, false, true);
}

test "stream matrix google_generative_ai first delta precedes final event" {
    try all(.google);
}
