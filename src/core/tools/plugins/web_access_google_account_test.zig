//! The root slash wrapper consumes this helper's owned public status/outcome.
const std = @import("std");
const builtin = @import("builtin");
const OhSnap = @import("ohsnap");
const account = @import("web_access_google_account.zig");
const browser_tests = @import("web_access_browser_session_test.zig");
const gemini_tests = @import("web_access_gemini_web_test.zig");
const plugin = @import("../plugin.zig");
const oh = OhSnap{};
const a = std.testing.allocator;
const Shown = struct {
    result: plugin.Outcome,
    pub fn format(self: Shown, writer: *std.Io.Writer) !void {
        try writer.print("{s}\ndetails: {s}\nis_err: {}", .{ self.result.text, self.result.details_json orelse "null", self.result.is_err });
    }
};
fn settings(text: []const u8) !std.json.Parsed(std.json.Value) {
    return std.json.parseFromSlice(std.json.Value, a, text, .{});
}
const enabled = "{\"allowBrowserCookies\":true,\"browserCookies\":{\"browser\":\"chromium\",\"profile\":\"Default\"}}";
test "P23-ACCOUNT disabled public inspection gives source text and details without HTTP" {
    var fixture = try browser_tests.Fixture.init("plain-account");
    defer fixture.deinit();
    var net = gemini_tests.Net.init(&.{});
    defer net.deinit();
    var parsed = try settings("{\"allowBrowserCookies\":false}");
    defer parsed.deinit();
    var ctx = fixture.context(a);
    ctx.http = &net.http;
    var status = try account.inspect(&ctx, &parsed.value);
    defer status.deinit(a);
    const out = try status.outcome(a, "/owned/web-search.json");
    defer out.deinit(a);
    try oh.snap(@src(),
        \\Gemini Web browser cookie access is disabled. Set allowBrowserCookies: true in /owned/web-search.json to enable it.
        \\details: {"available":false,"cookieAccessAllowed":false}
        \\is_err: false
    ).expectEqualFmt(Shown{ .result = out });
    try std.testing.expectEqual(@as(usize, 0), fixture.calls);
    try std.testing.expectEqual(@as(usize, 0), net.requests.items.len);
}
test "P23-ACCOUNT actual owned SQLite then email lookup produces independent root outcome" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var fixture = try browser_tests.Fixture.init("plain-account");
    defer fixture.deinit();
    var net = gemini_tests.Net.init(&.{.{ .body = "\"oPEP7c\":\"owner@example.test\"" }});
    defer net.deinit();
    var parsed = try settings(enabled);
    defer parsed.deinit();
    var ctx = fixture.context(a);
    ctx.http = &net.http;
    var status = try account.inspect(&ctx, &parsed.value);
    const out = status.outcome(a, "/owned/web-search.json") catch |err| {
        status.deinit(a);
        return err;
    };
    status.deinit(a); // The message/details must survive destruction of cookies and email.
    defer out.deinit(a);
    try oh.snap(@src(),
        \\Active Google account: owner@example.test
        \\details: {"available":true,"email":"owner@example.test"}
        \\is_err: false
    ).expectEqualFmt(Shown{ .result = out });
    try std.testing.expectEqual(@as(usize, 1), fixture.calls);
    try std.testing.expectEqual(@as(usize, 1), net.requests.items.len);
}
test "P23-ACCOUNT required cookie diagnostic includes source attempted profile details" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var fixture = try browser_tests.Fixture.init("missing-required");
    defer fixture.deinit();
    var net = gemini_tests.Net.init(&.{});
    defer net.deinit();
    var parsed = try settings(enabled);
    defer parsed.deinit();
    var ctx = fixture.context(a);
    ctx.http = &net.http;
    var status = try account.inspect(&ctx, &parsed.value);
    defer status.deinit(a);
    const out = try status.outcome(a, "/owned/web-search.json");
    defer out.deinit(a);
    try oh.snap(@src(),
        \\Gemini Web is unavailable: No detected Chromium profile contains the required Gemini cookies. Attempted browser profiles: Chromium/Default (missing-required-cookies).
        \\details: {"available":false,"cookieAccessAllowed":true,"diagnostic":"No detected Chromium profile contains the required Gemini cookies.","cookieDiagnostic":{"message":"No detected Chromium profile contains the required Gemini cookies.","attempts":[{"browser":"Chromium","profile":"Default","status":"missing-required-cookies"}]}}
        \\is_err: false
    ).expectEqualFmt(Shown{ .result = out });
    try std.testing.expectEqual(@as(usize, 0), fixture.calls);
    try std.testing.expectEqual(@as(usize, 0), net.requests.items.len);
}
test "P23-ACCOUNT expired cookies remain available while both email HTTP attempts fail" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var fixture = try browser_tests.Fixture.init("expired-partitioned");
    defer fixture.deinit();
    var net = gemini_tests.Net.init(&.{ .{ .failure = "Owned expired session" }, .{ .failure = "Owned expired session" } });
    defer net.deinit();
    var parsed = try settings(enabled);
    defer parsed.deinit();
    var ctx = fixture.context(a);
    ctx.http = &net.http;
    var status = try account.inspect(&ctx, &parsed.value);
    defer status.deinit(a);
    const out = try status.outcome(a, "/owned/web-search.json");
    defer out.deinit(a);
    try oh.snap(@src(),
        \\Gemini Web is available, but the active Google account could not be determined.
        \\details: {"available":true,"email":null}
        \\is_err: false
    ).expectEqualFmt(Shown{ .result = out });
    try std.testing.expectEqual(@as(usize, 2), net.requests.items.len);
}

fn allocatedOutcome(alloc: std.mem.Allocator, status: *const account.Status) !void {
    const out = try status.outcome(alloc, "/owned/web-search.json");
    defer out.deinit(alloc);
    try std.testing.expect(!out.is_err);
}
test "P23-ACCOUNT public disabled outcome propagates allocation errors and owns output buffers" {
    var fixture = try browser_tests.Fixture.init("plain-account");
    defer fixture.deinit();
    var parsed = try settings("{\"allowBrowserCookies\":false}");
    defer parsed.deinit();
    const ctx = fixture.context(a);
    var status = try account.inspect(&ctx, &parsed.value);
    defer status.deinit(a);
    try std.testing.checkAllAllocationFailures(a, allocatedOutcome, .{&status});
}
fn allocatedInspect(alloc: std.mem.Allocator, fixture: *browser_tests.Fixture, config: *const std.json.Value) !void {
    var net = gemini_tests.Net.init(&.{.{ .body = "\"oPEP7c\":\"owner@example.test\"" }});
    defer net.deinit();
    var ctx = fixture.context(alloc);
    ctx.http = &net.http;
    var status = try account.inspect(&ctx, config);
    defer status.deinit(alloc);
    const out = try status.outcome(alloc, "/owned/web-search.json");
    defer out.deinit(alloc);
    try std.testing.expect(!out.is_err);
    try std.testing.expect(status.email != null);
}
test "P23-ACCOUNT public real profile and email inspection unwinds every allocation failure" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var fixture = try browser_tests.Fixture.init("plain-account");
    defer fixture.deinit();
    var parsed = try settings(enabled);
    defer parsed.deinit();
    try std.testing.checkAllAllocationFailures(a, allocatedInspect, .{ &fixture, &parsed.value });
}
test "P23-ACCOUNT malformed browser selection retains exact field error for root wrapper" {
    var fixture = try browser_tests.Fixture.init("plain-account");
    defer fixture.deinit();
    var parsed = try settings("{\"allowBrowserCookies\":true,\"browserCookies\":{\"profilePath\":\"/forbidden\"}}");
    defer parsed.deinit();
    const ctx = fixture.context(a);
    var status = try account.inspect(&ctx, &parsed.value);
    defer status.deinit(a);
    const out = try status.outcome(a, "/owned/web-search.json");
    defer out.deinit(a);
    try std.testing.expect(out.is_err);
    try std.testing.expect(std.mem.startsWith(u8, out.text, "browserCookies.profilePath is not supported; use a browser preset and profile directory name in "));
    try std.testing.expectEqual(@as(usize, 0), fixture.calls);
}

test "P23-ACCOUNT Windows actual owned GCM profile then email returns independent outcome" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var fixture = try browser_tests.Fixture.initWindows("windows-v10");
    defer fixture.deinit();
    var parsed = try settings("{\"allowBrowserCookies\":true,\"browserCookies\":{\"browser\":\"chrome\",\"profile\":\"Default\"}}");
    defer parsed.deinit();
    var net = gemini_tests.Net.init(&.{.{ .body = "\"oPEP7c\":\"owner@example.test\"" }});
    defer net.deinit();
    var ctx = fixture.context(a);
    ctx.http = &net.http;
    var status = try account.inspect(&ctx, &parsed.value);
    const out = status.outcome(a, "/owned/web-search.json") catch |err| {
        status.deinit(a);
        return err;
    };
    status.deinit(a);
    defer out.deinit(a);
    try oh.snap(@src(),
        \\Active Google account: owner@example.test
        \\details: {"available":true,"email":"owner@example.test"}
        \\is_err: false
    ).expectEqualFmt(Shown{ .result = out });
    try std.testing.expectEqual(@as(usize, 1), fixture.calls);
    try std.testing.expectEqual(@as(usize, 1), net.requests.items.len);
}
