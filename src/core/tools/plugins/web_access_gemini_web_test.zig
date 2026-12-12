//! Public helper requests compared with the exact injected-fetch TS oracle.
const std = @import("std");
const OhSnap = @import("ohsnap");
const gemini = @import("web_access_gemini_web.zig");
const browser = @import("web_access_browser_session.zig");
const plugin = @import("../plugin.zig");
const tools = @import("../../tools.zig");
const iog = @import("iog");
const oh = OhSnap{};
const a = std.testing.allocator;
const cookies = [_]browser.Cookie{
    .{ .name = "__Secure-1PSID", .value = "fixture-psid" },
    .{ .name = "__Secure-1PSIDTS", .value = "fixture-ts" },
};
pub const Input = struct {
    body: []const u8 = "",
    status: u16 = 200,
    headers: []const plugin.Http.Header = &.{},
    failure: ?[]const u8 = null,
};
const Request = struct {
    url: []const u8,
    method: plugin.Http.Method,
    cookie: []const u8,
    model: []const u8,
    body: []const u8,
    max_redirects: u8,
    timeout_ms: ?u64,
    redirect: plugin.Http.Redirect,
    max_header_bytes: usize,
    connect_timeout_ms: ?u64,
    proxy: ?[]const u8,
    trust_env_proxy: bool,
    content_type: []const u8,
    push_id: []const u8,
};
pub const Net = struct {
    http: plugin.Http = .{ .vt = &plugin.Http.Bind(Net, fetch).vt },
    arena: std.heap.ArenaAllocator,
    responses: []const Input,
    requests: std.ArrayList(Request) = .empty,
    cancel_after: ?*Cancel = null,
    delay_first_ms: i64 = 0,
    pub fn init(responses: []const Input) Net {
        return .{ .arena = std.heap.ArenaAllocator.init(a), .responses = responses };
    }
    pub fn deinit(self: *Net) void {
        self.arena.deinit();
    }
    pub fn context(self: *Net) plugin.Ctx {
        return .{ .alloc = a, .http = &self.http };
    }
    fn header(headers: []const plugin.Http.Header, name: []const u8) []const u8 {
        for (headers) |entry| if (std.ascii.eqlIgnoreCase(entry.name, name)) return entry.value;
        return "";
    }
    fn fetch(self: *Net, alloc: std.mem.Allocator, req: plugin.Http.Request, _: ?*tools.CancelSrc) error{OutOfMemory}!plugin.Http.Reply {
        const memory = self.arena.allocator();
        const index = self.requests.items.len;
        try self.requests.append(memory, .{
            .url = try memory.dupe(u8, req.url),
            .method = req.method,
            .cookie = try memory.dupe(u8, header(req.headers, "cookie")),
            .model = try memory.dupe(u8, header(req.headers, "x-goog-ext-525001261-jspb")),
            .body = try memory.dupe(u8, req.body orelse ""),
            .max_redirects = req.max_redirects,
            .timeout_ms = req.timeout_ms,
            .redirect = req.redirect,
            .max_header_bytes = req.max_header_bytes,
            .connect_timeout_ms = req.connect_timeout_ms,
            .proxy = if (req.proxy) |v| try memory.dupe(u8, v) else null,
            .trust_env_proxy = req.trust_env_proxy,
            .content_type = try memory.dupe(u8, header(req.headers, "content-type")),
            .push_id = try memory.dupe(u8, header(req.headers, "push-id")),
        });
        if (index == 0 and self.delay_first_ms != 0) {
            std.Io.sleep(iog.get(), .fromMilliseconds(self.delay_first_ms), .awake) catch |err| return .{ .failed = .{ .phase = .fetch, .reason = .aborted, .message = try alloc.dupe(u8, @errorName(err)) } };
        }
        if (self.cancel_after) |cancel| cancel.stopped = true;
        const response = if (index < self.responses.len) self.responses[index] else Input{ .failure = "Owned fixture exhausted" };
        if (response.failure) |message| return .{ .failed = .{ .phase = .fetch, .message = try alloc.dupe(u8, message) } };
        var arena = std.heap.ArenaAllocator.init(alloc);
        defer arena.deinit();
        const staged = arena.allocator();
        const final_url = try staged.dupe(u8, req.url);
        const body = try staged.dupe(u8, response.body);
        const headers = try staged.alloc(plugin.Http.ResponseHeader, response.headers.len);
        for (response.headers, headers) |entry, *owned| {
            owned.* = .{ .name = try staged.dupe(u8, entry.name), .value = try staged.dupe(u8, entry.value) };
        }
        // Transfer the fully allocated response only after each allocation succeeds.
        const out_url = try alloc.dupe(u8, final_url);
        errdefer alloc.free(out_url);
        const out_body = try alloc.dupe(u8, body);
        errdefer alloc.free(out_body);
        const out_headers = try alloc.alloc(plugin.Http.ResponseHeader, headers.len);
        var count: usize = 0;
        errdefer {
            for (out_headers[0..count]) |entry| {
                alloc.free(entry.name);
                alloc.free(entry.value);
            }
            alloc.free(out_headers);
        }
        for (headers, out_headers) |entry, *owned| {
            const name = try alloc.dupe(u8, entry.name);
            errdefer alloc.free(name);
            const value = try alloc.dupe(u8, entry.value);
            owned.* = .{ .name = name, .value = value };
            count += 1;
        }
        return .{ .response = .{ .final_url = out_url, .status = response.status, .content_type = null, .headers = out_headers, .body = out_body } };
    }
};
const Text = struct {
    value: []const u8,
    pub fn format(self: Text, writer: *std.Io.Writer) !void {
        try writer.writeAll(self.value);
    }
};
const Shown = struct {
    result: gemini.QueryOutcome,
    pub fn format(self: Shown, writer: *std.Io.Writer) !void {
        switch (self.result) {
            .answer => |value| try writer.print("answer: {s}", .{value}),
            .failed => |failure| try writer.print("{s}: {s}", .{ failure.kind.name(), failure.message }),
        }
    }
};
const Requests = struct {
    net: *const Net,
    pub fn format(self: Requests, writer: *std.Io.Writer) !void {
        for (self.net.requests.items, 0..) |req, index| {
            if (index != 0) try writer.writeAll("\n");
            try writer.print("{s} {s}\ncookie: {s}\nmodel:", .{ @tagName(req.method), req.url, req.cookie });
            if (req.model.len != 0) try writer.print(" {s}", .{req.model});
            try writer.writeAll("\nbody:");
            if (req.body.len != 0) try writer.print(" {s}", .{req.body});
        }
    }
};
const answer_body = ")]}\\n[[\"wrb.fr\",null,\"[null,null,null,null,[[\\\"id\\\",[\\\"Answer [Source](https://example.test/a)\\\"]]]]\"]]";
test "P23-GEMINI-WEB account email prefers oPEP7c and decodes source escape" {
    var net = Net.init(&.{.{ .body = "\"oPEP7c\":\"owner\\u0040example.test\" \"email\":\"wrong@example.test\"" }});
    defer net.deinit();
    const ctx = net.context();
    const email = try gemini.activeEmail(&ctx, &cookies);
    defer if (email) |value| a.free(value);
    try oh.snap(@src(),
        \\owner@example.test
    ).expectEqualFmt(Text{ .value = email.? });
    try std.testing.expectEqual(@as(usize, 1), net.requests.items.len);
    try std.testing.expectEqual(@as(u8, 0), net.requests.items[0].max_redirects);
    try std.testing.expect(net.requests.items[0].timeout_ms.? <= 10000);
}
test "P23-GEMINI-WEB account fallback uses ListAccounts after app failure" {
    var net = Net.init(&.{ .{ .failure = "Owned app network error" }, .{ .body = ")]}'\n[[\"Owner\",\"email@example.test\"]]" } });
    defer net.deinit();
    const ctx = net.context();
    const email = try gemini.activeEmail(&ctx, &cookies);
    defer if (email) |value| a.free(value);
    try oh.snap(@src(),
        \\email@example.test
    ).expectEqualFmt(Text{ .value = email.? });
    try std.testing.expectEqual(@as(usize, 2), net.requests.items.len);
    try oh.snap(@src(),
        \\https://accounts.google.com/ListAccounts?gpsia=1&source=ChromiumBrowser&laf=b64bin&json=standard
    ).expectEqualFmt(Text{ .value = net.requests.items[1].url });
}
test "P23-GEMINI-WEB no cookie values avoids every HTTP request" {
    var net = Net.init(&.{});
    defer net.deinit();
    const ctx = net.context();
    const email = try gemini.activeEmail(&ctx, &.{.{ .name = "empty", .value = "" }});
    defer if (email) |value| a.free(value);
    try std.testing.expect(email == null);
    try std.testing.expectEqual(@as(usize, 0), net.requests.items.len);
}
test "P23-GEMINI-WEB exact token default model and form request produce caller owned answer" {
    var net = Net.init(&.{ .{ .body = "\"SNlM0e\":\"owned-token\"" }, .{ .body = answer_body } });
    defer net.deinit();
    const ctx = net.context();
    const out = try gemini.queryWithCookies(&ctx, "owned question", &cookies, .{});
    defer out.deinit(a);
    try oh.snap(@src(),
        \\answer: Answer [Source](https://example.test/a)
    ).expectEqualFmt(Shown{ .result = out });
    try oh.snap(@src(),
        \\get https://gemini.google.com/app
        \\cookie: __Secure-1PSID=fixture-psid; __Secure-1PSIDTS=fixture-ts
        \\model:
        \\body:
        \\post https://gemini.google.com/_/BardChatUi/data/assistant.lamda.BardFrontendService/StreamGenerate
        \\cookie: __Secure-1PSID=fixture-psid; __Secure-1PSIDTS=fixture-ts
        \\model: [1,null,null,null,"9d8ca3786ebdfbea",null,null,0,[4]]
        \\body: at=owned-token&f.req=%5Bnull%2C%22%5B%5B%5C%22owned+question%5C%22%5D%2Cnull%2Cnull%5D%22%5D
    ).expectEqualFmt(Requests{ .net = &net });
}
test "P23-GEMINI-WEB cross origin redirect refuses cookies before second request" {
    var net = Net.init(&.{.{ .status = 302, .headers = &.{.{ .name = "LOCATION", .value = "https://other.test/steal" }} }});
    defer net.deinit();
    const ctx = net.context();
    const out = try gemini.queryWithCookies(&ctx, "owned question", &cookies, .{});
    defer out.deinit(a);
    try oh.snap(@src(),
        \\auth: Refusing to send Google cookies across origins: https://gemini.google.com -> https://other.test
    ).expectEqualFmt(Shown{ .result = out });
    try std.testing.expectEqual(@as(usize, 1), net.requests.items.len);
}
test "P23-GEMINI-WEB unsupported model fails before HTTP" {
    var net = Net.init(&.{});
    defer net.deinit();
    const ctx = net.context();
    const out = try gemini.queryWithCookies(&ctx, "owned question", &cookies, .{ .model = "unsupported-owned-model" });
    defer out.deinit(a);
    try oh.snap(@src(),
        \\unsupported: Gemini Web does not support model unsupported-owned-model; configure Gemini API or choose a supported Gemini Web model.
    ).expectEqualFmt(Shown{ .result = out });
    try std.testing.expectEqual(@as(usize, 0), net.requests.items.len);
}
test "P23-GEMINI-WEB alternate token and empty response preserve explicit error" {
    var net = Net.init(&.{ .{ .body = "\"thykhd\":\"alternate-token\"" }, .{ .body = "[]" } });
    defer net.deinit();
    const ctx = net.context();
    const out = try gemini.queryWithCookies(&ctx, "owned question", &cookies, .{});
    defer out.deinit(a);
    try oh.snap(@src(),
        \\invalid-response: Gemini Web returned empty response
    ).expectEqualFmt(Shown{ .result = out });
    try std.testing.expectEqual(@as(usize, 2), net.requests.items.len);
}

const Hex = struct {
    bytes: []const u8,
    pub fn format(self: Hex, writer: *std.Io.Writer) !void {
        for (self.bytes) |byte| try writer.print("{x:0>2}", .{byte});
    }
};
const Cancel = struct {
    cancel_src: tools.CancelSrc = .{ .vt = &tools.CancelSrc.Bind(Cancel, canceled).vt },
    stopped: bool = false,
    fn canceled(self: *Cancel) bool {
        return self.stopped;
    }
};
fn policies(net: *const Net) !void {
    for (net.requests.items) |req| {
        try std.testing.expectEqual(if (req.method == .get) plugin.Http.Redirect.manual else plugin.Http.Redirect.@"error", req.redirect);
        try std.testing.expectEqual(@as(usize, 4 * 1024 * 1024), req.max_header_bytes);
        try std.testing.expectEqual(@as(?u64, 30000), req.connect_timeout_ms);
        try std.testing.expect(req.proxy == null);
        try std.testing.expect(req.trust_env_proxy);
        try std.testing.expect(req.timeout_ms != null and req.timeout_ms.? <= 120000);
    }
}
fn decodedPayload(alloc: std.mem.Allocator, body: []const u8) ![]const u8 {
    const index = std.mem.indexOf(u8, body, "&f.req=") orelse return error.MissingFixturePayload;
    const value = try alloc.dupe(u8, body[index + "&f.req=".len ..]);
    for (value) |*c| if (c.* == '+') {
        c.* = ' ';
    };
    return std.Uri.percentDecodeInPlace(value);
}
test "P23-GEMINI-WEB source JSON account duplicate properties use the last value" {
    var net = Net.init(&.{ .{ .body = "no account in HTML" }, .{ .body = "{\"email\":\"old@example.test\",\"email\":\"new@example.test\"}" } });
    defer net.deinit();
    const ctx = net.context();
    const email = try gemini.activeEmail(&ctx, &cookies);
    defer if (email) |value| a.free(value);
    try oh.snap(@src(),
        \\new@example.test
    ).expectEqualFmt(Text{ .value = email.? });
}
test "P23-GEMINI-WEB source HTML key regex accepts ECMAScript non ASCII whitespace" {
    var net = Net.init(&.{.{ .body = "\"email\":\"wrong@example.test\" \"oPEP7c\"\xc2\xa0:\xc2\xa0\"right@example.test\"" }});
    defer net.deinit();
    const ctx = net.context();
    const email = try gemini.activeEmail(&ctx, &cookies);
    defer if (email) |value| a.free(value);
    try oh.snap(@src(),
        \\right@example.test
    ).expectEqualFmt(Text{ .value = email.? });
}
test "P23-GEMINI-WEB source token regex rejects JS line separators before alternate token" {
    var net = Net.init(&.{ .{ .body = "\"SNlM0e\":\"bad\xe2\x80\xa8token\" \"thykhd\":\"alternate-token\"" }, .{ .body = answer_body } });
    defer net.deinit();
    const ctx = net.context();
    const out = try gemini.queryWithCookies(&ctx, "owned question", &cookies, .{});
    defer out.deinit(a);
    try std.testing.expectEqual(@as(usize, 2), net.requests.items.len);
    const body = net.requests.items[1].body;
    try std.testing.expect(std.mem.startsWith(u8, body, "at=alternate-token&"));
}
test "P23-GEMINI-WEB relative manual redirect keeps origin and empty Location returns body" {
    var net = Net.init(&.{
        .{ .status = 302, .headers = &.{.{ .name = "Location", .value = "/retry?owned=1" }} },
        .{ .status = 302, .headers = &.{.{ .name = "Location", .value = "" }}, .body = "\"SNlM0e\":\"owned-token\"" },
        .{ .body = answer_body },
    });
    defer net.deinit();
    const ctx = net.context();
    const out = try gemini.queryWithCookies(&ctx, "owned question", &cookies, .{});
    defer out.deinit(a);
    try oh.snap(@src(),
        \\answer: Answer [Source](https://example.test/a)
    ).expectEqualFmt(Shown{ .result = out });
    try oh.snap(@src(),
        \\https://gemini.google.com/retry?owned=1
    ).expectEqualFmt(Text{ .value = net.requests.items[1].url });
    try policies(&net);
}
test "P23-GEMINI-WEB actual owned uploads precede query and preserve file IDs plus YouTube suffix" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try iog.writeFile(tmp.dir, "clip.bin", "\x00\xfffixture");
    try iog.writeFile(tmp.dir, "frame.bin", "owned-frame");
    const home = try iog.realpathAlloc(a, tmp.dir, ".");
    defer a.free(home);
    const first = try std.fs.path.join(a, &.{ home, "clip.bin" });
    defer a.free(first);
    const second = try std.fs.path.join(a, &.{ home, "frame.bin" });
    defer a.free(second);
    var net = Net.init(&.{ .{ .body = "\"SNlM0e\":\"owned-token\"" }, .{ .body = "upload-one" }, .{ .body = "upload-two" }, .{ .body = answer_body } });
    defer net.deinit();
    const ctx = net.context();
    const out = try gemini.queryWithCookies(&ctx, "owned question", &cookies, .{ .files = &.{ first, second }, .youtube_url = "https://youtu.be/fixture" });
    defer out.deinit(a);
    try std.testing.expectEqual(@as(usize, 4), net.requests.items.len);
    for (net.requests.items[1..3]) |req| {
        try oh.snap(@src(),
            \\https://content-push.googleapis.com/upload
        ).expectEqualFmt(Text{ .value = req.url });
        try oh.snap(@src(),
            \\feeds/mcudyrk2a4khkz
        ).expectEqualFmt(Text{ .value = req.push_id });
        try std.testing.expect(std.mem.startsWith(u8, req.content_type, "multipart/form-data; boundary=----FormBoundary"));
        const boundary = req.content_type["multipart/form-data; boundary=".len..];
        const footer = try std.fmt.allocPrint(a, "\r\n--{s}--\r\n", .{boundary});
        defer a.free(footer);
        try std.testing.expect(std.mem.endsWith(u8, req.body, footer));
    }
    const data_start = (std.mem.indexOf(u8, net.requests.items[1].body, "\r\n\r\n") orelse return error.MissingFixtureFile) + 4;
    const data_end = std.mem.lastIndexOf(u8, net.requests.items[1].body, "\r\n--") orelse return error.MissingFixtureFile;
    try oh.snap(@src(),
        \\00ff66697874757265
    ).expectEqualFmt(Hex{ .bytes = net.requests.items[1].body[data_start..data_end] });
    try std.testing.expect(std.mem.indexOf(u8, net.requests.items[1].body, "filename=\"clip.bin\"\r\nContent-Type: application/octet-stream") != null);
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const payload = try decodedPayload(arena.allocator(), net.requests.items[3].body);
    try oh.snap(@src(),
        \\[null,"[[\"owned question\\n\\nYouTube video: https://youtu.be/fixture\",0,null,[[[\"upload-one\",1]],[[\"upload-two\",1]]]],null,null]"]
    ).expectEqualFmt(Text{ .value = payload });
    try policies(&net);
}
test "P23-GEMINI-WEB cancellation before token and during owned HTTP response stops downstream work" {
    var canceled: Cancel = .{ .stopped = true };
    var net = Net.init(&.{.{ .body = "\"SNlM0e\":\"owned-token\"" }});
    defer net.deinit();
    var ctx = net.context();
    ctx.cancel = &canceled.cancel_src;
    try std.testing.expectError(error.Aborted, gemini.queryWithCookies(&ctx, "owned question", &cookies, .{}));
    try std.testing.expectEqual(@as(usize, 0), net.requests.items.len);
    canceled.stopped = false;
    net.cancel_after = &canceled;
    try std.testing.expectError(error.Aborted, gemini.queryWithCookies(&ctx, "owned question", &cookies, .{}));
    try std.testing.expectEqual(@as(usize, 1), net.requests.items.len);
}
fn allocatedQuery(alloc: std.mem.Allocator) !void {
    var net = Net.init(&.{ .{ .body = "\"SNlM0e\":\"owned-token\"" }, .{ .body = answer_body } });
    defer net.deinit();
    var ctx = net.context();
    ctx.alloc = alloc;
    const out = try gemini.queryWithCookies(&ctx, "owned question", &cookies, .{});
    defer out.deinit(alloc);
    try std.testing.expect(out == .answer);
}
test "P23-GEMINI-WEB public token plus request parsing propagates every allocation failure" {
    try std.testing.checkAllAllocationFailures(a, allocatedQuery, .{});
}

const SearchShown = struct {
    result: @import("web_access_search.zig").Outcome,
    pub fn format(self: SearchShown, writer: *std.Io.Writer) !void {
        switch (self.result) {
            .failed => |failure| try writer.print("{s}: {s}", .{ failure.kind.name(), failure.message }),
            .ok => |response| {
                try writer.print("provider: {s}\nanswer: {s}", .{ response.provider, response.answer });
                for (response.results) |entry| {
                    try writer.print("\nsource: {s} | {s} |", .{ entry.title, entry.url });
                    if (entry.snippet.len != 0) try writer.print(" {s}", .{entry.snippet});
                }
            },
        }
    }
};
test "P23-GEMINI-WEB public search reuses cookies and returns owned deduplicated groundings with exact prompt" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    const BrowserFixture = @import("web_access_browser_session_test.zig").Fixture;
    var fixture = try BrowserFixture.init("plain-account");
    var fixture_live = true;
    defer if (fixture_live) fixture.deinit();
    var net = Net.init(&.{ .{ .body = "\"SNlM0e\":\"owned-token\"" }, .{ .body = "[[null,null,\"[null,null,null,null,[[\\\"id\\\",[\\\"Answer [First](https://example.test/a), [Duplicate](https://example.test/a), [Other](http://other.test/b)\\\"]]]]\"]]" } });
    var net_live = true;
    defer if (net_live) net.deinit();
    var parsed = try std.json.parseFromSlice(std.json.Value, a, "{\"allowBrowserCookies\":true,\"browserCookies\":{\"browser\":\"chromium\",\"profile\":\"Default\"}}", .{});
    defer parsed.deinit();
    var ctx = fixture.context(a);
    ctx.http = &net.http;
    const out = (try gemini.search(&ctx, &parsed.value, "owned question", .{ .recency = .week, .domains = &.{ "example.test", "-bad.test" }, .num_results = 1 })).?;
    defer out.deinit(a);
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const payload = try decodedPayload(arena.allocator(), net.requests.items[1].body);
    try oh.snap(@src(),
        \\[null,"[[\"Search the web and answer the following question. Include source URLs for your claims.\\nFormat your response as:\\n1. A direct answer to the question\\n2. Cited sources as markdown links\\n\\nQuestion: owned question\\n\\nOnly include results from the past week.\\n\\nOnly cite sources from: example.test\\n\\nDo not cite sources from: bad.test\"],null,null]"]
    ).expectEqualFmt(Text{ .value = payload });
    try policies(&net);
    fixture.deinit();
    fixture_live = false;
    net.deinit();
    net_live = false;
    try oh.snap(@src(),
        \\provider: gemini
        \\answer: Answer [First](https://example.test/a), [Duplicate](https://example.test/a), [Other](http://other.test/b)
        \\source: First | https://example.test/a |
        \\source: Other | http://other.test/b |
    ).expectEqualFmt(SearchShown{ .result = out });
}
test "P23-GEMINI-WEB disabled search returns unavailable without HTTP or key commands" {
    const BrowserFixture = @import("web_access_browser_session_test.zig").Fixture;
    var fixture = try BrowserFixture.init("plain-account");
    defer fixture.deinit();
    var net = Net.init(&.{});
    defer net.deinit();
    var parsed = try std.json.parseFromSlice(std.json.Value, a, "{\"allowBrowserCookies\":false}", .{});
    defer parsed.deinit();
    var ctx = fixture.context(a);
    ctx.http = &net.http;
    try std.testing.expect((try gemini.search(&ctx, &parsed.value, "owned question", .{})) == null);
    try std.testing.expectEqual(@as(usize, 0), fixture.calls);
    try std.testing.expectEqual(@as(usize, 0), net.requests.items.len);
}
test "P23-GEMINI-WEB stream selects latest nonempty first candidate and card content alternative" {
    var net = Net.init(&.{ .{ .body = "\"SNlM0e\":\"owned-token\"" }, .{ .body = "[[null,null,\"[null,null,null,null,[[\\\"id\\\",[\\\"old\\\"]]]]\"],[null,null,\"not JSON\"],[null,null,\"[null,null,null,null,[[null,[\\\"http://googleusercontent.com/card_content/123\\\"],null,null,null,null,null,null,null,null,null,null,null,null,null,null,null,null,null,null,null,null,[\\\"latest alternate\\\"]],[\\\"ignored\\\",[\\\"wrong second candidate\\\"]]]]\"],[null,null,\"[null,null,null,null,[[\\\"empty\\\",[\\\"\\\"]]]]\"]]" } });
    defer net.deinit();
    const ctx = net.context();
    const out = try gemini.queryWithCookies(&ctx, "owned question", &cookies, .{});
    defer out.deinit(a);
    try oh.snap(@src(),
        \\answer: latest alternate
    ).expectEqualFmt(Shown{ .result = out });
}
const JsonFailure = struct {
    value: gemini.QueryOutcome,
    pub fn format(self: JsonFailure, writer: *std.Io.Writer) !void {
        switch (self.value) {
            .answer => |answer| try @import("../pi_args.zig").writeJsonString(writer, answer),
            .failed => |failed| try @import("../pi_args.zig").writeJsonString(writer, failed.message),
        }
    }
};
test "P23-GEMINI-WEB upload error uses 200 JS units and stops before model request" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try iog.writeFile(tmp.dir, "clip.bin", "owned");
    const path = try iog.realpathAlloc(a, tmp.dir, "clip.bin");
    defer a.free(path);
    const error_body = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa" ++ "\xf0\x9f\x98\x80tail";
    var net = Net.init(&.{ .{ .body = "\"SNlM0e\":\"owned-token\"" }, .{ .status = 403, .body = error_body } });
    defer net.deinit();
    const ctx = net.context();
    const out = try gemini.queryWithCookies(&ctx, "owned question", &cookies, .{ .files = &.{path} });
    defer out.deinit(a);
    try oh.snap(@src(),
        \\"File upload failed: 403 (aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\ud83d)"
    ).expectEqualFmt(JsonFailure{ .value = out });
    try std.testing.expectEqual(@as(usize, 2), net.requests.items.len);
}
fn allocatedUnsupported(alloc: std.mem.Allocator) !void {
    var net = Net.init(&.{});
    defer net.deinit();
    var ctx = net.context();
    ctx.alloc = alloc;
    const out = try gemini.queryWithCookies(&ctx, "owned", &cookies, .{ .model = "unsupported" });
    defer out.deinit(alloc);
    try std.testing.expect(out == .failed);
}
test "P23-GEMINI-WEB unsupported model failure owns its message across allocator failures" {
    try std.testing.checkAllAllocationFailures(a, allocatedUnsupported, .{});
}

fn allocatedSearch(failing: std.mem.Allocator, fixture: *@import("web_access_browser_session_test.zig").Fixture, config: *const std.json.Value) !void {
    // The failure sweep requires the same allocation points on every pass.
    // Decline optional in-place growth while keeping the failing allocator.
    var no_grow = @import("../../no_grow.zig").NoGrow.init(failing);
    const alloc = no_grow.allocator();
    var net = Net.init(&.{ .{ .body = "\"SNlM0e\":\"owned-token\"" }, .{ .body = answer_body } });
    defer net.deinit();
    var ctx = fixture.context(alloc);
    ctx.http = &net.http;
    const out = (try gemini.search(&ctx, config, "owned question", .{})).?;
    defer out.deinit(alloc);
    try std.testing.expect(out == .ok);
    try std.testing.expectEqual(@as(usize, 1), out.ok.results.len);
}
test "P23-GEMINI-WEB public real-profile search unwinds ownership across every allocation failure" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var fixture = try @import("web_access_browser_session_test.zig").Fixture.init("plain-account");
    defer fixture.deinit();
    var parsed = try std.json.parseFromSlice(std.json.Value, a, "{\"allowBrowserCookies\":true,\"browserCookies\":{\"browser\":\"chromium\",\"profile\":\"Default\"}}", .{});
    defer parsed.deinit();
    try std.testing.checkAllAllocationFailures(a, allocatedSearch, .{ &fixture, &parsed.value });
}
test "P23-GEMINI-WEB query uses one decreasing deadline across token and model HTTP requests" {
    var net = Net.init(&.{ .{ .body = "\"SNlM0e\":\"owned-token\"" }, .{ .body = answer_body } });
    defer net.deinit();
    net.delay_first_ms = 200;
    const ctx = net.context();
    const out = try gemini.queryWithCookies(&ctx, "owned question", &cookies, .{ .timeout_ms = 1000 });
    defer out.deinit(a);
    try std.testing.expect(out == .answer);
    try std.testing.expectEqual(@as(usize, 2), net.requests.items.len);
    const before = net.requests.items[0].timeout_ms.?;
    const after = net.requests.items[1].timeout_ms.?;
    // `std.Io.sleep(..., .awake)` is only as fine as the host clock tick:
    // Windows schedules it in 15.6 ms ticks and the wait is computed from a
    // coarse reading, so a requested N ms can return up to one tick early
    // (measured here: a 30 ms stub delay landed anywhere in 20.5-42.6 ms).
    // The 200 ms stub delay therefore keeps a 150 ms floor: the worst case
    // (one 15.6 ms tick lost) still leaves ~184 ms, 34 ms above the floor,
    // while the first request's deadline must still shrink by "about" the
    // time spent between the two requests.
    try std.testing.expect(after + 150 <= before);
}
test "P23-GEMINI-WEB model HTTP status and missing envelope retain explicit source errors" {
    var failed = Net.init(&.{ .{ .body = "\"SNlM0e\":\"owned-token\"" }, .{ .status = 503, .body = "unavailable" } });
    defer failed.deinit();
    const ctx = failed.context();
    const out = try gemini.queryWithCookies(&ctx, "owned question", &cookies, .{});
    defer out.deinit(a);
    try oh.snap(@src(),
        \\invalid-response: Gemini request failed: 503
    ).expectEqualFmt(Shown{ .result = out });
    var invalid = Net.init(&.{ .{ .body = "\"SNlM0e\":\"owned-token\"" }, .{ .body = "not a JSON envelope" } });
    defer invalid.deinit();
    const ctx2 = invalid.context();
    const invalid_out = try gemini.queryWithCookies(&ctx2, "owned question", &cookies, .{});
    defer invalid_out.deinit(a);
    try oh.snap(@src(),
        \\invalid-response: Gemini response did not contain a JSON payload.
    ).expectEqualFmt(Shown{ .result = invalid_out });
}

// Test-only routing changes the physical URL to owned loopback. The helper sees
// the fixed logical Google URLs and enforces its original-origin checks itself.
const Wire = struct {
    const NativeClient = @import("../../../app/plugin_http.zig").Client;
    const Mock = @import("../../../test/http_mock.zig");
    http: plugin.Http = .{ .vt = &plugin.Http.Bind(Wire, fetch).vt },
    client: NativeClient = .{},
    server: *Mock.Server,
    arena: std.heap.ArenaAllocator,
    logical_urls: std.ArrayList([]const u8) = .empty,
    fn init(server: *Mock.Server) Wire {
        return .{ .server = server, .arena = std.heap.ArenaAllocator.init(a) };
    }
    fn deinit(self: *Wire) void {
        self.arena.deinit();
    }
    fn fetch(self: *Wire, alloc: std.mem.Allocator, req: plugin.Http.Request, cancel: ?*tools.CancelSrc) error{OutOfMemory}!plugin.Http.Reply {
        const memory = self.arena.allocator();
        try self.logical_urls.append(memory, try memory.dupe(u8, req.url));
        const origins = [_][]const u8{ "https://gemini.google.com", "https://accounts.google.com", "https://content-push.googleapis.com" };
        var path: ?[]const u8 = null;
        for (origins) |origin| {
            if (std.mem.startsWith(u8, req.url, origin) and req.url.len > origin.len and req.url[origin.len] == '/') {
                path = req.url[origin.len..];
                break;
            }
        }
        const suffix = path orelse return .{ .failed = .{ .phase = .fetch, .message = try alloc.dupe(u8, "Owned wire route refused an unexpected logical origin") } };
        const url = self.server.urlAlloc(alloc, suffix) catch return error.OutOfMemory;
        defer alloc.free(url);
        var mapped = req;
        mapped.url = url;
        mapped.proxy = ""; // Explicit owned direct route, independent of process proxies.
        mapped.remote_policy = .{ .allow_loopback = true };
        return self.client.http.fetch(alloc, mapped, cancel);
    }
};
fn wireCookie(server: *const Wire.Mock.Server, index: usize) !void {
    const value = Wire.Mock.header(server.requestAt(index), "cookie") orelse return error.MissingWireCookie;
    try oh.snap(@src(),
        \\__Secure-1PSID=fixture-psid; __Secure-1PSIDTS=fixture-ts
    ).expectEqualFmt(Text{ .value = value });
}
test "P23-GEMINI-WEB real native HTTP token upload and model request retain large headers and wire bytes" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try iog.writeFile(tmp.dir, "clip.bin", "\x00\xfffixture");
    const path = try iog.realpathAlloc(a, tmp.dir, "clip.bin");
    defer a.free(path);
    const header_payload = try a.alloc(u8, 20000);
    defer a.free(header_payload);
    @memset(header_payload, 'a');
    const large_header = try std.fmt.allocPrint(a, "X-Owned: {s}", .{header_payload});
    defer a.free(large_header);
    var server = try Wire.Mock.Server.initOwned(a, &.{
        .{ .expect = .{ .method = "GET", .target = "/app" }, .resp = .{ .headers = &.{large_header}, .body = "\"SNlM0e\":\"wire-token\"" } },
        .{ .expect = .{ .method = "POST", .target = "/upload" }, .resp = .{ .body = "wire-upload" } },
        .{ .expect = .{ .method = "POST", .target = "/_/BardChatUi/data/assistant.lamda.BardFrontendService/StreamGenerate" }, .resp = .{ .body = answer_body } },
    });
    defer server.deinit();
    const thread = try server.spawn();
    var joined = false;
    defer if (!joined) {
        server.join(thread) catch |err| std.debug.panic("Owned wire server failed during cleanup: {s}", .{@errorName(err)});
    };
    var wire = Wire.init(&server);
    defer wire.deinit();
    const ctx: plugin.Ctx = .{ .alloc = a, .http = &wire.http };
    const out = try gemini.queryWithCookies(&ctx, "wire question", &cookies, .{ .files = &.{path} });
    defer out.deinit(a);
    joined = true;
    try server.join(thread);
    try oh.snap(@src(),
        \\answer: Answer [Source](https://example.test/a)
    ).expectEqualFmt(Shown{ .result = out });
    try std.testing.expectEqual(@as(usize, 3), server.requestCount());
    for (0..3) |index| try wireCookie(&server, index);
    const upload = server.requestAt(1);
    try oh.snap(@src(),
        \\feeds/mcudyrk2a4khkz
    ).expectEqualFmt(Text{ .value = Wire.Mock.header(upload, "push-id").? });
    const body_start = (std.mem.indexOf(u8, upload, "\r\n\r\n") orelse return error.MissingWireBody) + 4;
    const multipart = upload[body_start..];
    try std.testing.expect(std.mem.indexOf(u8, multipart, "filename=\"clip.bin\"\r\nContent-Type: application/octet-stream\r\n\r\n\x00\xfffixture\r\n") != null);
    const model_request = server.requestAt(2);
    try oh.snap(@src(),
        \\[1,null,null,null,"9d8ca3786ebdfbea",null,null,0,[4]]
    ).expectEqualFmt(Text{ .value = Wire.Mock.header(model_request, "x-goog-ext-525001261-jspb").? });
    const model_start = (std.mem.indexOf(u8, model_request, "\r\n\r\n") orelse return error.MissingWireBody) + 4;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const payload = try decodedPayload(arena.allocator(), model_request[model_start..]);
    try oh.snap(@src(),
        \\[null,"[[\"wire question\",0,null,[[[\"wire-upload\",1]]]],null,null]"]
    ).expectEqualFmt(Text{ .value = payload });
}
test "P23-GEMINI-WEB real native HTTP manual redirect and account fallback preserve logical origins" {
    // Sequence-only serving permits the API-only RED to take its incorrect
    // fallback route, so the observable email/requests fail rather than setup.
    var server = try Wire.Mock.Server.initSeqOwned(a, &.{
        .{ .status = "302 Found", .headers = &.{"Location: /next"}, .body = "ignored" },
        .{ .body = "no email in this HTML" },
        .{ .body = ")]}'\n[[\"Owner\",\"wire@example.test\"]]" },
    });
    defer server.deinit();
    const thread = try server.spawn();
    var joined = false;
    defer if (!joined) {
        server.join(thread) catch |err| std.debug.panic("Owned wire server failed during cleanup: {s}", .{@errorName(err)});
    };
    var wire = Wire.init(&server);
    defer wire.deinit();
    const ctx: plugin.Ctx = .{ .alloc = a, .http = &wire.http };
    const email = try gemini.activeEmail(&ctx, &cookies);
    defer if (email) |value| a.free(value);
    joined = true;
    try server.join(thread);
    try oh.snap(@src(),
        \\wire@example.test
    ).expectEqualFmt(Text{ .value = email orelse "<missing>" });
    try std.testing.expectEqual(@as(usize, 3), server.requestCount());
    try oh.snap(@src(),
        \\https://gemini.google.com/next
    ).expectEqualFmt(Text{ .value = wire.logical_urls.items[1] });
    try oh.snap(@src(),
        \\GET /next HTTP/1.1
    ).expectEqualFmt(Text{ .value = Wire.Mock.requestLine(server.requestAt(1)).? });
    for (0..3) |index| try wireCookie(&server, index);
}
