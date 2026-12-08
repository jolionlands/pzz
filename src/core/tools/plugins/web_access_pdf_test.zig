//! P23 PDF regressions derived from pi-web-access 0.33.0 pdf-extract.ts.
const std = @import("std");
const reader = @import("web_access_pdf_text.zig");
const oh = @import("ohsnap"){};
const pdf_mod = @import("web_access_pdf.zig");
const plugin = @import("../plugin.zig");
const iog = @import("iog");
const tools = @import("../../tools.zig");
const datalab = @import("web_access_pdf_datalab.zig");

// Contract checks below exercise source ordering, rather than treating every
// non-complete response as a credential refusal or requiring an unread PUT body.
const ContractHttp = struct {
    const Bind = plugin.Http.Bind(ContractHttp, fetch);
    http: plugin.Http = .{ .vt = &Bind.vt },
    scenario: enum { datalab, adc },
    upload_json: []const u8 = "{\"file_id\":\"public\",\"upload_url\":\"https://storage.invalid/public\"}",
    confirm_url: []const u8 = "",
    delete_url: []const u8 = "",
    token_url: []const u8 = "",
    token_body: []const u8 = "",
    token_status: u16 = 200,
    token_state: @FieldType(plugin.Http.Response, "body_state") = .complete,
    put_read: bool = false,
    calls: usize = 0,

    fn fetch(self: *ContractHttp, alloc: std.mem.Allocator, req: plugin.Http.Request, _: ?*tools.CancelSrc) AllocatorError!plugin.Http.Reply {
        self.calls += 1;
        if (self.scenario == .adc) {
            self.token_url = try alloc.dupe(u8, req.url);
            self.token_body = try alloc.dupe(u8, req.body orelse "");
            return .{ .response = .{ .final_url = null, .status = self.token_status, .content_type = null, .body = try alloc.dupe(u8, if (self.token_status == 200) "{\"access_token\":\"public-contract-token\",\"expires_in\":3600}" else "{\"error\":\"invalid_grant\"}"), .body_state = self.token_state } };
        }
        switch (req.method) {
            .post => return ProviderHttp.response(alloc, 200, if (std.mem.endsWith(u8, req.url, "/files/upload")) self.upload_json else "{\"status\":\"complete\",\"markdown\":\"public markdown\",\"page_count\":1}"),
            .put => {
                const head: plugin.Http.Head = .{ .status = 200, .status_text = "OK", .content_type = null, .content_length = 10 };
                const action = if (req.head_policy) |p| p.check(p.context, head) else .read;
                self.put_read = action == .read;
                return .{ .response = .{ .final_url = null, .status = 200, .content_type = null, .body = try alloc.dupe(u8, ""), .body_state = if (action == .skip) .skipped else .complete } };
            },
            .get => {
                self.confirm_url = try alloc.dupe(u8, req.url);
                return ProviderHttp.response(alloc, 200, "{\"reference\":\"datalab://public\"}");
            },
            .delete => {
                self.delete_url = try alloc.dupe(u8, req.url);
                return ProviderHttp.response(alloc, 204, "");
            },
            // `plugin.Http.Method` gained `head` with the HTTP-FINAL work; this
            // stub answers no HEAD, so one reaching it is a test failure.
            .head => return ProviderHttp.response(alloc, 500, "unexpected HEAD"),
        }
    }
};

test "P23-CONTRACT HTML ignores PDF-only invalid Datalab configuration" {
    const fetch_mod = @import("web_access_fetch.zig");
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try iog.realpathAlloc(alloc, tmp.dir, ".");
    var env: plugin.WindowsEnv = .{ .entries = &.{ .{ .key = "PI_CODING_AGENT_DIR", .value = root }, .{ .key = "DATALAB_MODE", .value = "public-invalid-mode" } } };
    var http: GateHttp = .{ .mime = "text/html", .body = "<html><title>Public</title><p>body</p></html>" };
    const ctx: plugin.Ctx = .{ .alloc = alloc, .http = &http.http, .env = env.env() };
    const result = try fetch_mod.extract(&ctx, alloc, "https://example.invalid/page", .{});
    try std.testing.expect(result.@"error" == null);
    try std.testing.expectEqual(@as(usize, 1), http.body_reads);
    try std.testing.expectEqual(@as(usize, 5 * 1024 * 1024), http.selected_limit);
    try std.testing.expectEqualStrings("Public\nbody", result.content);
}

test "P23-CONTRACT HTTP failure precedes PDF configuration and skips its body" {
    const fetch_mod = @import("web_access_fetch.zig");
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try iog.realpathAlloc(alloc, tmp.dir, ".");
    var env: plugin.WindowsEnv = .{ .entries = &.{ .{ .key = "PI_CODING_AGENT_DIR", .value = root }, .{ .key = "DATALAB_MODE", .value = "public-invalid-mode" } } };
    var http: GateHttp = .{ .status = 503, .reason = "Service Unavailable" };
    const ctx: plugin.Ctx = .{ .alloc = alloc, .http = &http.http, .env = env.env() };
    const result = try fetch_mod.extract(&ctx, alloc, "https://example.invalid/paper.pdf", .{});
    try std.testing.expectEqualStrings("HTTP 503: Service Unavailable", result.@"error".?);
    try std.testing.expectEqual(@as(usize, 0), http.body_reads);
}

test "P23-CONTRACT detected PDF rejects invalid configuration before reading" {
    const fetch_mod = @import("web_access_fetch.zig");
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try iog.realpathAlloc(alloc, tmp.dir, ".");
    var env: plugin.WindowsEnv = .{ .entries = &.{ .{ .key = "PI_CODING_AGENT_DIR", .value = root }, .{ .key = "DATALAB_MODE", .value = "public-invalid-mode" } } };
    var http: GateHttp = .{};
    const ctx: plugin.Ctx = .{ .alloc = alloc, .http = &http.http, .env = env.env() };
    const result = try fetch_mod.extract(&ctx, alloc, "https://example.invalid/document", .{});
    try std.testing.expect(std.mem.startsWith(u8, result.@"error".?, "Failed to parse datalab mode:"));
    try std.testing.expectEqual(@as(usize, 0), http.body_reads);
    // A transport call must happen first, because this URL has no PDF suffix.
    try std.testing.expect(http.requested_max != 0);
}

test "P23-CONTRACT Datalab normalizes numeric and Unicode-trimmed file identifiers" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const cases = [_]struct { json: []const u8, encoded: []const u8 }{
        .{ .json = "9007199254740993", .encoded = "9007199254740992" },
        .{ .json = "1e21", .encoded = "1e%2B21" },
        .{ .json = "1e-7", .encoded = "1e-7" },
        .{ .json = "-0.0", .encoded = "0" },
        .{ .json = "\"\\u3000public/file\\ufeff\"", .encoded = "public%2Ffile" },
    };
    for (cases) |case| {
        var http: ContractHttp = .{ .scenario = .datalab, .upload_json = try std.fmt.allocPrint(alloc, "{{\"file_id\":{s},\"upload_url\":\"https://storage.invalid/public\"}}", .{case.json}) };
        const ctx: plugin.Ctx = .{ .alloc = alloc, .http = &http.http };
        const result = try datalab.convert(&ctx, alloc, .{ .datalab_key = "public-contract-key" }, fixture, "paper");
        try std.testing.expect(result == .ok);
        try std.testing.expectEqualStrings(try std.fmt.allocPrint(alloc, "{s}/files/{s}/confirm", .{ datalab.default_base, case.encoded }), http.confirm_url);
        try std.testing.expectEqualStrings(try std.fmt.allocPrint(alloc, "{s}/files/{s}", .{ datalab.default_base, case.encoded }), http.delete_url);
    }
}

test "P23-CONTRACT Datalab successful PUT does not consume a response body" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var http: ContractHttp = .{ .scenario = .datalab };
    const ctx: plugin.Ctx = .{ .alloc = alloc, .http = &http.http };
    const result = try datalab.convert(&ctx, alloc, .{ .datalab_key = "public-contract-key" }, fixture, "paper");
    try std.testing.expect(result == .ok);
    try std.testing.expectEqual(false, http.put_read);
    try std.testing.expectEqual(@as(usize, 5), http.calls);
}

test "P23-CONTRACT native Datalab PUT succeeds without the advertised response body" {
    const mock = @import("../../../test/http_mock.zig");
    const native = @import("../../../app/plugin_http.zig");
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var storage = try mock.Server.initSeqOwned(std.testing.allocator, &.{.{ .headers = &.{"Content-Length: 100"} }});
    defer storage.deinit();
    const upload_url = try storage.urlAlloc(alloc, "/public-upload");
    const upload = try std.fmt.allocPrint(alloc, "{{\"file_id\":\"public\",\"upload_url\":\"{s}\"}}", .{upload_url});
    var api = try mock.Server.initSeqOwned(std.testing.allocator, &.{
        .{ .body = upload },
        .{ .body = "{\"reference\":\"datalab://public\"}" },
        .{ .body = "{\"status\":\"complete\",\"markdown\":\"public markdown\",\"page_count\":1}" },
        .{ .status = "204 No Content" },
    });
    defer api.deinit();
    const storage_thread = try storage.spawn();
    defer storage.join(storage_thread) catch @panic("public storage fixture failed");
    const api_thread = try api.spawn();
    defer api.join(api_thread) catch @panic("public API fixture failed");
    var env: plugin.WindowsEnv = .{ .entries = &.{.{ .key = "DATALAB_API_BASE", .value = try api.urlAlloc(alloc, "") }} };
    var client: native.Client = .{};
    const ctx: plugin.Ctx = .{ .alloc = alloc, .http = &client.http, .env = env.env() };
    const result = try datalab.convert(&ctx, alloc, .{ .datalab_key = "public-loopback-key", .timeout_ms = 3000 }, fixture, "paper");
    try std.testing.expect(result == .ok);
    try std.testing.expectEqualStrings("public markdown", result.ok.markdown);
    try std.testing.expectEqual(@as(usize, 1), storage.requestCount());
    try std.testing.expectEqual(@as(usize, 4), api.requestCount());
}

test "P23-CONTRACT incomplete ADC error body is not a credential rejection" {
    const adc = @import("web_access_pdf_adc.zig");
    const common = @import("web_access_pdf_http.zig");
    const credential = @import("web_access_credential.zig");
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try iog.writeFile(tmp.dir, "public-incomplete-adc.json", "{\"client_id\":\"public-contract-incomplete\",\"client_secret\":\"public-secret\",\"refresh_token\":\"public-refresh\"}");
    const path = try iog.realpathAlloc(alloc, tmp.dir, "public-incomplete-adc.json");
    var http: ContractHttp = .{ .scenario = .adc, .token_status = 400, .token_state = .truncated };
    const ctx: plugin.Ctx = .{ .alloc = alloc, .http = &http.http };
    const result = try adc.accessToken(&ctx, alloc, .{ .path = path, .project = "public", .location = "us" }, common.now() + 3000);
    try std.testing.expect(result == .failed);
    try std.testing.expectEqual(false, credential.isFailure(result.failed, "Gemini ADC"));
    try std.testing.expectEqualStrings("Gemini ADC token exchange response too large", result.failed);
}

test "P23-CONTRACT custom ADC token endpoint retains the pinned JWT audience" {
    const adc = @import("web_access_pdf_adc.zig");
    const common = @import("web_access_pdf_http.zig");
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const json = try std.fmt.allocPrint(alloc, "{f}", .{std.json.fmt(.{ .type = "service_account", .client_email = "public-contract@example.invalid", .private_key = @embedFile("web_access_pdf_public_rsa_fixture.pem"), .token_uri = "https://public-token.invalid/exchange" }, .{})});
    try iog.writeFile(tmp.dir, "public-custom-adc.json", json);
    const path = try iog.realpathAlloc(alloc, tmp.dir, "public-custom-adc.json");
    var http: ContractHttp = .{ .scenario = .adc };
    const ctx: plugin.Ctx = .{ .alloc = alloc, .http = &http.http };
    const result = try adc.accessToken(&ctx, alloc, .{ .path = path, .project = "public", .location = "us" }, common.now() + 3000);
    try std.testing.expect(result == .ok);
    try std.testing.expectEqualStrings("https://public-token.invalid/exchange", http.token_url);
    const assertion_at = std.mem.indexOf(u8, http.token_body, "&assertion=").? + "&assertion=".len;
    var parts = std.mem.splitScalar(u8, http.token_body[assertion_at..], '.');
    _ = parts.next().?;
    const claims64 = parts.next().?;
    const decoder = std.base64.url_safe_no_pad.Decoder;
    const decoded = try alloc.alloc(u8, try decoder.calcSizeForSlice(claims64));
    try decoder.decode(decoded, claims64);
    const claims = try std.json.parseFromSliceLeaky(std.json.Value, alloc, decoded, .{});
    try std.testing.expectEqualStrings("https://oauth2.googleapis.com/token", claims.object.get("aud").?.string);
}

test "P23-CONTRACT unknown PDF provider and invalid file mode use source defaults" {
    const config = @import("web_access_pdf_config.zig");
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try iog.realpathAlloc(alloc, tmp.dir, ".");
    try iog.writeFile(tmp.dir, "web-search.json", "{\"pdf\":{\"provider\":\"public-unknown\",\"datalabMode\":\"public-invalid\"}}");
    var env: plugin.WindowsEnv = .{ .entries = &.{ .{ .key = "PI_CODING_AGENT_DIR", .value = root }, .{ .key = "DATALAB_MODE", .value = " FAST " } } };
    const loaded = try config.load(alloc, env.env());
    try std.testing.expect(loaded == .ok);
    try std.testing.expectEqual(config.Provider.auto, loaded.ok.provider);
    try std.testing.expectEqualStrings("fast", loaded.ok.datalab_mode.?);
}

fn contractGateAllocations(alloc: std.mem.Allocator, profile: []const u8) !void {
    const fetch_mod = @import("web_access_fetch.zig");
    var env: plugin.WindowsEnv = .{ .entries = &.{.{ .key = "PI_CODING_AGENT_DIR", .value = profile }} };
    var http: GateHttp = .{};
    const ctx: plugin.Ctx = .{ .alloc = alloc, .http = &http.http, .env = env.env() };
    const result = try fetch_mod.extract(&ctx, alloc, "https://example.invalid/document", .{});
    defer result.deinit(alloc);
    try std.testing.expectEqualStrings("PDF extraction is disabled by pdf.enabled", result.@"error".?);
    try std.testing.expectEqual(@as(usize, 0), http.body_reads);
}

test "P23-CONTRACT lazy PDF header configuration propagates allocation failures" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const profile = try iog.realpathAlloc(std.testing.allocator, tmp.dir, ".");
    defer std.testing.allocator.free(profile);
    try iog.writeFile(tmp.dir, "web-search.json", "{\"pdf\":{\"enabled\":false}}");
    try std.testing.checkAllAllocationFailures(std.testing.allocator, contractGateAllocations, .{profile});
}

pub const fixture = @embedFile("web_access_pdf_fixture.pdf");

// Break caught: counting streams as pages, skipping FlateDecode content, or
// reading physical object order instead of the page tree loses this document.
test "P23-PDF compressed page tree preserves Unicode and blank page numbering" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try reader.read(arena.allocator(), fixture);
    try std.testing.expect(result == .pages);
    const json = try std.json.Stringify.valueAlloc(arena.allocator(), try descriptorWirePages(arena.allocator(), result.pages), .{});
    try oh.snap(@src(),
        \\[]u8
        \\  "[{"num":1,"text":"\u0000First € café\u0000continues"},{"num":3,"text":"Last line"}]"
    ).expectEqual(json);
}

const ProviderHttp = struct {
    const Bind = plugin.Http.Bind(ProviderHttp, fetch);
    http: plugin.Http = .{ .vt = &Bind.vt },
    scenario: enum { gateway, adc, adc_rejected, datalab_put_error },
    calls: usize = 0,
    url: []const u8 = "",
    auth: []const u8 = "",
    goog: []const u8 = "",
    timeout: ?u64 = null,
    upload_timeout: ?u64 = null,
    cleanup_timeout: ?u64 = null,
    token_body: []const u8 = "",
    pdf_matches: bool = false,

    fn response(alloc: std.mem.Allocator, status: u16, body: []const u8) !plugin.Http.Reply {
        return .{ .response = .{ .final_url = null, .status = status, .content_type = null, .body = try alloc.dupe(u8, body) } };
    }
    fn fetch(self: *ProviderHttp, alloc: std.mem.Allocator, req: plugin.Http.Request, _: ?*tools.CancelSrc) error{OutOfMemory}!plugin.Http.Reply {
        self.calls += 1;
        if (self.scenario == .datalab_put_error) {
            switch (req.method) {
                .post => {
                    self.upload_timeout = req.timeout_ms;
                    return response(alloc, 200, "{\"file_id\":\"public-file\",\"upload_url\":\"https://storage.invalid/upload\"}");
                },
                .put => return .{ .failed = .{ .phase = .fetch, .message = try alloc.dupe(u8, "transport refused public-datalab-key") } },
                .delete => {
                    self.cleanup_timeout = req.timeout_ms;
                    return response(alloc, 204, "");
                },
                else => return response(alloc, 500, "wrong method"),
            }
        }
        if (std.mem.eql(u8, req.url, "https://oauth2.googleapis.com/token")) {
            self.token_body = try alloc.dupe(u8, req.body orelse "");
            return response(alloc, if (self.scenario == .adc_rejected) 400 else 200, if (self.scenario == .adc_rejected) "{\"error\":\"invalid_grant\"}" else "{\"access_token\":\"public-adc-token\",\"expires_in\":3600}");
        }
        self.url = try alloc.dupe(u8, req.url);
        self.timeout = req.timeout_ms;
        for (req.headers) |h| {
            if (std.ascii.eqlIgnoreCase(h.name, "cf-aig-authorization") or std.ascii.eqlIgnoreCase(h.name, "authorization")) self.auth = try alloc.dupe(u8, h.value);
            if (std.ascii.eqlIgnoreCase(h.name, "x-goog-api-key")) self.goog = try alloc.dupe(u8, h.value);
        }
        const json = std.json.parseFromSliceLeaky(std.json.Value, alloc, req.body orelse "", .{}) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return response(alloc, 400, "invalid request JSON"),
        };
        if (json == .object) if (json.object.get("contents")) |cs| if (cs == .array and cs.array.items.len == 1) {
            const parts = cs.array.items[0].object.get("parts").?.array.items;
            const data = parts[0].object.get("inlineData").?.object.get("data").?.string;
            const decoder = std.base64.standard.Decoder;
            const n = decoder.calcSizeForSlice(data) catch return response(alloc, 400, "invalid base64");
            const decoded = try alloc.alloc(u8, n);
            decoder.decode(decoded, data) catch return response(alloc, 400, "invalid base64");
            self.pdf_matches = std.mem.eql(u8, decoded, fixture);
        };
        return response(alloc, 200, "{\"candidates\":[{\"finishReason\":\"STOP\",\"content\":{\"parts\":[{\"text\":\"<!-- Page 1 -->\\n# Paper\\n\\nTranscript\"}]}}]}");
    }
};

// Break caught: ignoring configured Gemini routing leaks the API key to the
// default host and cannot authenticate a Cloudflare AI Gateway.
test "P23-PDF Gemini gateway uses configured origin and gateway credential" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try iog.realpathAlloc(alloc, tmp.dir, ".");
    try iog.writeFile(tmp.dir, "web-search.json", "{\"geminiApiKey\":\"public-gemini-key\",\"cloudflareApiKey\":\"public-cf-key\",\"geminiBaseUrl\":\"https://gateway.ai.cloudflare.com/v1/acct/gateway/google-ai-studio/\",\"pdf\":{\"provider\":\"gemini\",\"maxPages\":2}}");
    var env: plugin.WindowsEnv = .{ .entries = &.{ .{ .key = "PI_CODING_AGENT_DIR", .value = root }, .{ .key = "TMPDIR", .value = root } } };
    var http: ProviderHttp = .{ .scenario = .gateway };
    const ctx: plugin.Ctx = .{ .alloc = alloc, .env = env.env(), .http = &http.http };
    const result = try pdf_mod.extract(&ctx, alloc, "https://example.invalid/paper.pdf", fixture);
    try std.testing.expect(result == .ok);
    const audit = try std.fmt.allocPrint(alloc, "{f}", .{std.json.fmt(.{ .url = http.url, .authorization = http.auth, .goog_key = http.goog, .bounded = http.timeout != null and http.timeout.? <= 120000 and http.timeout.? > 119000, .pdf_matches = http.pdf_matches }, .{})});
    try oh.snap(@src(),
        \\[]u8
        \\  "{"url":"https://gateway.ai.cloudflare.com/v1/acct/gateway/google-ai-studio/v1beta/models/gemini-3.6-flash:generateContent","authorization":"Bearer public-cf-key","goog_key":"","bounded":true,"pdf_matches":true}"
    ).expectEqual(audit);
    try std.testing.expect(std.mem.indexOf(u8, result.ok.content, "# Paper") == null);
}

// Break caught: ADC selection must perform the refresh-token exchange and use
// a Vertex Authorization header; credential rejection must stop the chain.
test "P23-PDF ADC refresh token routes to Vertex" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try iog.realpathAlloc(alloc, tmp.dir, ".");
    const adc_path = try std.fs.path.join(alloc, &.{ root, "public-adc.json" });
    try iog.writeFile(tmp.dir, "web-search.json", "{\"geminiAuth\":\"adc\",\"geminiProject\":\"public-project\",\"geminiLocation\":\"us-central1\",\"pdf\":{\"provider\":\"gemini\"}}");
    try iog.writeFile(tmp.dir, "public-adc.json", "{\"type\":\"authorized_user\",\"client_id\":\"public-client\",\"client_secret\":\"public-secret\",\"refresh_token\":\"public-refresh\"}");
    var env: plugin.WindowsEnv = .{ .entries = &.{ .{ .key = "PI_CODING_AGENT_DIR", .value = root }, .{ .key = "TMPDIR", .value = root }, .{ .key = "GOOGLE_APPLICATION_CREDENTIALS", .value = adc_path } } };
    var http: ProviderHttp = .{ .scenario = .adc };
    const ctx: plugin.Ctx = .{ .alloc = alloc, .env = env.env(), .http = &http.http };
    const result = try pdf_mod.extract(&ctx, alloc, "https://example.invalid/paper.pdf", fixture);
    try std.testing.expect(result == .ok);
    try std.testing.expectEqual(@as(usize, 2), http.calls);
    const audit = try std.fmt.allocPrint(alloc, "{f}", .{std.json.fmt(.{ .url = http.url, .authorization = http.auth, .goog_key = http.goog, .token_body = http.token_body, .pdf_matches = http.pdf_matches }, .{})});
    try oh.snap(@src(),
        \\[]u8
        \\  "{"url":"https://aiplatform.googleapis.com/v1/projects/public-project/locations/us-central1/publishers/google/models/gemini-3.6-flash:generateContent","authorization":"Bearer public-adc-token","goog_key":"","token_body":"client_id=public-client&client_secret=public-secret&refresh_token=public-refresh&grant_type=refresh_token","pdf_matches":true}"
    ).expectEqual(audit);
}

test "P23-PDF ADC credential rejection stops the provider fallback" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try iog.realpathAlloc(alloc, tmp.dir, ".");
    const adc_path = try std.fs.path.join(alloc, &.{ root, "public-adc.json" });
    try iog.writeFile(tmp.dir, "web-search.json", "{\"geminiAuth\":\"adc\",\"geminiProject\":\"public-project\",\"geminiLocation\":\"us-central1\"}");
    try iog.writeFile(tmp.dir, "public-adc.json", "{\"client_id\":\"public-rejected-client\",\"client_secret\":\"public-secret\",\"refresh_token\":\"public-rejected-refresh\"}");
    var env: plugin.WindowsEnv = .{ .entries = &.{ .{ .key = "PI_CODING_AGENT_DIR", .value = root }, .{ .key = "TMPDIR", .value = root }, .{ .key = "GOOGLE_APPLICATION_CREDENTIALS", .value = adc_path } } };
    var http: ProviderHttp = .{ .scenario = .adc_rejected };
    const ctx: plugin.Ctx = .{ .alloc = alloc, .env = env.env(), .http = &http.http };
    const result = try pdf_mod.extract(&ctx, alloc, "https://example.invalid/paper.pdf", fixture);
    try std.testing.expectEqualStrings("Gemini ADC credential resolution failed: OAuth token exchange rejected the credentials", result.failed);
    try std.testing.expectEqual(@as(usize, 1), http.calls);
}

test "P23-PDF title comparison preserves accents and removes Unicode punctuation and symbols" {
    const unicode = @import("web_access_pdf_unicode.zig");
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const values = [_][]const u8{
        try unicode.normalize(alloc, "ＣＡＦÉ — *Research* 🛰️"),
        try unicode.normalize(alloc, "café research\u{fe0f}"),
        try unicode.normalize(alloc, "cafe research"),
        try unicode.normalize(alloc, "ΟΣ: Σ"),
        try unicode.normalize(alloc, "\u{10400}—\u{1d400}"),
    };
    try oh.snap(@src(),
        \\[5][]const u8
        \\  [0]: []const u8
        \\    "caféresearch️"
        \\  [1]: []const u8
        \\    "caféresearch️"
        \\  [2]: []const u8
        \\    "caferesearch"
        \\  [3]: []const u8
        \\    "οςσ"
        \\  [4]: []const u8
        \\    "𐐨a"
    ).expectEqual(values);
}

test "P23-PDF service account JWT matches the independent OpenSSL signature" {
    const adc = @import("web_access_pdf_adc.zig");
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    // A generated public test key with no real account. The oracle is produced
    // independently by OpenSSL, not by reimplementing the production signer.
    const actual = try adc.jwt(arena.allocator(), "public-fixture@example.invalid", @embedFile("web_access_pdf_public_rsa_fixture.pem"), 1700000000);
    try std.testing.expectEqualStrings(@embedFile("web_access_pdf_public_rsa_fixture.jwt"), actual);
}

test "P23-PDF service account ADC exchanges a JWT before authenticated Vertex extraction" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try iog.realpathAlloc(alloc, tmp.dir, ".");
    const adc_path = try std.fs.path.join(alloc, &.{ root, "public-service-adc.json" });
    try iog.writeFile(tmp.dir, "web-search.json", "{\"geminiAuth\":\"adc\",\"geminiProject\":\"public-project\",\"geminiLocation\":\"us-central1\",\"pdf\":{\"provider\":\"gemini\"}}");
    const adc_json = try std.fmt.allocPrint(alloc, "{f}", .{std.json.fmt(.{ .type = "service_account", .client_email = "public-fixture@example.invalid", .private_key = @embedFile("web_access_pdf_public_rsa_fixture.pem") }, .{})});
    try iog.writeFile(tmp.dir, "public-service-adc.json", adc_json);
    var env: plugin.WindowsEnv = .{ .entries = &.{ .{ .key = "PI_CODING_AGENT_DIR", .value = root }, .{ .key = "TMPDIR", .value = root }, .{ .key = "GOOGLE_APPLICATION_CREDENTIALS", .value = adc_path } } };
    var http: ProviderHttp = .{ .scenario = .adc };
    const ctx: plugin.Ctx = .{ .alloc = alloc, .env = env.env(), .http = &http.http };
    const result = try pdf_mod.extract(&ctx, alloc, "https://example.invalid/paper.pdf", fixture);
    try std.testing.expect(result == .ok);
    try std.testing.expectEqual(@as(usize, 2), http.calls);
    try std.testing.expect(std.mem.startsWith(u8, http.token_body, "grant_type=urn%3Aietf%3Aparams%3Aoauth%3Agrant-type%3Ajwt-bearer&assertion=ey"));
    try std.testing.expectEqualStrings("Bearer public-adc-token", http.auth);
    try std.testing.expectEqualStrings("", http.goog);
    try std.testing.expect(http.pdf_matches);
}

test "P23-NEL ECMAScript whitespace excludes NEL and retains BOM and other spaces" {
    const unicode = @import("web_access_unicode.zig");
    try std.testing.expectEqual(false, unicode.isJsSpace(0x85));
    try std.testing.expectEqual(true, unicode.isJsSpace(0xfeff));
    try std.testing.expectEqual(true, unicode.isJsSpace(0xa0));
    try std.testing.expectEqual(true, unicode.isJsSpace(0x1680));
}

test "P23-FONT standard and MacRoman byte maps match PDFjs encoding data" {
    const syntax = @import("web_access_pdf_parse.zig");
    const fonts = @import("web_access_pdf_font.zig");
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var p: syntax.Parser = .{ .alloc = alloc, .data = "<< /Subtype /Type1 /Encoding /MacRomanEncoding >>" };
    var mac = try fonts.Decoder.init(alloc, try p.value(0), null);
    var mac_text: std.ArrayList(u8) = .empty;
    try mac.append(&mac_text, "\xa0\xae\xd0");
    try std.testing.expectEqualStrings("†Æ–", mac_text.items);
    var q: syntax.Parser = .{ .alloc = alloc, .data = "<< /Subtype /Type1 /Encoding /StandardEncoding >>" };
    var standard = try fonts.Decoder.init(alloc, try q.value(0), null);
    var standard_text: std.ArrayList(u8) = .empty;
    try standard.append(&standard_text, "'`\xa1\xae");
    try std.testing.expectEqualStrings("’‘¡ﬁ", standard_text.items);
}

test "P23-FONT Differences resolves Adobe names and source Unicode glyph heuristics" {
    const syntax = @import("web_access_pdf_parse.zig");
    const fonts = @import("web_access_pdf_font.zig");
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var p: syntax.Parser = .{ .alloc = alloc, .data = "<< /Subtype /Type1 /Encoding << /BaseEncoding /StandardEncoding /Differences [65 /Adieresis /u1F680 /uni03A903C0] >> >>" };
    var decoder = try fonts.Decoder.init(alloc, try p.value(0), null);
    var text: std.ArrayList(u8) = .empty;
    try decoder.append(&text, "ABC");
    // PDFjs getUnicodeForGlyph accepts uniXXXX only, not a concatenation of
    // UTF-16 units. An unmapped simple-font glyph falls back to its charcode.
    try std.testing.expectEqualStrings("Ä🚀C", text.items);
}

fn expectCMap(bytes: []const u8, text: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try reader.extract(arena.allocator(), bytes, 100);
    try std.testing.expect(result == .document);
    try std.testing.expectEqualStrings("CMap research", result.document.title.?);
    try std.testing.expectEqualStrings("Public CMap fixture", result.document.author.?);
    try std.testing.expectEqual(@as(usize, 2), result.document.num_pages);
    try std.testing.expectEqual(@as(usize, 2), result.document.pages.len);
    try std.testing.expectEqualStrings(text, result.document.pages[0].text);
    try std.testing.expectEqualStrings("Second page", result.document.pages[1].text);
}

test "P23-CMAP Identity encoding controls width while ToUnicode uses numeric codes" {
    try expectCMap(@embedFile("web_access_pdf_cmap_identity_fixture.pdf"), "AB");
}

test "P23-CMAP simple fonts read one byte regardless of ToUnicode insertion order" {
    try expectCMap(@embedFile("web_access_pdf_cmap_simple_fixture.pdf"), "AB");
}

test "P23-CMAP custom Encoding codespaces determine mixed byte lengths" {
    try expectCMap(@embedFile("web_access_pdf_cmap_custom_fixture.pdf"), "AΩB");
}

test "P23-CMAP odd ToUnicode targets pad leading zero and CID mappings are Unicode" {
    try expectCMap(@embedFile("web_access_pdf_cmap_odd_cid_fixture.pdf"), "©A");
}

test "P23-CMAP partial simple ToUnicode retains the encoding fallback" {
    try expectCMap(@embedFile("web_access_pdf_cmap_partial_fixture.pdf"), "ΩB");
}

test "P23-CMAP empty ToUnicode permits the simple font encoding fallback" {
    try expectCMap(@embedFile("web_access_pdf_cmap_empty_fixture.pdf"), "AB");
}

test "P23-CMAP glyph heuristics reject concatenated uni and lower-case hex" {
    const syntax = @import("web_access_pdf_parse.zig");
    const fonts = @import("web_access_pdf_font.zig");
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var p: syntax.Parser = .{ .alloc = alloc, .data = "<< /Subtype /Type1 /BaseFont /Helvetica /Encoding << /BaseEncoding /WinAnsiEncoding /Differences [65 /Adieresis /u1F680 /uni03A903C0 /u1f680] >> >>" };
    var decoder = try fonts.Decoder.init(alloc, try p.value(0), null);
    var text: std.ArrayList(u8) = .empty;
    try decoder.append(&text, "ABCD");
    try std.testing.expectEqualStrings("Ä🚀CD", text.items);
}

test "P23-CMAP simple glyph recovery includes source ligature and numeric heuristics" {
    const syntax = @import("web_access_pdf_parse.zig");
    const fonts = @import("web_access_pdf_font.zig");
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var p: syntax.Parser = .{ .alloc = alloc, .data = "<< /Subtype /Type1 /BaseFont /Helvetica /Encoding << /BaseEncoding /WinAnsiEncoding /Differences [65 /f_h /f_t /T_h /G41 /g0041 /C70] >> >>" };
    var decoder = try fonts.Decoder.init(alloc, try p.value(0), null);
    var text: std.ArrayList(u8) = .empty;
    try decoder.append(&text, "ABCDEF");
    try std.testing.expectEqualStrings("fhftThAAF", text.items);
}

test "P23-CMAP overlapping codespaces use the first valid width and missing bytes are zero" {
    const cmap = @import("web_access_pdf_cmap.zig");
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const map = try cmap.Map.parse(arena.allocator(), "2 begincodespacerange <0000> <ffff> <00> <7f> endcodespacerange", false);
    const short = map.read("AB");
    try std.testing.expectEqual(@as(u32, 'A'), short.value);
    try std.testing.expectEqual(@as(usize, 1), short.len);
    const trailing = map.read("\x81");
    try std.testing.expectEqual(@as(u32, 0x8100), trailing.value);
    try std.testing.expectEqual(@as(usize, 2), trailing.len);
}

test "P23-CMAP range increments follow source UTF16 units and CID ranges use codepoints" {
    const syntax = @import("web_access_pdf_parse.zig");
    const fonts = @import("web_access_pdf_font.zig");
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var p: syntax.Parser = .{ .alloc = alloc, .data = "<< /Subtype /Type1 /Encoding /WinAnsiEncoding >>" };
    const font = try p.value(0);
    const cases = [_]struct { map: []const u8, bytes: []const u8, expected: []const u8 }{
        .{ .map = "1 beginbfrange <41> <42> <ffff> endbfrange", .bytes = "AB", .expected = "\u{ffff}\u{10000}" },
        .{ .map = "1 beginbfrange <41> <42> 937 endbfrange", .bytes = "AB", .expected = "Ω\x00" },
        .{ .map = "1 begincidrange <41> <43> 128640 endcidrange", .bytes = "ABC", .expected = "🚀🚁🚂" },
        .{ .map = "999 beginbfchar <41> <0041> endbfchar", .bytes = "A", .expected = "A" },
    };
    for (cases) |case| {
        var decoder = try fonts.Decoder.init(alloc, font, case.map);
        var text: std.ArrayList(u8) = .empty;
        try decoder.append(&text, case.bytes);
        try std.testing.expectEqualStrings(case.expected, text.items);
    }
}

fn cmapAllocations(alloc: std.mem.Allocator) !void {
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const result = try reader.extract(arena.allocator(), @embedFile("web_access_pdf_cmap_custom_fixture.pdf"), 100);
    try std.testing.expect(result == .document);
    try std.testing.expectEqualStrings("AΩB", result.document.pages[0].text);
}

test "P23-CMAP native mapping traversal preserves allocation failures" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, cmapAllocations, .{});
}

test "P23-CMAP expanded mapping work has an explicit native resource bound" {
    const cmap = @import("web_access_pdf_cmap.zig");
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectError(error.PdfLimit, cmap.Map.parse(arena.allocator(), "1 beginbfrange <00000000> <000186a0> <0041> endbfrange", true));
}

test "P23-FRAG adjacent text operations preserve one word in compressed PDF content" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try reader.read(arena.allocator(), @embedFile("web_access_pdf_fragmented_fixture.pdf"));
    try std.testing.expect(result == .pages);
    try std.testing.expectEqualStrings("Last line", result.pages[1].text);
}

test "P23-PDF Datalab upload failure redacts key and cleanup has its own deadline" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var http: ProviderHttp = .{ .scenario = .datalab_put_error };
    const ctx: plugin.Ctx = .{ .alloc = arena.allocator(), .http = &http.http };
    const result = try datalab.convert(&ctx, arena.allocator(), .{ .datalab_key = "public-datalab-key", .timeout_ms = 2000 }, fixture, "paper");
    const audit = try std.fmt.allocPrint(arena.allocator(), "{f}", .{std.json.fmt(.{ .failure = result.failed, .upload_bounded = http.upload_timeout != null and http.upload_timeout.? <= 2000, .cleanup_timeout_ms = http.cleanup_timeout }, .{})});
    try oh.snap(@src(),
        \\[]u8
        \\  "{"failure":"Datalab PDF upload failed: transport refused [redacted]","upload_bounded":true,"cleanup_timeout_ms":5000}"
    ).expectEqual(audit);
}

const CleanupHttp = struct {
    const HttpBind = plugin.Http.Bind(CleanupHttp, fetch);
    const CancelBind = tools.CancelSrc.Bind(CleanupHttp, canceled);
    http: plugin.Http = .{ .vt = &HttpBind.vt },
    cancel_src: tools.CancelSrc = .{ .vt = &CancelBind.vt },
    abort_on_put: bool,
    aborted: bool = false,
    deleted: bool = false,
    independent: bool = false,
    deadline: ?u64 = null,

    fn canceled(self: *CleanupHttp) bool {
        return self.aborted;
    }
    fn fetch(self: *CleanupHttp, alloc: std.mem.Allocator, req: plugin.Http.Request, cancel: ?*tools.CancelSrc) AllocatorError!plugin.Http.Reply {
        switch (req.method) {
            .post => return ProviderHttp.response(alloc, 200, "{\"file_id\":\"public/file\",\"upload_url\":\"https://storage.invalid/public\"}"),
            .put => {
                self.aborted = self.abort_on_put;
                return ProviderHttp.response(alloc, 200, "");
            },
            .get => return ProviderHttp.response(alloc, 200, "invalid public JSON"),
            .delete => {
                self.deleted = std.mem.endsWith(u8, req.url, "/files/public%2Ffile");
                self.independent = cancel == null;
                self.deadline = req.timeout_ms;
                return .{ .failed = .{ .phase = .fetch, .message = try alloc.dupe(u8, "cleanup refused public-datalab-key") } };
            },
            // `Http.Method` gained `head` (HTTP-FINAL); the Datalab cleanup
            // never issues one.
            .head => return ProviderHttp.response(alloc, 500, "unexpected HEAD"),
        }
    }
};

test "P23-PDF Datalab cleanup runs after parse failure and cancellation without masking them" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    for ([_]bool{ false, true }) |abort_on_put| {
        var http: CleanupHttp = .{ .abort_on_put = abort_on_put };
        const ctx: plugin.Ctx = .{ .alloc = alloc, .http = &http.http, .cancel = &http.cancel_src };
        const result = try datalab.convert(&ctx, alloc, .{ .datalab_key = "public-datalab-key" }, fixture, "paper");
        try std.testing.expectEqualStrings(if (abort_on_put) "Aborted" else "Datalab PDF conversion returned invalid JSON", result.failed);
        try std.testing.expect(http.deleted);
        try std.testing.expect(http.independent);
        try std.testing.expectEqual(@as(?u64, 5000), http.deadline);
        try std.testing.expect(std.mem.indexOf(u8, result.failed, "public-datalab-key") == null);
    }
}

// Break caught: a malformed compressed stream must not become an empty success.
test "P23-PDF corrupt compressed page fails instead of returning partial text" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const broken = try arena.allocator().dupe(u8, fixture);
    const at = std.mem.indexOf(u8, broken, "stream\n").? + "stream\n".len;
    broken[at] = 0;
    const result = try reader.read(arena.allocator(), broken);
    try std.testing.expect(result == .failed);
}

// Break caught: dropping Info metadata, counting only text-bearing pages, or
// truncating by streams changes both the saved artifact and the page answer.
test "P23-PDF metadata and page limit survive to the saved markdown" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try iog.realpathAlloc(alloc, tmp.dir, ".");
    try iog.writeFile(tmp.dir, "web-search.json", "{\"pdf\":{\"provider\":\"unpdf\",\"maxPages\":2}}");
    var env: plugin.WindowsEnv = .{ .entries = &.{
        .{ .key = "PI_CODING_AGENT_DIR", .value = root },
        .{ .key = "TMPDIR", .value = root },
    } };
    const ctx: plugin.Ctx = .{ .alloc = alloc, .env = env.env() };
    const result = try pdf_mod.extract(&ctx, alloc, "https://example.invalid/paper.pdf", fixture);
    try std.testing.expect(result == .ok);
    const json = try std.json.Stringify.valueAlloc(alloc, @import("web_access_unicode.zig").JsonString{ .wtf8 = result.ok.content }, .{});
    try oh.snap(@src(),
        \\[]u8
        \\  ""# Research café\n\n> Source: https://example.invalid/paper.pdf\n> Pages: 3 (extracted first 2)\n> Author: Fixture Author\n\n---\n\n\u0000First € café\u0000continues\n\n---\n\n*[Truncated: Only first 2 of 3 pages extracted]*""
    ).expectEqual(json);
    const file = try iog.openFile(tmp.dir, "pi-web-pdf/research-caf.md", .{});
    defer iog.close(file);
    const saved = try iog.readFileAllocHandle(alloc, file, 1 << 20);
    try std.testing.expectEqualStrings(result.ok.content, saved);
}

const GateHttp = struct {
    const Bind = plugin.Http.Bind(GateHttp, fetch);
    http: plugin.Http = .{ .vt = &Bind.vt },
    mime: []const u8 = "application/pdf",
    status: u16 = 200,
    reason: []const u8 = "OK",
    declared: ?u64 = null,
    body_state: @FieldType(plugin.Http.Response, "body_state") = .complete,
    body: []const u8 = fixture,
    body_reads: usize = 0,
    requested_max: usize = 0,
    selected_limit: usize = 0,

    fn fetch(self: *GateHttp, alloc: std.mem.Allocator, req: plugin.Http.Request, _: ?*tools.CancelSrc) AllocatorError!plugin.Http.Reply {
        self.requested_max = req.max_body;
        const action = if (req.head_policy) |policy| policy.check(policy.context, .{ .status = self.status, .status_text = self.reason, .content_type = self.mime, .content_length = self.declared }) else .read;
        const head: plugin.Http.Head = .{ .status = self.status, .status_text = self.reason, .content_type = self.mime, .content_length = self.declared };
        self.selected_limit = if (req.head_policy) |policy| if (policy.body_limit) |limit| @min(req.max_body, limit(policy.context, head)) else req.max_body else req.max_body;
        if (action == .read) self.body_reads += 1;
        const status_text = try alloc.dupe(u8, self.reason);
        errdefer alloc.free(status_text);
        const content_type = try alloc.dupe(u8, self.mime);
        errdefer alloc.free(content_type);
        const body = try alloc.dupe(u8, if (action == .skip) "" else self.body[0..@min(self.body.len, self.selected_limit)]);
        return .{ .response = .{
            .final_url = null,
            .status = self.status,
            .status_text = status_text,
            .content_type = content_type,
            .content_length = self.declared,
            .body = body,
            .body_state = if (action == .skip) .skipped else if (self.body.len > self.selected_limit) .truncated else self.body_state,
        } };
    }
};
const AllocatorError = std.mem.Allocator.Error;

test "P23-FETCH PDF answer returns full markdown with the PDF result contract" {
    const fetch_mod = @import("web_access_fetch.zig");
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try iog.realpathAlloc(alloc, tmp.dir, ".");
    try iog.writeFile(tmp.dir, "web-search.json", "{\"pdf\":{\"provider\":\"unpdf\"}}");
    var env: plugin.WindowsEnv = .{ .entries = &.{ .{ .key = "PI_CODING_AGENT_DIR", .value = root }, .{ .key = "TMPDIR", .value = root } } };
    var http: GateHttp = .{ .status = 206 };
    const ctx: plugin.Ctx = .{ .alloc = alloc, .http = &http.http, .env = env.env() };
    const result = try fetch_mod.extract(&ctx, alloc, "https://example.invalid/paper.pdf", .{ .mode = .answer });
    try std.testing.expect(result.@"error" == null);
    try std.testing.expectEqual(@as(u16, 0), result.status);
    try std.testing.expectEqual(@as(usize, 0), result.mime.len);
    try std.testing.expect(std.mem.indexOf(u8, result.content, "# Research café") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.content, "<!-- Page 3 -->") != null);
}

test "P23-FETCH rejects declared PDF oversize and disabled PDF before reading a body" {
    const fetch_mod = @import("web_access_fetch.zig");
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try iog.realpathAlloc(alloc, tmp.dir, ".");
    var env: plugin.WindowsEnv = .{ .entries = &.{ .{ .key = "PI_CODING_AGENT_DIR", .value = root }, .{ .key = "TMPDIR", .value = root } } };
    var http: GateHttp = .{ .declared = 1024 * 1024 + 1 };
    const ctx: plugin.Ctx = .{ .alloc = alloc, .http = &http.http, .env = env.env() };
    try iog.writeFile(tmp.dir, "web-search.json", "{\"pdf\":{\"provider\":\"unpdf\",\"maxSizeMB\":1}}");
    const too_large = try fetch_mod.extract(&ctx, alloc, "https://example.invalid/file", .{ .mode = .readable });
    try std.testing.expect(too_large.@"error" != null);
    try std.testing.expectEqual(@as(usize, 0), http.body_reads);
    try iog.writeFile(tmp.dir, "web-search.json", "{\"pdf\":{\"enabled\":false}}");
    http.declared = null;
    const disabled = try fetch_mod.extract(&ctx, alloc, "https://example.invalid/file", .{ .mode = .readable });
    try std.testing.expect(disabled.@"error" != null);
    try std.testing.expectEqual(@as(usize, 0), http.body_reads);
}

test "P23-FETCH raw permits non-success textual HTTP but refuses binary PDF" {
    const fetch_mod = @import("web_access_fetch.zig");
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try iog.realpathAlloc(alloc, tmp.dir, ".");
    var env: plugin.WindowsEnv = .{ .entries = &.{.{ .key = "PI_CODING_AGENT_DIR", .value = root }} };
    var http: GateHttp = .{ .status = 404, .reason = "Not Found", .mime = "text/plain", .body = "public fixture body\n" };
    const ctx: plugin.Ctx = .{ .alloc = alloc, .http = &http.http, .env = env.env() };
    const raw = try fetch_mod.extract(&ctx, alloc, "https://example.invalid/missing", .{ .mode = .raw });
    try std.testing.expect(raw.@"error" == null);
    try std.testing.expectEqualStrings("public fixture body\n", raw.content);
    try std.testing.expectEqual(@as(u16, 404), raw.status);
    http.status = 200;
    http.mime = "application/pdf";
    http.body = fixture;
    const binary = try fetch_mod.extract(&ctx, alloc, "https://example.invalid/paper.pdf", .{ .mode = .raw });
    try std.testing.expect(binary.@"error" != null);
    try std.testing.expectEqual(@as(usize, 0), binary.content.len);
}

test "P23-FETCH truncated PDF and reason phrase are explicit failures" {
    const fetch_mod = @import("web_access_fetch.zig");
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try iog.realpathAlloc(alloc, tmp.dir, ".");
    var env: plugin.WindowsEnv = .{ .entries = &.{.{ .key = "PI_CODING_AGENT_DIR", .value = root }} };
    var http: GateHttp = .{ .body_state = .truncated };
    const ctx: plugin.Ctx = .{ .alloc = alloc, .http = &http.http, .env = env.env() };
    const truncated = try fetch_mod.extract(&ctx, alloc, "https://example.invalid/paper.pdf", .{ .mode = .readable });
    try std.testing.expect(truncated.@"error" != null);
    http.status = 503;
    http.reason = "Service Unavailable";
    http.mime = "text/plain";
    http.body_state = .complete;
    const failed = try fetch_mod.extract(&ctx, alloc, "https://example.invalid/service", .{ .mode = .readable });
    try std.testing.expectEqualStrings("HTTP 503: Service Unavailable", failed.@"error".?);
}

test "P23-FETCH extensionless PDF selects configured cap and chunked HTML selects five MiB" {
    const fetch_mod = @import("web_access_fetch.zig");
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try iog.realpathAlloc(alloc, tmp.dir, ".");
    try iog.writeFile(tmp.dir, "web-search.json", "{\"pdf\":{\"provider\":\"unpdf\",\"maxSizeMB\":6}}");
    var env: plugin.WindowsEnv = .{ .entries = &.{ .{ .key = "PI_CODING_AGENT_DIR", .value = root }, .{ .key = "TMPDIR", .value = root } } };
    var http: GateHttp = .{};
    const ctx: plugin.Ctx = .{ .alloc = alloc, .env = env.env(), .http = &http.http };
    const result = try fetch_mod.extract(&ctx, alloc, "https://example.invalid/extensionless", .{ .mode = .answer });
    try std.testing.expect(result.@"error" == null);
    try std.testing.expectEqual(@as(usize, 6 * 1024 * 1024), http.selected_limit);
    const large = try alloc.alloc(u8, 5 * 1024 * 1024 + 17);
    @memset(large, 'x');
    http.mime = "text/html";
    http.body = large;
    const oversized_html = try fetch_mod.extract(&ctx, alloc, "https://example.invalid/extensionless", .{ .mode = .readable });
    try std.testing.expectEqualStrings("Response too large (5MB)", oversized_html.@"error".?);
    try std.testing.expectEqual(@as(usize, 5 * 1024 * 1024), http.selected_limit);
}

// Break caught: physical object scans and ObjStm contains() precedence retain
// obsolete page dictionaries and Info metadata after an incremental update.
// The three real PDFs exercise both storage-direction changes and an unindexed
// later object. pdf-extract.ts delegates these revisions to PDFjs via unpdf.
fn expectCurrentRevision(bytes: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const result = try reader.extract(alloc, bytes, 100);
    try std.testing.expect(result == .document);
    const doc = result.document;
    try std.testing.expectEqual(@as(usize, 1), doc.num_pages);
    try std.testing.expectEqual(@as(usize, 1), doc.pages.len);
    const summary = try std.fmt.allocPrint(alloc, "{s} | {s} | {s}", .{ doc.title orelse "", doc.author orelse "", doc.pages[0].text });
    try oh.snap(@src(),
        \\[]u8
        \\  "Current revision | Current public author | CURRENT UPDATED PDF TEXT"
    ).expectEqual(summary);
}

test "P23-XREF incremental compressed objects replace older plain page and metadata" {
    try expectCurrentRevision(@embedFile("web_access_pdf_incremental_compressed_fixture.pdf"));
}

test "P23-XREF incremental plain objects replace older compressed page and metadata" {
    try expectCurrentRevision(@embedFile("web_access_pdf_incremental_plain_fixture.pdf"));
}

test "P23-XREF authoritative entry excludes a later unindexed physical object" {
    try expectCurrentRevision(@embedFile("web_access_pdf_xref_selected_fixture.pdf"));
}

fn xrefAllocationCase(alloc: std.mem.Allocator) !void {
    for ([_][]const u8{
        @embedFile("web_access_pdf_incremental_compressed_fixture.pdf"),
        @embedFile("web_access_pdf_saved_font_fixture.pdf"),
    }) |bytes| {
        var arena = std.heap.ArenaAllocator.init(alloc);
        defer arena.deinit();
        const result = try reader.extract(arena.allocator(), bytes, 100);
        try std.testing.expect(result == .document);
    }
}

test "P23-XREF revision and saved font loading release their arena on allocation failure" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, xrefAllocationCase, .{});
}

// PDFjs StateManager.save/restore preserves font selection. The three Flate
// Contents streams put nested q/Q boundaries between different font mappings.
test "P23-PDF nested saved font state survives content stream boundaries" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try reader.read(arena.allocator(), @embedFile("web_access_pdf_saved_font_fixture.pdf"));
    try std.testing.expect(result == .pages);
    try oh.snap(@src(),
        \\[]const core.tools.plugins.web_access_pdf_text.Page
        \\  [0]: core.tools.plugins.web_access_pdf_text.Page
        \\    .num: usize = 1
        \\    .text: []const u8
        \\      "A B C B A"
    ).expectEqual(result.pages);
}

// pdf-extract.ts:256-307 skips every empty page's text and still writes the
// metadata result. Scans and graphic-only PDFs must retain that source behavior.
test "P23-PDF an all empty document retains the source metadata only result" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try iog.realpathAlloc(alloc, tmp.dir, ".");
    try iog.writeFile(tmp.dir, "web-search.json", "{\"pdf\":{\"provider\":\"unpdf\"}}");
    var env: plugin.WindowsEnv = .{ .entries = &.{
        .{ .key = "PI_CODING_AGENT_DIR", .value = root },
        .{ .key = "TMPDIR", .value = root },
    } };
    const ctx: plugin.Ctx = .{ .alloc = alloc, .env = env.env() };
    const result = try pdf_mod.extract(&ctx, alloc, "https://example.invalid/scanned.pdf", @embedFile("web_access_pdf_empty_fixture.pdf"));
    try std.testing.expect(result == .ok);
    try oh.snap(@src(),
        \\[]const u8
        \\  "# Scanned public
        \\
        \\> Source: https://example.invalid/scanned.pdf
        \\> Pages: 1
        \\> Author: Public fixture
        \\
        \\---
        \\"
    ).expectEqual(result.ok.content);
}

// PDFjs recovery is not normal incremental-update selection: indexObjects puts
// physical objects first, then fills empty slots from xref streams (527-624).
test "P23-PDF-REPAIR wrong content offset fails without page-index recovery" {
    try expectInvalidContent(@embedFile("web_access_pdf_repair_offset_fixture.pdf"));
}
test "P23-PDF-REPAIR wrong content generation fails without page-index recovery" {
    try expectInvalidContent(@embedFile("web_access_pdf_repair_generation_fixture.pdf"));
}
test "P23-PDF-REPAIR slightly bad startxref prefers physical objects" {
    try expectRecoveredRevision(@embedFile("web_access_pdf_repair_start_fixture.pdf"), false);
}
test "P23-PDF-REPAIR wrong compressed member index recovers by actual member id" {
    try expectCurrentRevision(@embedFile("web_access_pdf_repair_index_fixture.pdf"));
}
test "P23-PDF-REPAIR missing compressed owner does not invent another owner" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try reader.extract(arena.allocator(), @embedFile("web_access_pdf_repair_owner_fixture.pdf"), 100);
    try std.testing.expect(result == .failed);
    try std.testing.expectEqualStrings("Invalid PDF structure.", result.failed);
}
test "P23-PDF-REPAIR decoded malformed xref prefers physical objects" {
    try expectRecoveredRevision(@embedFile("web_access_pdf_repair_width_fixture.pdf"), false);
}
// Dict.get dereferences this missing Prev reference before readXRef branches on
// its value. The numeric-reference fallback comment does not bypass Dict.get.
test "P23-PDF-REPAIR missing Prev reference leads to physical recovery" {
    try expectRecoveredRevision(@embedFile("web_access_pdf_prev_reference_fixture.pdf"), false);
}
test "P23-PDF-REPAIR normal xref uses the selected trailer encryption field" {
    // xref.js parse reads Encrypt from readXRef's returned topDict, not Prev.
    try expectCurrentRevision(@embedFile("web_access_pdf_older_encryption_fixture.pdf"));
}
test "P23-PDF-REPAIR nested Forms inherit and restore the caller font" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try reader.read(arena.allocator(), @embedFile("web_access_pdf_inherited_form_fixture.pdf"));
    try std.testing.expect(result == .pages);
    try oh.snap(@src(),
        \\[]const core.tools.plugins.web_access_pdf_text.Page
        \\  [0]: core.tools.plugins.web_access_pdf_text.Page
        \\    .num: usize = 1
        \\    .text: []const u8
        \\      "B B C B B B"
    ).expectEqual(result.pages);
}
fn repairAllocationCase(alloc: std.mem.Allocator) !void {
    for ([_][]const u8{
        @embedFile("web_access_pdf_repair_start_fixture.pdf"),
        @embedFile("web_access_pdf_repair_width_fixture.pdf"),
        @embedFile("web_access_pdf_recovery_page_offset_fixture.pdf"),
        @embedFile("web_access_pdf_inherited_form_fixture.pdf"),
        @embedFile("web_access_pdf_recovery_first_id_fixture.pdf"),
        @embedFile("web_access_pdf_recovery_generation_fallback_fixture.pdf"),
        @embedFile("web_access_pdf_recovery_root_dictionary_fixture.pdf"),
        @embedFile("web_access_pdf_recovery_stream_order_fixture.pdf"),
    }) |bytes| {
        var arena = std.heap.ArenaAllocator.init(alloc);
        defer arena.deinit();
        try std.testing.expect((try reader.extract(arena.allocator(), bytes, 100)) == .document);
    }
}
test "P23-PDF-REPAIR fallback and Form state propagate allocation failures" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, repairAllocationCase, .{});
}

test "P23-PDF-REPAIR missing startxref prefers physical objects" {
    try expectRecoveredRevision(@embedFile("web_access_pdf_missing_xref_fixture.pdf"), false);
}
test "P23-PDF-REPAIR genuine page generation does not repair invalid content" {
    try expectInvalidContent(@embedFile("web_access_pdf_selected_generation_fixture.pdf"));
}
test "P23-PDF-REPAIR a current free entry never resurrects older live content" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try reader.extract(arena.allocator(), @embedFile("web_access_pdf_free_entry_fixture.pdf"), 100);
    try std.testing.expect(result == .failed);
    try std.testing.expectEqualStrings("Invalid PDF structure.", result.failed);
}

fn expectRecoveredRevision(bytes: []const u8, current_metadata: bool) !void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const result = try reader.extract(alloc, bytes, 100);
    try std.testing.expect(result == .document);
    const doc = result.document;
    try std.testing.expectEqual(@as(usize, 1), doc.num_pages);
    try std.testing.expectEqual(@as(usize, 1), doc.pages.len);
    const summary = try std.fmt.allocPrint(alloc, "{s} | {s} | {s}", .{ doc.title orelse "", doc.author orelse "", doc.pages[0].text });
    if (current_metadata) {
        try oh.snap(@src(),
            \\[]u8
            \\  "Current revision | Current public author | OLD STALE PDF TEXT"
        ).expectEqual(summary);
    } else {
        try oh.snap(@src(),
            \\[]u8
            \\  "Old revision | Old public author | OLD STALE PDF TEXT"
        ).expectEqual(summary);
    }
}

test "P23-PDF-REPAIR recovery replaces a same generation physical object" {
    try expectCurrentRevision(@embedFile("web_access_pdf_recovery_same_generation_fixture.pdf"));
}
test "P23-PDF-REPAIR recovery keeps the first physical generation" {
    try expectRecoveredRevision(@embedFile("web_access_pdf_recovery_other_generation_fixture.pdf"), false);
}
test "P23-PDF-REPAIR recovery fills compressed slots in physical stream order" {
    try expectRecoveredRevision(@embedFile("web_access_pdf_recovery_stream_order_fixture.pdf"), false);
}
test "P23-PDF-REPAIR recovery prefers the first valid ID trailer" {
    try expectRecoveredRevision(@embedFile("web_access_pdf_recovery_first_id_fixture.pdf"), false);
}
test "P23-PDF-REPAIR recovery chooses last valid trailer without an ID" {
    try expectRecoveredRevision(@embedFile("web_access_pdf_recovery_last_valid_fixture.pdf"), true);
}
test "P23-PDF-REPAIR recovery validates page count before ID preference" {
    try expectRecoveredRevision(@embedFile("web_access_pdf_recovery_count_fixture.pdf"), true);
}
test "P23-PDF-REPAIR recovery retries trailer validation with generation fallback" {
    try expectRecoveredRevision(@embedFile("web_access_pdf_recovery_generation_fallback_fixture.pdf"), false);
}
test "P23-PDF-REPAIR recovery without trailers chooses first numeric Root dictionary" {
    try expectRecoveredRevision(@embedFile("web_access_pdf_recovery_root_dictionary_fixture.pdf"), false);
}
test "P23-PDF-REPAIR a bad older xref does not discard a valid top dictionary" {
    try expectCurrentRevision(@embedFile("web_access_pdf_recovery_older_bad_fixture.pdf"));
}
test "P23-PDF-REPAIR a missing selected Root restarts full recovery" {
    try expectRecoveredRevision(@embedFile("web_access_pdf_recovery_missing_root_fixture.pdf"), false);
}
fn expectInvalidContent(bytes: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try reader.extract(arena.allocator(), bytes, 100);
    try std.testing.expect(result == .failed);
    try std.testing.expectEqualStrings("Invalid PDF structure.", result.failed);
}
test "P23-PDF-REPAIR wrong page offset starts physical recovery" {
    try expectCurrentRevision(@embedFile("web_access_pdf_recovery_page_offset_fixture.pdf"));
}
test "P23-PDF-REPAIR wrong page generation starts physical recovery" {
    try expectCurrentRevision(@embedFile("web_access_pdf_recovery_page_generation_fixture.pdf"));
}
test "P23-PDF-REPAIR genuine selected page generation remains valid" {
    try expectCurrentRevision(@embedFile("web_access_pdf_recovery_selected_generation_fixture.pdf"));
}
test "P23-PDF-REPAIR Prev dereferences an indirect integer offset" {
    try expectCurrentRevision(@embedFile("web_access_pdf_recovery_prev_indirect_fixture.pdf"));
}
test "P23-PDF-REPAIR Prev dereferences a compressed integer offset" {
    try expectCurrentRevision(@embedFile("web_access_pdf_recovery_prev_compressed_fixture.pdf"));
}
test "P23-PDF-REPAIR Prev reference fallback applies after dictionary dereference" {
    try expectCurrentRevision(@embedFile("web_access_pdf_recovery_prev_nested_fixture.pdf"));
}
test "P23-PDF-REPAIR Root rebuild retains selected compressed content" {
    try expectCurrentRevision(@embedFile("web_access_pdf_recovery_replay_stream_fixture.pdf"));
}

// These expectations are the actual unpdf@1.6.2 / PDFjs ada343803 results,
// including ErrorFont's empty glyph list with default (no cMapUrl) options.
fn fontFallbackSnapshot(alloc: std.mem.Allocator, bytes: []const u8) ![]u8 {
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    const result = try reader.extract(a, bytes, 100);
    try std.testing.expect(result == .document);
    const doc = result.document;
    try std.testing.expectEqual(@as(usize, 2), doc.num_pages);
    const WirePage = struct { num: usize, text: @import("web_access_unicode.zig").JsonString };
    const pages = try a.alloc(WirePage, doc.pages.len);
    for (pages, doc.pages) |*p, source| p.* = .{ .num = source.num, .text = .{ .wtf8 = source.text } };
    return std.json.Stringify.valueAlloc(alloc, .{ .title = doc.title, .author = doc.author, .pages = pages }, .{});
}

test "P23-PDF-FALLBACK empty Type1 glyph names use spaces while WinAnsi symbols remain" {
    const actual = try fontFallbackSnapshot(std.testing.allocator, @embedFile("web_access_pdf_font_controls_fixture.pdf"));
    defer std.testing.allocator.free(actual);
    try oh.snap(@src(),
        \\[]u8
        \\  "{"title":"Font fallback research","author":"Public font fixture","pages":[{"num":1,"text":"A B C•D"},{"num":2,"text":"Second page"}]}"
    ).expectEqual(actual);
}

test "P23-PDF-FALLBACK explicit notdef keeps unmapped NUL and existing WinAnsi Unicode" {
    const actual = try fontFallbackSnapshot(std.testing.allocator, @embedFile("web_access_pdf_font_notdef_fixture.pdf"));
    defer std.testing.allocator.free(actual);
    try oh.snap(@src(),
        \\[]u8
        \\  "{"title":"Font fallback research","author":"Public font fixture","pages":[{"num":1,"text":"\u0000A€"},{"num":2,"text":"Second page"}]}"
    ).expectEqual(actual);
}

test "P23-PDF-FALLBACK unavailable named Encoding uses ErrorFont and retains later pages" {
    const actual = try fontFallbackSnapshot(std.testing.allocator, @embedFile("web_access_pdf_font_named_encoding_fixture.pdf"));
    defer std.testing.allocator.free(actual);
    try oh.snap(@src(),
        \\[]u8
        \\  "{"title":"Font fallback research","author":"Public font fixture","pages":[{"num":2,"text":"Second page"}]}"
    ).expectEqual(actual);
}

test "P23-PDF-FALLBACK unavailable usecmap uses ErrorFont and retains metadata" {
    const actual = try fontFallbackSnapshot(std.testing.allocator, @embedFile("web_access_pdf_font_builtin_usecmap_fixture.pdf"));
    defer std.testing.allocator.free(actual);
    try oh.snap(@src(),
        \\[]u8
        \\  "{"title":"Font fallback research","author":"Public font fixture","pages":[{"num":2,"text":"Second page"}]}"
    ).expectEqual(actual);
}

test "P23-PDF-FALLBACK unavailable named ToUnicode uses ErrorFont" {
    const actual = try fontFallbackSnapshot(std.testing.allocator, @embedFile("web_access_pdf_font_named_tounicode_fixture.pdf"));
    defer std.testing.allocator.free(actual);
    try oh.snap(@src(),
        \\[]u8
        \\  "{"title":"Font fallback research","author":"Public font fixture","pages":[{"num":2,"text":"Second page"}]}"
    ).expectEqual(actual);
}

test "P23-PDF-FALLBACK Adobe collection without Unicode map uses default ErrorFont" {
    const actual = try fontFallbackSnapshot(std.testing.allocator, @embedFile("web_access_pdf_font_collection_fixture.pdf"));
    defer std.testing.allocator.free(actual);
    try oh.snap(@src(),
        \\[]u8
        \\  "{"title":"Font fallback research","author":"Public font fixture","pages":[{"num":2,"text":"Second page"}]}"
    ).expectEqual(actual);
}

test "P23-PDF-FALLBACK explicit Unicode map avoids a collection-map download" {
    const actual = try fontFallbackSnapshot(std.testing.allocator, @embedFile("web_access_pdf_font_explicit_japanese_fixture.pdf"));
    defer std.testing.allocator.free(actual);
    try oh.snap(@src(),
        \\[]u8
        \\  "{"title":"Font fallback research","author":"Public font fixture","pages":[{"num":1,"text":"あい"},{"num":2,"text":"Second page"}]}"
    ).expectEqual(actual);
}

test "P23-PDF-FALLBACK a custom non-Adobe collection uses Unicode identity by charcode" {
    const actual = try fontFallbackSnapshot(std.testing.allocator, @embedFile("web_access_pdf_font_custom_identity_fixture.pdf"));
    defer std.testing.allocator.free(actual);
    try oh.snap(@src(),
        \\[]u8
        \\  "{"title":"Font fallback research","author":"Public font fixture","pages":[{"num":1,"text":"AB"},{"num":2,"text":"Second page"}]}"
    ).expectEqual(actual);
}

test "P23-PDF-FALLBACK byte-string Unicode targets use the source surrogate arithmetic" {
    const actual = try fontFallbackSnapshot(std.testing.allocator, @embedFile("web_access_pdf_font_surrogates_fixture.pdf"));
    defer std.testing.allocator.free(actual);
    try oh.snap(@src(),
        \\[]u8
        \\  "{"title":"Font fallback research","author":"Public font fixture","pages":[{"num":1,"text":"𐀀𐀀𐀀A"},{"num":2,"text":"Second page"}]}"
    ).expectEqual(actual);
}

test "P23-PDF-FALLBACK numeric CID Unicode retains lone UTF16 through whitespace collapse" {
    const actual = try fontFallbackSnapshot(std.testing.allocator, @embedFile("web_access_pdf_font_lone_surrogates_fixture.pdf"));
    defer std.testing.allocator.free(actual);
    try oh.snap(@src(),
        \\[]u8
        \\  "{"title":"Font fallback research","author":"Public font fixture","pages":[{"num":1,"text":"\ud800A\udc00"},{"num":2,"text":"Second page"}]}"
    ).expectEqual(actual);
}

test "P23-PDF-FALLBACK saved UTF8 replaces lone UTF16 while character count uses JS units" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try iog.realpathAlloc(alloc, tmp.dir, ".");
    try iog.writeFile(tmp.dir, "web-search.json", "{\"pdf\":{\"provider\":\"unpdf\"}}");
    var env: plugin.WindowsEnv = .{ .entries = &.{
        .{ .key = "PI_CODING_AGENT_DIR", .value = root },
        .{ .key = "TMPDIR", .value = root },
    } };
    const ctx: plugin.Ctx = .{ .alloc = alloc, .env = env.env() };
    const result = try pdf_mod.extract(&ctx, alloc, "https://example.invalid/font.pdf", @embedFile("web_access_pdf_font_lone_surrogates_fixture.pdf"));
    try std.testing.expect(result == .ok);
    const marker = "Characters: ";
    const pos = std.mem.lastIndexOf(u8, result.ok.text, marker).? + marker.len;
    try std.testing.expectEqual(@as(usize, 149), try std.fmt.parseInt(usize, result.ok.text[pos..], 10));
    const file = try iog.openFile(tmp.dir, "pi-web-pdf/font-fallback-research.md", .{});
    defer iog.close(file);
    const saved = try iog.readFileAllocHandle(alloc, file, 1 << 20);
    try std.testing.expectEqual(@as(usize, 153), saved.len);
    try oh.snap(@src(),
        \\[]u8
        \\  "# Font fallback research
        \\
        \\> Source: https://example.invalid/font.pdf
        \\> Pages: 2
        \\> Author: Public font fixture
        \\
        \\---
        \\
        \\�A�
        \\
        \\<!-- Page 2 -->
        \\
        \\Second page"
    ).expectEqual(saved);
}

fn fontFallbackAllocations(alloc: std.mem.Allocator) !void {
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    for ([_][]const u8{
        @embedFile("web_access_pdf_font_named_encoding_fixture.pdf"),
        @embedFile("web_access_pdf_font_builtin_usecmap_fixture.pdf"),
        @embedFile("web_access_pdf_font_explicit_japanese_fixture.pdf"),
    }) |bytes| {
        const result = try reader.extract(arena.allocator(), bytes, 100);
        try std.testing.expect(result == .document);
        try std.testing.expectEqual(@as(usize, 2), result.document.num_pages);
    }
}
test "P23-PDF-FALLBACK allocation failure cannot become empty font success" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, fontFallbackAllocations, .{});
}

const DescriptorWirePage = struct { num: usize, text: @import("web_access_unicode.zig").JsonString };
fn descriptorWirePages(a: std.mem.Allocator, source: []const reader.Page) ![]DescriptorWirePage {
    const pages = try a.alloc(DescriptorWirePage, source.len);
    for (pages, source) |*p, page| p.* = .{ .num = page.num, .text = .{ .wtf8 = page.text } };
    return pages;
}
fn descriptorSnapshot(a: std.mem.Allocator, bytes: []const u8) ![]u8 {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const alloc = arena.allocator();
    const result = try reader.extract(alloc, bytes, 100);
    try std.testing.expect(result == .document);
    const d = result.document;
    return std.json.Stringify.valueAlloc(a, .{ .num_pages = d.num_pages, .title = d.title, .author = d.author, .pages = try descriptorWirePages(alloc, d.pages) }, .{});
}

test "P23-PDF-DESCRIPTOR original research document retains one-byte NUL and zero-advance merge" {
    const actual = try descriptorSnapshot(std.testing.allocator, fixture);
    defer std.testing.allocator.free(actual);
    try oh.snap(@src(),
        \\[]u8
        \\  "{"num_pages":3,"title":"Research café","author":"Fixture Author","pages":[{"num":1,"text":"\u0000First € café\u0000continues"},{"num":3,"text":"Last line"}]}"
    ).expectEqual(actual);
}
test "P23-PDF-DESCRIPTOR fragmented original document has the same zero-width item" {
    const actual = try descriptorSnapshot(std.testing.allocator, @embedFile("web_access_pdf_fragmented_fixture.pdf"));
    defer std.testing.allocator.free(actual);
    try oh.snap(@src(),
        \\[]u8
        \\  "{"num_pages":3,"title":"Research café","author":"Fixture Author","pages":[{"num":1,"text":"\u0000First € café\u0000continues"},{"num":3,"text":"Last line"}]}"
    ).expectEqual(actual);
}
test "P23-PDF-DESCRIPTOR missing descriptor merges zero-width glyphs across BT and Td" {
    const actual = try descriptorSnapshot(std.testing.allocator, @embedFile("web_access_pdf_descriptor_missing_fixture.pdf"));
    defer std.testing.allocator.free(actual);
    try oh.snap(@src(),
        \\[]u8
        \\  "{"num_pages":2,"title":"Descriptor research","author":"Public descriptor fixture","pages":[{"num":1,"text":"\u0000First\u0000continues"},{"num":2,"text":"Second page"}]}"
    ).expectEqual(actual);
}
test "P23-PDF-DESCRIPTOR a present descriptor retains two-byte decoding and visible separation" {
    const actual = try descriptorSnapshot(std.testing.allocator, @embedFile("web_access_pdf_descriptor_positive_fixture.pdf"));
    defer std.testing.allocator.free(actual);
    try oh.snap(@src(),
        \\[]u8
        \\  "{"num_pages":2,"title":"Descriptor research","author":"Public descriptor fixture","pages":[{"num":1,"text":"First continues"},{"num":2,"text":"Second page"}]}"
    ).expectEqual(actual);
}
test "P23-PDF-DESCRIPTOR explicit widths retain the last visible position across a zero-width glyph" {
    const actual = try descriptorSnapshot(std.testing.allocator, @embedFile("web_access_pdf_descriptor_widths_fixture.pdf"));
    defer std.testing.allocator.free(actual);
    try oh.snap(@src(),
        \\[]u8
        \\  "{"num_pages":2,"title":"Descriptor research","author":"Public descriptor fixture","pages":[{"num":1,"text":"\u0000First \u0000 continues"},{"num":2,"text":"Second page"}]}"
    ).expectEqual(actual);
}
test "P23-PDF-DESCRIPTOR a Courier alias has nonzero default advance without a descriptor" {
    const actual = try descriptorSnapshot(std.testing.allocator, @embedFile("web_access_pdf_descriptor_mono_fixture.pdf"));
    defer std.testing.allocator.free(actual);
    try oh.snap(@src(),
        \\[]u8
        \\  "{"num_pages":2,"title":"Descriptor research","author":"Public descriptor fixture","pages":[{"num":1,"text":"\u0000First \u0000continues"},{"num":2,"text":"Second page"}]}"
    ).expectEqual(actual);
}
fn descriptorAllocations(a: std.mem.Allocator) !void {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    for ([_][]const u8{
        fixture,
        @embedFile("web_access_pdf_descriptor_missing_fixture.pdf"),
        @embedFile("web_access_pdf_descriptor_positive_fixture.pdf"),
        @embedFile("web_access_pdf_descriptor_widths_fixture.pdf"),
        @embedFile("web_access_pdf_descriptor_mono_fixture.pdf"),
    }) |bytes| {
        const result = try reader.extract(arena.allocator(), bytes, 100);
        try std.testing.expect(result == .document);
    }
}
test "P23-PDF-DESCRIPTOR font translation and advance state propagate allocator failure" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, descriptorAllocations, .{});
}
