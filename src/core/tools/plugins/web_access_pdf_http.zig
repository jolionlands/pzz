//! Shared URL, deadline and credential redaction operations for the PDF providers.
const std = @import("std");
const iog = @import("iog");
const Allocator = std.mem.Allocator;

pub fn encode(alloc: Allocator, input: []const u8, form: bool) Allocator.Error![]const u8 {
    const hex = "0123456789ABCDEF";
    var out: std.ArrayList(u8) = .empty;
    for (input) |c| {
        if (std.ascii.isAlphanumeric(c) or std.mem.indexOfScalar(u8, if (form) "*-._" else "-_.!~*'()", c) != null) {
            try out.append(alloc, c);
        } else if (form and c == ' ') {
            try out.append(alloc, '+');
        } else {
            try out.appendSlice(alloc, &.{ '%', hex[c >> 4], hex[c & 15] });
        }
    }
    return out.items;
}

pub fn redact(alloc: Allocator, input: []const u8, values: []const ?[]const u8) Allocator.Error![]const u8 {
    var text = input;
    for (values) |value| if (value) |secret| if (secret.len != 0) {
        text = try std.mem.replaceOwned(u8, alloc, text, secret, "[redacted]");
    };
    return text;
}

pub fn now() i64 {
    return iog.unixMilli();
}
pub fn remaining(deadline: i64) u64 {
    return @intCast(@max(1, deadline - now()));
}

pub fn origin(alloc: Allocator, url: []const u8) (Allocator.Error || error{InvalidUrl})![]const u8 {
    const uri = std.Uri.parse(url) catch return error.InvalidUrl;
    if (!std.ascii.eqlIgnoreCase(uri.scheme, "http") and !std.ascii.eqlIgnoreCase(uri.scheme, "https")) return error.InvalidUrl;
    const host = uri.host orelse return error.InvalidUrl;
    if (uri.user != null or uri.password != null) return error.InvalidUrl;
    const lower_host = try std.ascii.allocLowerString(alloc, try host.toRawMaybeAlloc(alloc));
    const lower_scheme = try std.ascii.allocLowerString(alloc, uri.scheme);
    if (lower_host.len == 0) return error.InvalidUrl;
    if (uri.port) |port| if (!(port == 80 and std.mem.eql(u8, lower_scheme, "http")) and !(port == 443 and std.mem.eql(u8, lower_scheme, "https"))) {
        return std.fmt.allocPrint(alloc, "{s}://{s}:{d}", .{ lower_scheme, lower_host, port });
    };
    return std.fmt.allocPrint(alloc, "{s}://{s}", .{ lower_scheme, lower_host });
}

pub fn resolve(alloc: Allocator, base: []const u8, value: []const u8) (Allocator.Error || error{InvalidUrl})![]const u8 {
    const uri = std.Uri.parse(base) catch return error.InvalidUrl;
    var buffer = try alloc.alloc(u8, base.len + value.len * 3 + 128);
    @memcpy(buffer[0..value.len], value);
    const resolved = std.Uri.resolveInPlace(uri, value.len, &buffer) catch return error.InvalidUrl;
    return std.fmt.allocPrint(alloc, "{f}", .{resolved});
}

pub fn hasCredentialQuery(alloc: Allocator, url: []const u8) Allocator.Error!bool {
    const uri = std.Uri.parse(url) catch return false;
    const query = uri.query orelse return false;
    const text = try query.toRawMaybeAlloc(alloc);
    var fields = std.mem.splitScalar(u8, text, '&');
    while (fields.next()) |field| {
        const name = field[0 .. std.mem.indexOfScalar(u8, field, '=') orelse field.len];
        const decoded = std.Uri.percentDecodeInPlace(try alloc.dupe(u8, name));
        if (std.ascii.eqlIgnoreCase(decoded, "key") or std.ascii.eqlIgnoreCase(decoded, "api_key")) return true;
    }
    return false;
}
