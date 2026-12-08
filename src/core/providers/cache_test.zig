//! CACHE: prompt caching, end to end.
//!
//! Two things decide whether a server-side prefix cache (vLLM's automatic
//! prefix caching, a router's shared cache) can hit at all, and whether the
//! user can see it:
//!
//!   * the request prefix — system prompt, tools, and every message of an
//!     earlier turn — must be byte-identical from turn to turn;
//!   * the usage the server reports must reach pz's cache-read/cache-write
//!     counters, so the footer, the context gauge and the cost are right.
//!
//! The tests here run the real binary against a local stub server and diff two
//! consecutive request bodies, the way a cache does. No provider API is
//! contacted and every credential is fake.
const std = @import("std");
const iog = @import("iog");
const c = @import("openai_compat.zig");
const api = @import("api.zig");
const mock_http = @import("../../test/http_mock.zig");
const build_options = @import("build_options");
const t = std.testing;

// ── The stub server's answers ─────────────────────────────────────────

/// Server-sent events, one `data:` line per entry.
fn sseLines(comptime parts: []const []const u8) []const u8 {
    comptime {
        var out: []const u8 = "";
        for (parts) |part| out = out ++ part ++ "\n\n";
        return out;
    }
}

/// A final chunk the way a vLLM-backed OpenAI-compatible server reports it:
/// `usage` on a chunk of its own, `choices` empty, `cached_tokens` in
/// `prompt_tokens_details`.
pub const usage_chunk_900 = sseLines(&.{
    "data: {\"id\":\"9\",\"choices\":[],\"usage\":{\"prompt_tokens\":1000,\"completion_tokens\":10,\"total_tokens\":1010,\"prompt_tokens_details\":{\"cached_tokens\":900}}}",
    "data: [DONE]",
});

/// The same usage with the cache-write counter some servers report, and no
/// `total_tokens` at all: pi computes the total from the counters.
pub const usage_chunk_write = sseLines(&.{
    "data: {\"id\":\"9\",\"choices\":[],\"usage\":{\"prompt_tokens\":1000,\"completion_tokens\":10,\"prompt_tokens_details\":{\"cached_tokens\":900,\"cache_write_tokens\":50}}}",
    "data: [DONE]",
});

pub const text_sse = sseLines(&.{
    "data: {\"id\":\"1\",\"choices\":[{\"index\":0,\"delta\":{\"role\":\"assistant\",\"content\":\"pong\"}}]}",
    "data: {\"id\":\"1\",\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"stop\"}]}",
});

pub const tool_sse = sseLines(&.{
    "data: {\"id\":\"1\",\"choices\":[{\"index\":0,\"delta\":{\"role\":\"assistant\",\"tool_calls\":[{\"index\":0,\"id\":\"call_1\",\"type\":\"function\",\"function\":{\"name\":\"read\",\"arguments\":\"{\\\"path\\\":\\\"a.txt\\\"}\"}}]}}]}",
    "data: {\"id\":\"1\",\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"tool_calls\"}]}",
});

fn sse(body: []const u8) mock_http.Response {
    return .{
        .status = "200 OK",
        .headers = &.{ "Content-Type: text/event-stream", "Connection: close" },
        .body = body,
    };
}

// ── Driving the chat-completions client ───────────────────────────────

const Sleeper = struct {
    pub fn sleep(_: *@This(), _: u64) void {}
};

/// What one streamed answer left behind.
const Collected = struct {
    alloc: std.mem.Allocator,
    text: []u8 = &.{},
    usage: ?api.Usage = null,
    err_text: ?[]u8 = null,

    fn deinit(self: *Collected) void {
        self.alloc.free(self.text);
        if (self.err_text) |s| self.alloc.free(s);
    }
};

/// Run one chat-completions request through the production client against a
/// loopback stub that answers with `body`.
fn runChat(alloc: std.mem.Allocator, body: []const u8) !Collected {
    const replies: [4]mock_http.Response = @splat(sse(body));
    var mock = try mock_http.Server.initSeq(alloc, &replies);
    defer mock.deinit();
    const thread = try mock.spawn();
    var joined = false;
    defer if (!joined) mock.join(thread) catch {};

    const base = try mock.urlAlloc(alloc, "/v1");
    defer alloc.free(base);
    var client = try c.Client.init(alloc, .{
        .dialect = .chat_completions,
        .base_url = base,
        .api_key = "loopback-only",
    });
    defer client.deinit();
    var sleeper: Sleeper = .{};
    const msgs = [_]api.Msg{.{ .role = .user, .parts = &.{.{ .text = "go" }} }};
    const stream = try client.startWithSleeper(.{ .model = "glm-5.3-flash", .msgs = &msgs }, &sleeper);
    defer stream.deinit();

    var out: Collected = .{ .alloc = alloc, .text = try alloc.dupe(u8, "") };
    errdefer out.deinit();
    var text: std.ArrayListUnmanaged(u8) = .empty;
    defer text.deinit(alloc);
    while (try stream.next()) |ev| switch (ev) {
        .text => |chunk| try text.appendSlice(alloc, chunk),
        .usage => |u| out.usage = u,
        .err => |msg| {
            if (out.err_text == null) out.err_text = try alloc.dupe(u8, msg);
        },
        .stop, .thinking, .tool_call, .tool_result => {},
    };
    alloc.free(out.text);
    out.text = try text.toOwnedSlice(alloc);
    mock.join(thread) catch |err| return err;
    joined = true;
    return out;
}

test "CACHE-1 the native chat body asks the server for usage in the stream" {
    const alloc = t.allocator;
    const msgs = [_]api.Msg{.{ .role = .user, .parts = &.{.{ .text = "hi" }} }};
    const body = try c.writeChatBody(alloc, .{ .model = "glm-5.3-flash", .msgs = &msgs }, .{});
    defer alloc.free(body);
    // Without `include_usage` a streaming OpenAI-compatible server sends no
    // usage chunk, so pz would never learn about a cache hit at all.
    try t.expect(std.mem.indexOf(u8, body, "\"stream_options\":{\"include_usage\":true}") != null);
    try t.expect(std.mem.indexOf(u8, body, "\"stream\":true") != null);
}

test "CACHE-2 a vLLM usage chunk's cached tokens are a cache read, not input" {
    const alloc = t.allocator;
    var got = try runChat(alloc, usage_chunk_900);
    defer got.deinit();
    try t.expectEqualStrings("", got.err_text orelse "");
    const u = got.usage orelse return error.TestUnexpectedResult;
    // pi-ai `parseChunkUsage`: input = prompt - cacheRead - cacheWrite.
    try t.expectEqual(@as(u64, 900), u.cache_read);
    try t.expectEqual(@as(u64, 100), u.in_tok);
    try t.expectEqual(@as(u64, 10), u.out_tok);
    try t.expectEqual(@as(u64, 1010), u.tot_tok);
}

test "CACHE-2b a cache write is counted and an absent total is the sum" {
    const alloc = t.allocator;
    var got = try runChat(alloc, usage_chunk_write);
    defer got.deinit();
    const u = got.usage orelse return error.TestUnexpectedResult;
    try t.expectEqual(@as(u64, 900), u.cache_read);
    try t.expectEqual(@as(u64, 50), u.cache_write);
    // 1000 prompt tokens, 900 of them cached and 50 written: 50 uncached.
    try t.expectEqual(@as(u64, 50), u.in_tok);
    // pi computes the total from the counters when the server sends none.
    try t.expectEqual(@as(u64, 50 + 10 + 900 + 50), u.tot_tok);
}

// ── The real binary, twice in a row ───────────────────────────────────

const Spawned = struct {
    code: u8,
    stdout: []u8,
    stderr: []u8,

    fn deinit(self: *Spawned, alloc: std.mem.Allocator) void {
        alloc.free(self.stdout);
        alloc.free(self.stderr);
    }
};

/// A HOME, a Pi agent directory and a working directory of its own.
const Env = struct {
    tmp: *t.TmpDir,
    alloc: std.mem.Allocator,
    root: []u8,
    home: []u8,
    cwd: []u8,

    fn init(alloc: std.mem.Allocator, tmp: *t.TmpDir) !Env {
        try iog.makePath(tmp.dir, "home/.pz");
        try iog.makePath(tmp.dir, "cwd");
        const root = try iog.realpathAlloc(alloc, tmp.dir, ".");
        errdefer alloc.free(root);
        const home = try std.fs.path.join(alloc, &.{ root, "home" });
        errdefer alloc.free(home);
        const cwd = try std.fs.path.join(alloc, &.{ root, "cwd" });
        errdefer alloc.free(cwd);
        try iog.writeFile(tmp.dir, "cwd/a.txt", "hello\n");
        return .{ .tmp = tmp, .alloc = alloc, .root = root, .home = home, .cwd = cwd };
    }

    fn deinit(self: *Env) void {
        self.alloc.free(self.root);
        self.alloc.free(self.home);
        self.alloc.free(self.cwd);
    }

    fn run(self: *Env, argv: []const []const u8) !Spawned {
        const out_file = try self.tmp.dir.createFile(iog.get(), "stdout.txt", .{ .truncate = true });
        defer out_file.close(iog.get());
        const err_file = try self.tmp.dir.createFile(iog.get(), "stderr.txt", .{ .truncate = true });
        defer err_file.close(iog.get());
        const exe = try iog.realpathAlloc(self.alloc, iog.cwd(), build_options.pz_bin_path);
        defer self.alloc.free(exe);
        const full = try self.alloc.alloc([]const u8, argv.len + 1);
        defer self.alloc.free(full);
        full[0] = exe;
        @memcpy(full[1..], argv);
        var env = try iog.environMap(self.alloc);
        defer env.deinit();
        try env.put("HOME", self.home);
        try env.put("PZ_SKIP_VERSION_CHECK", "1");
        // The mode under test is the command line's, never the environment's.
        _ = env.swapRemove("PI_CODING_AGENT_DIR");
        _ = env.swapRemove("PZ_NATIVE");
        var child = try std.process.spawn(iog.get(), .{
            .argv = full,
            .cwd = .{ .path = self.cwd },
            .environ_map = &env,
            .stdin = .ignore,
            .stdout = .{ .file = out_file },
            .stderr = .{ .file = err_file },
        });
        const term = try child.wait(iog.get());
        const code: u8 = switch (term) {
            .exited => |status| status,
            else => return error.TestUnexpectedResult,
        };
        return .{
            .code = code,
            .stdout = try self.tmp.dir.readFileAlloc(iog.get(), "stdout.txt", self.alloc, .limited(256 * 1024)),
            .stderr = try self.tmp.dir.readFileAlloc(iog.get(), "stderr.txt", self.alloc, .limited(256 * 1024)),
        };
    }
};

/// The `~/.pz/models.json` of a run that names one openai-completions
/// provider at `base_url`: the owner's shape, a custom provider on a
/// vLLM-backed router.
fn modelsJson(alloc: std.mem.Allocator, base_url: []const u8) ![]u8 {
    return std.fmt.allocPrint(
        alloc,
        "{{\"providers\":{{\"hub\":{{\"baseUrl\":\"{s}\",\"api\":\"openai-completions\",\"apiKey\":\"stub\",\"models\":[{{\"id\":\"glm-5.3-flash\",\"name\":\"GLM\",\"contextWindow\":200000,\"maxTokens\":32000,\"cost\":{{\"input\":0.6,\"output\":2.2,\"cacheRead\":0.11}}}}]}}}}}}",
        .{base_url},
    );
}

/// The body of a captured HTTP request (everything after the blank line).
fn requestBody(raw: []const u8) []const u8 {
    const split = std.mem.indexOf(u8, raw, "\r\n\r\n") orelse return raw;
    return raw[split + 4 ..];
}

/// Everything of a chat-completions body before its `messages` array: the
/// model, the stream switches, the reply-length field, the sampling knobs and
/// the thinking level. This prefix must not change from turn to turn.
fn bodyHead(body: []const u8) []const u8 {
    const at = std.mem.indexOf(u8, body, "\"messages\":") orelse return body;
    return body[0..at];
}

/// The serialized value of a top-level array field, brackets included.
fn topArray(body: []const u8, comptime field: []const u8) ?[]const u8 {
    const at = std.mem.indexOf(u8, body, field) orelse return null;
    const start = at + field.len;
    var i = start;
    var depth: usize = 0;
    var in_str = false;
    var escaped = false;
    while (i < body.len) : (i += 1) {
        const ch = body[i];
        if (in_str) {
            if (escaped) {
                escaped = false;
            } else if (ch == '\\') {
                escaped = true;
            } else if (ch == '"') {
                in_str = false;
            }
            continue;
        }
        switch (ch) {
            '"' => in_str = true,
            '[' => depth += 1,
            ']' => {
                depth -= 1;
                if (depth == 0) return body[start .. i + 1];
            },
            else => {},
        }
    }
    return null;
}

fn messagesArray(body: []const u8) []const u8 {
    return topArray(body, "\"messages\":") orelse "";
}

fn toolsArray(body: []const u8) ?[]const u8 {
    return topArray(body, "\"tools\":");
}

/// `outer` starts with every element of `inner`: the first `inner.len - 1`
/// bytes are the elements both arrays share, and `inner`'s closing bracket is
/// the one the longer array does not have there.
fn expectArrayPrefix(outer: []const u8, inner: []const u8) !void {
    if (inner.len == 0 or outer.len < inner.len - 1) return error.TestUnexpectedResult;
    const shared = inner[0 .. inner.len - 1];
    if (std.mem.eql(u8, outer[0..shared.len], shared)) return;
    // Point at the first byte that moved, so a failure reads as a diff.
    var i: usize = 0;
    while (i < shared.len and outer[i] == shared[i]) : (i += 1) {}
    const tail_from = @min(i, shared.len);
    const outer_to = @min(outer.len, i + 160);
    std.debug.print(
        "\nCACHE: the request prefix changed at byte {d}\n  turn N:   {s}\n  turn N+1: {s}\n",
        .{ tail_from, shared[tail_from..@min(shared.len, tail_from + 160)], outer[tail_from..outer_to] },
    );
    return error.TestUnexpectedResult;
}

/// A timestamp, a clock time or a date near the start of the request would
/// make every turn a cache miss. The head of the body carries none of them.
fn expectNoVolatile(head: []const u8) !void {
    const checks = [_]struct { needle: []const u8, why: []const u8 }{
        .{ .needle = "timestamp", .why = "a timestamp" },
        .{ .needle = "Timestamp", .why = "a timestamp" },
        .{ .needle = "T00:", .why = "an ISO date" },
        .{ .needle = "\"date\"", .why = "a date field" },
        .{ .needle = "Current time", .why = "the current time" },
        .{ .needle = "current date", .why = "the current date" },
    };
    for (checks) |check| {
        if (std.mem.indexOf(u8, head, check.needle) != null) {
            std.debug.print("\nCACHE: the request head carries {s}\n", .{check.why});
            return error.TestUnexpectedResult;
        }
    }
}

const TwoTurns = struct {
    first: []u8,
    second: []u8,

    fn deinit(self: *TwoTurns, alloc: std.mem.Allocator) void {
        alloc.free(self.first);
        alloc.free(self.second);
    }
};

fn captureTwoTurns(alloc: std.mem.Allocator, server: *mock_http.Server) !TwoTurns {
    if (server.requestCount() != 2) return error.TestUnexpectedResult;
    return .{
        .first = try alloc.dupe(u8, requestBody(server.request(0))),
        .second = try alloc.dupe(u8, requestBody(server.request(1))),
    };
}

fn cacheServer(alloc: std.mem.Allocator) !mock_http.Server {
    const replies = [_]mock_http.Response{
        sse(tool_sse ++ usage_chunk_900),
        sse(text_sse ++ usage_chunk_900),
        sse(text_sse ++ usage_chunk_900),
        sse(text_sse ++ usage_chunk_900),
    };
    return mock_http.Server.initSeqOwned(alloc, &replies);
}

test "CACHE-4 two consecutive native turns send a byte-identical prefix" {
    const alloc = t.allocator;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var env = try Env.init(alloc, &tmp);
    defer env.deinit();

    var server = try cacheServer(alloc);
    defer server.deinit();
    const base = try server.urlAlloc(alloc, "/v1");
    defer alloc.free(base);
    const models = try modelsJson(alloc, base);
    defer alloc.free(models);
    try iog.writeFile(tmp.dir, "home/.pz/models.json", models);

    const thread = try server.spawn();
    var run = try env.run(&.{
        "--native", "--no-context-files", "--provider", "hub", "--model", "glm-5.3-flash", "-p", "read a.txt",
    });
    defer run.deinit(alloc);
    server.join(thread) catch |err| return err;

    try t.expectEqualStrings("", run.stderr);
    try t.expectEqual(@as(u8, 0), run.code);
    var turns = try captureTwoTurns(alloc, &server);
    defer turns.deinit(alloc);

    // Nothing before the new messages may move: a server-side prefix cache
    // matches the tokens it already holds, and a byte that moved is a miss.
    try t.expectEqualStrings(bodyHead(turns.first), bodyHead(turns.second));
    // The messages of the first turn come back byte for byte as the head of
    // the second turn's message list.
    try expectArrayPrefix(messagesArray(turns.second), messagesArray(turns.first));
    // The tools are the same list in the same order with the same schemas.
    try t.expectEqualStrings(
        toolsArray(turns.first) orelse return error.TestUnexpectedResult,
        toolsArray(turns.second) orelse return error.TestUnexpectedResult,
    );
    // Nothing volatile rides near the start of the prompt.
    try expectNoVolatile(bodyHead(turns.second));

    // CACHE-7: the fields pi sends for the cache are in the native body. The
    // stub's base URL is not api.openai.com, so no `prompt_cache_key`, but a
    // generic provider supports `store` and usage in the stream, and pi sends
    // both on every turn.
    try t.expect(std.mem.indexOf(u8, turns.second, "\"store\":false") != null);
    try t.expect(std.mem.indexOf(u8, turns.second, "\"stream_options\":{\"include_usage\":true}") != null);
    try t.expect(std.mem.indexOf(u8, turns.second, "prompt_cache_key") == null);
}

// ── Pi-profile mode ───────────────────────────────────────────────────

/// A Pi agent directory: pi's `models.json`, `settings.json` and `auth.json`,
/// with the same custom provider the native run uses.
const PiProfile = struct {
    env: *Env,
    dir: []u8,

    fn init(alloc: std.mem.Allocator, env: *Env, base_url: []const u8) !PiProfile {
        const dir = try std.fs.path.join(alloc, &.{ env.root, "agent" });
        errdefer alloc.free(dir);
        try iog.makePath(env.tmp.dir, "agent");
        const models = try std.fmt.allocPrint(
            alloc,
            "{{\"providers\":{{\"hub\":{{\"baseUrl\":\"{s}\",\"api\":\"openai-completions\",\"apiKey\":\"stub\",\"models\":[{{\"id\":\"glm-5.3-flash\",\"name\":\"GLM\",\"contextWindow\":200000,\"maxTokens\":32000}}]}}}}}}",
            .{base_url},
        );
        defer alloc.free(models);
        try iog.writeFile(env.tmp.dir, "agent/models.json", models);
        try iog.writeFile(env.tmp.dir, "agent/settings.json", "{\"defaultProvider\":\"hub\",\"defaultModel\":\"glm-5.3-flash\"}");
        try iog.writeFile(env.tmp.dir, "agent/auth.json", "{\"hub\":{\"type\":\"api_key\",\"key\":\"stub\"}}");
        return .{ .env = env, .dir = dir };
    }

    fn deinit(self: *PiProfile) void {
        self.env.alloc.free(self.dir);
    }
};

test "CACHE-5 two consecutive Pi-profile turns send a byte-identical prefix" {
    const alloc = t.allocator;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var env = try Env.init(alloc, &tmp);
    defer env.deinit();

    var server = try cacheServer(alloc);
    defer server.deinit();
    const base = try server.urlAlloc(alloc, "/v1");
    defer alloc.free(base);
    var profile = try PiProfile.init(alloc, &env, base);
    defer profile.deinit();

    const thread = try server.spawn();
    var run = try env.run(&.{
        "--pi-profile", profile.dir, "--no-context-files", "-p", "read a.txt",
    });
    defer run.deinit(alloc);
    server.join(thread) catch |err| return err;

    try t.expectEqualStrings("", run.stderr);
    try t.expectEqual(@as(u8, 0), run.code);
    var turns = try captureTwoTurns(alloc, &server);
    defer turns.deinit(alloc);

    try t.expectEqualStrings(bodyHead(turns.first), bodyHead(turns.second));
    try expectArrayPrefix(messagesArray(turns.second), messagesArray(turns.first));
    try t.expectEqualStrings(
        toolsArray(turns.first) orelse return error.TestUnexpectedResult,
        toolsArray(turns.second) orelse return error.TestUnexpectedResult,
    );
    try expectNoVolatile(bodyHead(turns.second));
}
