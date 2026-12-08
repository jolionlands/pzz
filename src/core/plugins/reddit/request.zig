//! Pure request construction; no transport, registration, or host policy.
//! Inputs are Pi-validated arguments. Missing and null optional fields agree.
const std = @import("std");
const js = @import("../../jsjson.zig");
const text = @import("../common/text.zig");
const Allocator = std.mem.Allocator;

pub fn parseThreadId(url: []const u8) ?[]const u8 {
    const prefix = "/comments/";
    var i: usize = 0;
    while (i < url.len) : (i += 1) {
        if (url.len - i < prefix.len or !std.ascii.eqlIgnoreCase(url[i..][0..prefix.len], prefix)) continue;
        const start = i + prefix.len;
        var end = start;
        while (end < url.len and std.ascii.isAlphanumeric(url[end])) end += 1;
        if (end > start and (end == url.len or url[end] == '/')) return url[start..end];
    }
    return null;
}

pub fn resolveId(params: js.Value) ?js.Value {
    const id = js.prop(params, "id");
    if (js.truthy(id)) return id;
    const url = js.prop(params, "url") orelse return null;
    if (url != .string) return null; // validated schema only admits strings
    return if (parseThreadId(url.string)) |found| .{ .string = found } else null;
}

pub fn option(params: js.Value, key: []const u8, default: js.Value) js.Value {
    const value = js.prop(params, key);
    return if (js.nullish(value)) default else value.?;
}

pub fn cap(params: js.Value, key: []const u8, default: f64, maximum: f64) !f64 {
    const number = try js.toNumber(option(params, key, .{ .number = default }));
    // @min discards NaN, while Math.min propagates it.
    return if (std.math.isNan(number)) number else @min(number, maximum);
}

pub fn searchUrl(a: Allocator, params: js.Value) ![]u8 {
    const sub = js.prop(params, "subreddit");
    const query = try js.toStr(a, js.prop(params, "query"));
    defer a.free(query);
    const sort = try js.toStr(a, option(params, "sort", .{ .string = "relevance" }));
    defer a.free(sort);
    const time = try js.toStr(a, option(params, "time", .{ .string = "year" }));
    defer a.free(time);
    const limit = try js.toStr(a, .{ .number = try cap(params, "limit", 10, 50) });
    defer a.free(limit);
    var form: text.FormBuilder = .{};
    defer form.deinit(a);
    try form.set(a, "q", query);
    try form.set(a, "limit", limit);
    try form.set(a, "sort", sort);
    try form.set(a, "t", time);
    if (js.truthy(sub)) try form.set(a, "restrict_sr", "1");
    const qs = try form.finish(a);
    defer a.free(qs);
    if (!js.truthy(sub)) return std.fmt.allocPrint(a, "https://www.reddit.com/search.json?{s}", .{qs});
    const raw = try js.toStr(a, sub);
    defer a.free(raw);
    const path = try subredditUrl(a, raw);
    defer a.free(path);
    return std.fmt.allocPrint(a, "{s}?{s}", .{ path, qs });
}

/// new URL of an encoded subreddit segment, even when the segment is empty.
pub fn subredditUrl(a: Allocator, raw: []const u8) ![]u8 {
    const enc = try text.encodeURIComponent(a, raw);
    defer a.free(enc);
    // encodeURIComponent leaves periods intact; WHATWG URL removes dot segments.
    const Dot = enum { one, two };
    const dots = std.StaticStringMap(Dot).initComptime(.{ .{ ".", .one }, .{ "..", .two } });
    if (dots.get(enc)) |dot| return std.fmt.allocPrint(a, "https://www.reddit.com/{s}search.json", .{if (dot == .one) "r/" else ""});
    return std.fmt.allocPrint(a, "https://www.reddit.com/r/{s}/search.json", .{enc});
}

pub fn threadUrl(a: Allocator, id: js.Value, limit: f64) ![]u8 {
    const raw = try js.toStr(a, id);
    defer a.free(raw);
    const enc = try text.encodeURIComponent(a, raw);
    defer a.free(enc);
    const number = try js.toStr(a, .{ .number = limit });
    defer a.free(number);
    return std.fmt.allocPrint(a, "https://www.reddit.com/comments/{s}.json?limit={s}", .{ enc, number });
}
