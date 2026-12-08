//! Node fileURLToPath for Pi's case-sensitive /^file:\/\// gate.
//! Invalid URLs are errors, never reopened as literal paths.
const std = @import("std");
pub const Err = error{ OutOfMemory, InvalidFileUrl, TooLarge, UnsupportedFileUrlAuthority };
const max_bytes: usize = 1 << 20;

fn nibble(c: u8) Err!u8 {
    return std.fmt.charToDigit(c, 16) catch error.InvalidFileUrl;
}
fn decode(alloc: std.mem.Allocator, input: []const u8, windows: bool, pathname: bool) Err![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    var i: usize = 0;
    while (i < input.len) : (i += 1) {
        var c = input[i];
        if (c == '%') {
            if (input.len - i < 3) return error.InvalidFileUrl;
            c = (try nibble(input[i + 1])) * 16 + try nibble(input[i + 2]);
            if (pathname and (c == '/' or (windows and c == '\\'))) return error.InvalidFileUrl;
            i += 2;
        }
        try out.append(alloc, c);
    }
    if (!std.unicode.utf8ValidateSlice(out.items)) return error.InvalidFileUrl;
    return out.toOwnedSlice(alloc);
}
fn dotPart(part: []const u8, dots: usize) bool {
    var i: usize = 0;
    var count: usize = 0;
    while (i < part.len) {
        if (part[i] == '.') i += 1
        else if (part.len - i >= 3 and part[i] == '%' and part[i + 1] == '2' and std.ascii.toLower(part[i + 2]) == 'e') i += 3
        else return false;
        count += 1;
    }
    return count == dots;
}

test "c05b-r2-paths WHATWG file URL drive roots are platform independent" {
    // Node25.9.0 fileURLToPath({windows:false}); URL parsing, unlike the
    // eventual filesystem flavor, always protects/normalizes a drive root.
    for ([_][]const u8{ "file:///C:/../a", "file:///C|/a", "file://C|/../a" }) |input| {
        const got = try toPath(std.testing.allocator, input, false);
        defer std.testing.allocator.free(got);
        try std.testing.expectEqualStrings("/C:/a", got);
    }
}

test "c05b-r2-paths WHATWG file URL encoded pipe is not a drive separator" {
    if (toPath(std.testing.allocator, "file:///C%7C/a", true)) |wrong| {
        defer std.testing.allocator.free(wrong);
        return error.TestExpectedError;
    } else |err| try std.testing.expectEqual(error.InvalidFileUrl, err);
    const colon = try toPath(std.testing.allocator, "file:///C%3A/a", true);
    defer std.testing.allocator.free(colon);
    try std.testing.expectEqualStrings("C:\\a", colon);
}

test "c05b-r2-paths WHATWG file URL ASCII authorities canonicalize hostnames" {
    // Node25.9.0 url-host-r2.mjs: URL host parsing precedes domainToUnicode.
    const rows = [_][2][]const u8{
        .{ "file://[::1]/share/a", "\\\\[::1]\\share\\a" },
        .{ "file://[0:0:0:0:0:0:0:1]/share/a", "\\\\[::1]\\share\\a" },
        .{ "file://127.1/share/a", "\\\\127.0.0.1\\share\\a" },
        .{ "file://0x7f000001/share/a", "\\\\127.0.0.1\\share\\a" },
    };
    for (rows) |row| {
        const got = try toPath(std.testing.allocator, row[0], true);
        defer std.testing.allocator.free(got);
        try std.testing.expectEqualStrings(row[1], got);
    }
}

test "c05b-r3-authorities non-ASCII authorities have an explicit named refusal" {
    for ([_][]const u8{
        "file://BÜCHER/share/a", "file://%C3%BC/share/a", "file://K/share/a",
    }) |input| try expectUnsupportedAuthority(input);
}

test "c05b-r3-authorities ACE authorities have an explicit named refusal" {
    for ([_][]const u8{
        "file://xn--bcher-kva/share/a", "file://XN--BCHER-KVA/share/a",
        "file://host.%78n--bcher-kva/share/a", "file://xn--/share/a",
    }) |input| try expectUnsupportedAuthority(input);
}

fn expectUnsupportedAuthority(input: []const u8) !void {
    for ([_]bool{ true, false }) |windows| {
        const result = toPath(std.testing.allocator, input, windows);
        defer if (result) |value| std.testing.allocator.free(value) else |_| {};
        try std.testing.expectError(error.UnsupportedFileUrlAuthority, result);
    }
}

test "c05b-r2-paths WHATWG file URL host allocations unwind" {
    for ([_][]const u8{
        "file://[0:0:0:0:0:0:0:1]/share/a",
        "file://127.1/share/a", "file://HOST.EXAMPLE/share/a",
    }) |input| try std.testing.checkAllAllocationFailures(std.testing.allocator, hostAllocationCase, .{input});
}

fn hostAllocationCase(alloc: std.mem.Allocator, input: []const u8) !void {
    const got = try toPath(alloc, input, true);
    defer alloc.free(got);
}

pub fn toPath(alloc: std.mem.Allocator, input: []const u8, windows: bool) Err![]u8 {
    if (input.len > max_bytes) return error.TooLarge;
    if (!std.mem.startsWith(u8, input, "file://")) return error.InvalidFileUrl;
    // WHATWG special URLs ignore tabs/newlines and treat raw backslashes as separators.
    var clean: std.ArrayList(u8) = .empty;
    defer clean.deinit(alloc);
    for (input[7..]) |c| switch (c) {
        '\t', '\r', '\n' => {},
        '\\' => try clean.append(alloc, '/'),
        else => try clean.append(alloc, c),
    };
    const trimmed = std.mem.trimEnd(u8, clean.items, "\x00\x01\x02\x03\x04\x05\x06\x07\x08\x0b\x0c\x0e\x0f\x10\x11\x12\x13\x14\x15\x16\x17\x18\x19\x1a\x1b\x1c\x1d\x1e\x1f ");
    const end = std.mem.indexOfAny(u8, trimmed, "?#") orelse trimmed.len;
    const url = trimmed[0..end];
    const slash = std.mem.indexOfScalar(u8, url, '/') orelse url.len;
    const authority_drive = slash == 2 and std.ascii.isAlphabetic(url[0]) and (url[1] == ':' or url[1] == '|');
    // Host validation/canonicalization precedes Node's domainToUnicode step.
    // In particular, ':' is permitted inside a validated IPv6 authority only.
    const host = try @import("file_url_host.zig").normalize(alloc, if (authority_drive) "" else url[0..slash]);
    defer alloc.free(host);
    if (!windows and host.len != 0) return error.InvalidFileUrl;
    const drive_path = if (authority_drive) try std.fmt.allocPrint(alloc, "/{s}", .{url}) else null;
    defer if (drive_path) |owned| alloc.free(owned);
    const pathname = drive_path orelse if (slash == url.len) "/" else url[slash..];
    // Remove literal or percent-encoded dot segments before percent decoding;
    // keep empty components because fileURLToPath does not path.normalize().
    var parts: std.ArrayList([]const u8) = .empty;
    defer parts.deinit(alloc);
    var it = std.mem.splitScalar(u8, pathname[1..], '/');
    while (it.next()) |part| {
        if (dotPart(part, 1)) {
            if (it.peek() == null) try parts.append(alloc, "");
        } else if (dotPart(part, 2)) {
            // WHATWG protects a file-URL drive even on a POSIX host.
            const drive_root = parts.items.len == 1 and parts.items[0].len == 2 and std.ascii.isAlphabetic(parts.items[0][0]) and (parts.items[0][1] == ':' or parts.items[0][1] == '|');
            if (parts.items.len != 0 and !drive_root) _ = parts.pop();
            if (it.peek() == null) try parts.append(alloc, "");
        } else try parts.append(alloc, part);
    }
    const joined = try std.mem.join(alloc, "/", parts.items);
    defer alloc.free(joined);
    // The URL parser canonicalizes a literal C| drive before either platform's
    // fileURLToPath conversion; percent-decoded lookalikes are not drive roots.
    if (parts.items.len != 0 and parts.items[0].len == 2 and std.ascii.isAlphabetic(parts.items[0][0]) and parts.items[0][1] == '|') joined[1] = ':';
    const decoded = try decode(alloc, joined, windows, true);
    defer alloc.free(decoded);
    if (windows) {
        if (host.len != 0) {
            const out = try std.fmt.allocPrint(alloc, "\\\\{s}\\{s}", .{ host, decoded });
            std.mem.replaceScalar(u8, out, '/', '\\');
            return out;
        }
        if (decoded.len < 2 or !std.ascii.isAlphabetic(decoded[0]) or decoded[1] != ':') return error.InvalidFileUrl;
        const out = try alloc.dupe(u8, decoded);
        out[1] = ':';
        std.mem.replaceScalar(u8, out, '/', '\\');
        return out;
    }
    return std.fmt.allocPrint(alloc, "/{s}", .{decoded});
}
