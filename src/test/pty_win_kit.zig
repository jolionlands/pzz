//! Shared pieces for the Windows sign-off PTY tests (IR8-WIN, CM10-WIN).
//!
//! Two things the new tests need and the older ones did not:
//!
//!   * a loopback chat-completions stub that can script a **tool call** and
//!     serve one turn per model call, so a run can make the model call a tool
//!     (`read`, `codemode`, …) and answer again afterwards;
//!   * a few helpers over the **grid** the ConPTY harness hands back (the
//!     editor box's rule rows, the bottom block, the last row), the same ones
//!     `pty_inline_selector_test.zig` uses.
//!
//! The stub is the same shape as `pty_stream_test.zig`'s `SlowSse` — a
//! loopback listener that answers one SSE stream per connection — with the
//! scripted turns of the model in the open.
const std = @import("std");
const iog = @import("iog");
const core = @import("../core.zig");

/// The number of times a needle occurs in a haystack.
pub fn count(haystack: []const u8, needle: []const u8) usize {
    var n: usize = 0;
    var i: usize = 0;
    while (std.mem.indexOfPos(u8, haystack, i, needle)) |at| {
        n += 1;
        i = at + needle.len;
    }
    return n;
}

/// A loopback chat-completions stub: one SSE turn per model call.
pub const Stub = struct {
    server: std.Io.net.Server,
    /// The SSE `data:` lines of each turn. One turn per model call, so a run
    /// that calls a tool gets the tool call in turn 1 and the answer in
    /// turn 2.
    turns: []const []const u8,
    /// The pause between two `data:` lines of a turn.
    gap_ms: u64 = 15,
    stop: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    /// How many requests the stub served.
    accepted: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),

    pub fn port(self: *const Stub) u16 {
        return self.server.socket.address.getPort();
    }

    pub fn deinit(self: *Stub) void {
        self.server.deinit(iog.get());
    }

    /// 0.17 Windows: `accept` cannot be interrupted, so the listener is
    /// unblocked with a throwaway connection that `serve` drops.
    pub fn pokeJoin(self: *Stub, thread: std.Thread) void {
        self.stop.store(true, .release);
        var addr: std.Io.net.IpAddress = self.server.socket.address;
        if (addr.connect(iog.get(), .{ .mode = .stream })) |poke| {
            poke.close(iog.get());
        } else |_| {}
        thread.join();
    }

    fn send(fd: std.posix.fd_t, bytes: []const u8) !void {
        var off: usize = 0;
        while (off < bytes.len) off += try core.providers.oauth_callback.sockWrite(fd, bytes[off..]);
    }

    pub fn serve(self: *Stub) void {
        for (self.turns) |turn| {
            var conn = self.server.accept(iog.get()) catch return;
            defer conn.socket.close(iog.get());
            if (self.stop.load(.acquire)) return;
            _ = self.accepted.fetchAdd(1, .acq_rel);
            const fd = conn.socket.handle;
            readRequest(fd) catch return;
            send(fd, "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nConnection: close\r\n\r\n") catch return;
            var it = std.mem.splitScalar(u8, turn, '\n');
            while (it.next()) |line| {
                if (line.len == 0) continue;
                var buf: [8192]u8 = undefined;
                const framed = std.fmt.bufPrint(&buf, "{s}\n\n", .{line}) catch continue;
                send(fd, framed) catch return;
                iog.sleepNs(self.gap_ms * std.time.ns_per_ms) catch return;
            }
            send(fd, "data: [DONE]\n\n") catch return;
            conn.shutdown(iog.get(), .send) catch {};
            var drain: [256]u8 = undefined;
            _ = core.providers.oauth_callback.sockRead(fd, &drain, 2_000) catch return;
        }
    }

    /// Read the request head and the body its `content-length` announces.
    fn readRequest(fd: std.posix.fd_t) !void {
        var req: [128 * 1024]u8 = undefined;
        var len: usize = 0;
        var want: usize = std.math.maxInt(usize);
        while (len < req.len) {
            const n = try core.providers.oauth_callback.sockRead(fd, req[len..], 30_000);
            if (n == 0) break;
            len += n;
            if (want == std.math.maxInt(usize)) {
                if (std.mem.indexOf(u8, req[0..len], "\r\n\r\n")) |he| {
                    const head = req[0..he];
                    const at = std.ascii.findIgnoreCase(head, "content-length:") orelse {
                        std.debug.print("[stub] the request has no content-length; head:\n{s}\n", .{head[0..@min(head.len, 400)]});
                        return;
                    };
                    const rest = head[at + "content-length:".len ..];
                    const line = rest[0 .. std.mem.indexOfScalar(u8, rest, '\r') orelse rest.len];
                    want = he + 4 + (std.fmt.parseInt(usize, std.mem.trim(u8, line, " \t"), 10) catch return);
                }
            }
            if (len >= want) break;
        }
    }
};

/// The SSE `data:` line of a tool call: the model's one call to `name` with
/// the JSON arguments `args_json` (the JSON *text* of the arguments object).
pub fn toolCallLine(a: std.mem.Allocator, name: []const u8, args_json: []const u8, id: []const u8) ![]u8 {
    const quoted = try std.json.Stringify.valueAlloc(a, args_json, .{});
    defer a.free(quoted);
    return std.fmt.allocPrint(a,
        "data: {{\"id\":\"{s}\",\"object\":\"chat.completion.chunk\",\"created\":0,\"model\":\"stub\"," ++
            "\"choices\":[{{\"index\":0,\"delta\":{{\"role\":\"assistant\",\"tool_calls\":[{{\"index\":0," ++
            "\"id\":\"{s}\",\"type\":\"function\",\"function\":{{\"name\":\"{s}\",\"arguments\":{s}}}}}]}}," ++
            "\"finish_reason\":\"tool_calls\"}}]}}",
        .{ id, id, name, quoted },
    );
}

/// The SSE `data:` line of a plain text delta.
pub fn textLine(a: std.mem.Allocator, text: []const u8) ![]u8 {
    const quoted = try std.json.Stringify.valueAlloc(a, text, .{});
    defer a.free(quoted);
    return std.fmt.allocPrint(a,
        "data: {{\"id\":\"{s}\",\"object\":\"chat.completion.chunk\",\"created\":0,\"model\":\"stub\"," ++
            "\"choices\":[{{\"index\":0,\"delta\":{{\"role\":\"assistant\",\"content\":{s}}}}}]}}",
        .{ "stub", quoted },
    );
}

/// The SSE `data:` line of a thinking (reasoning) delta: the field a
/// compat server puts the model's reasoning in (`reasoning_content`), which
/// the decoder reports as a `.thinking` event.
pub fn thinkingLine(a: std.mem.Allocator, text: []const u8) ![]u8 {
    const quoted = try std.json.Stringify.valueAlloc(a, text, .{});
    defer a.free(quoted);
    return std.fmt.allocPrint(a,
        "data: {{\"id\":\"{s}\",\"object\":\"chat.completion.chunk\",\"created\":0,\"model\":\"stub\"," ++
            "\"choices\":[{{\"index\":0,\"delta\":{{\"role\":\"assistant\",\"reasoning_content\":{s}}}}}]}}",
        .{ "stub", quoted },
    );
}

/// The SSE `data:` line of a usage report: what a server sends when the
/// request asked for `stream_options: {"include_usage": true}`. The decoder
/// takes `prompt_tokens`, `completion_tokens` and the cached tokens from it,
/// and reports the turn's `Usage` from the chunk.
pub fn usageLine(a: std.mem.Allocator, prompt: u64, completion: u64) ![]u8 {
    return std.fmt.allocPrint(a,
        "data: {{\"id\":\"stub\",\"object\":\"chat.completion.chunk\",\"created\":0,\"model\":\"stub\"," ++
            "\"choices\":[],\"usage\":{{\"prompt_tokens\":{d},\"completion_tokens\":{d},\"total_tokens\":{d}}}}}",
        .{ prompt, completion, prompt + completion },
    );
}

/// The SSE `data:` line that ends a turn: the decoder needs a `finish_reason`
/// or it reports "Stream ended without finish_reason".
pub fn finishLine(a: std.mem.Allocator, reason: []const u8) ![]u8 {
    return std.fmt.allocPrint(a,
        "data: {{\"id\":\"stub\",\"object\":\"chat.completion.chunk\",\"created\":0,\"model\":\"stub\"," ++
            "\"choices\":[{{\"index\":0,\"delta\":{{}},\"finish_reason\":\"{s}\"}}]}}",
        .{reason},
    );
}

/// A whole turn: the text deltas and the line that ends the stream.
pub fn textTurn(a: std.mem.Allocator, texts: []const []const u8) ![]u8 {
    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(a);
    for (texts) |text| {
        const line = try textLine(a, text);
        defer a.free(line);
        try out.appendSlice(a, line);
        try out.append(a, '\n');
    }
    const end = try finishLine(a, "stop");
    defer a.free(end);
    try out.appendSlice(a, end);
    return out.toOwnedSlice(a);
}

/// A whole turn that asks for one tool call.
pub fn toolCallTurn(a: std.mem.Allocator, name: []const u8, args_json: []const u8, id: []const u8) ![]u8 {
    return toolCallLine(a, name, args_json, id);
}

/// The JSON arguments of a `codemode` call: `{"code": <the script>}`.
///
/// The script is JSON-encoded here, so a newline in it is the escape the
/// arguments need and the model sees the script as it was written.
pub fn codemodeArgs(a: std.mem.Allocator, code: []const u8) ![]u8 {
    const quoted = try std.json.Stringify.valueAlloc(a, code, .{});
    defer a.free(quoted);
    return std.fmt.allocPrint(a, "{{\"code\":{s}}}", .{quoted});
}

// ── grid helpers ──────────────────────────────────────────────────────────────

/// True when the whole row is the editor box's rule (`─`). Pi's editor draws
/// one above and one below the editor; a selector's box has corners and a
/// title, so neither of its borders is a rule.
pub fn isRuleRow(row: []const u8) bool {
    if (row.len == 0) return false;
    var view = std.unicode.Utf8View.init(row) catch return false;
    var it = view.iterator();
    while (it.nextCodepoint()) |cp| {
        if (cp != 0x2500) return false;
    }
    return true;
}

/// The index of the last rule row of a grid (one row per line).
pub fn lastRuleRow(grid: []const u8) ?usize {
    var found: ?usize = null;
    var it = std.mem.splitScalar(u8, grid, '\n');
    var i: usize = 0;
    while (it.next()) |row| : (i += 1) {
        if (isRuleRow(row)) found = i;
    }
    return found;
}

/// The bottom block of a grid: the editor box's rule rows and everything
/// under them (the footer). Two snapshots with the same bottom block show the
/// same editor.
pub fn bottomBlock(grid: []const u8) []const u8 {
    const at = lastRuleRow(grid) orelse return "";
    var it = std.mem.splitScalar(u8, grid, '\n');
    var i: usize = 0;
    var offset: usize = 0;
    while (it.next()) |row| : (i += 1) {
        if (i == at) return grid[offset..];
        offset += row.len + 1;
    }
    return "";
}

/// The last non-empty row of a grid: the footer's second line.
pub fn lastRow(grid: []const u8) []const u8 {
    var found: []const u8 = "";
    var it = std.mem.splitScalar(u8, grid, '\n');
    while (it.next()) |row| {
        if (row.len != 0) found = row;
    }
    return found;
}

/// The index of the first row that holds `needle`, or null.
pub fn rowIndexOf(grid: []const u8, needle: []const u8) ?usize {
    var it = std.mem.splitScalar(u8, grid, '\n');
    var i: usize = 0;
    while (it.next()) |row| : (i += 1) {
        if (std.mem.indexOf(u8, row, needle) != null) return i;
    }
    return null;
}

/// The row at `index` of a grid (one row per line), or null.
pub fn rowAt(grid: []const u8, index: usize) ?[]const u8 {
    var it = std.mem.splitScalar(u8, grid, '\n');
    var i: usize = 0;
    while (it.next()) |row| : (i += 1) {
        if (i == index) return row;
    }
    return null;
}
