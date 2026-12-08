//! Round2 CORE05b c05b-06. Contract: installed dist/utils/paths.js and
//! dist/core/tools/path-utils.js, not a bundled or reimplemented JS oracle.
const std = @import("std");
const builtin = @import("builtin");
const oh = @import("ohsnap"){};
const pi_exec = @import("pi_exec.zig");
const read = @import("read.zig");

const a = std.testing.allocator;

// These two tests intentionally use the existing public helper, so a failure is
// behavioral (not a test-local replacement of the missing implementation).
test "c05b-r2-paths tilde uses join and preserves a slash in slice two" {
    const home = if (pi_exec.is_windows) "C:\\synthetic\\home" else "/synthetic/home";
    const want = if (pi_exec.is_windows) "C:\\synthetic\\home\\x" else "/synthetic/home/x";
    const got = try pi_exec.normalizePath(a, "~//x", .{ .home = home });
    defer a.free(got);
    try std.testing.expectEqualStrings(want, got);
    const relative = try pi_exec.normalizePath(a, "~//../leaf/", .{ .home = "relative-home" });
    defer a.free(relative);
    try std.testing.expectEqualStrings(if (pi_exec.is_windows) "leaf\\" else "leaf/", relative);
}

test "c05b-r2-paths file URL conversion is case sensitive at the Pi gate" {
    const input = if (pi_exec.is_windows) "file:///C:/synthetic/a%20b.txt?query#fragment" else "file:///synthetic/a%20b.txt?query#fragment";
    const want = if (pi_exec.is_windows) "C:\\synthetic\\a b.txt" else "/synthetic/a b.txt";
    const got = try pi_exec.normalizePath(a, input, .{});
    defer a.free(got);
    const upper = try pi_exec.normalizePath(a, "FILE:///synthetic/a%20b", .{});
    defer a.free(upper);
    const single = try pi_exec.normalizePath(a, "file:/synthetic/a%20b", .{});
    defer a.free(single);
    const snapshot = .{ .path = got, .uppercase = upper, .single_slash = single };
    try std.testing.expectEqualStrings(want, snapshot.path);
    const summary = try std.fmt.allocPrint(a, "uppercase={s};single_slash={s}", .{ snapshot.uppercase, snapshot.single_slash });
    defer a.free(summary);
    try oh.snap(@src(),
        \\[]u8
        \\  "uppercase=FILE:///synthetic/a%20b;single_slash=file:/synthetic/a%20b"
    ).expectEqual(summary);
}

test "c05b-r2-paths Windows file URL drive UNC localhost and encoded separators" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    for ([_]struct { input: []const u8, output: []const u8 }{
        .{ .input = "file:///C:/synthetic/../a", .output = "C:\\a" },
        .{ .input = "file://server/share/a%20b", .output = "\\\\server\\share\\a b" },
        .{ .input = "file://localhost/C:/a", .output = "C:\\a" },
        .{ .input = "file:///c:/a%23b%3Fc", .output = "c:\\a#b?c" },
    }) |row| {
        const got = try pi_exec.normalizePath(a, row.input, .{});
        defer a.free(got);
        try std.testing.expectEqualStrings(row.output, got);
    }
    // The exact error names are deliberately not invented by this test. What
    // matters here is rejection, including URIError (bad UTF-8/percent escapes).
    for ([_][]const u8{ "file:///relative", "file:///C:/a%2fb", "file:///C:/a%5Cb", "file:///C:/bad%", "file:///C:/%ff", "file://user@server/share/a", "file://server:80/share/a" }) |input| {
        if (pi_exec.normalizePath(a, input, .{})) |out| {
            a.free(out);
            return error.TestExpectedError;
        } else |_| {}
    }
}

test "c05b-r2-paths Node URL vectors decode Windows paths independently of host" {
    // tools/core05b_oracle/urls-r2.mjs runs Node fileURLToPath({windows})
    // (Pi utils/paths.js:78-79); no Windows filesystem needed for decoding.
    const url = @import("file_url.zig");
    for ([_]struct { windows: bool = true, input: []const u8, output: []const u8 }{
        .{ .input = "file:///C:/synthetic/../a", .output = "C:\\a" },
        .{ .input = "file://server/share/a%20b", .output = "\\\\server\\share\\a b" },
        .{ .input = "file://localhost/C:/a", .output = "C:\\a" },
        .{ .input = "file:///c:/a%23b%3Fc?query#fragment", .output = "c:\\a#b?c" },
        .{ .input = "file:///C:/x/%2e%2e/a", .output = "C:\\a" },
        .{ .windows = false, .input = "file:///synthetic/a%20b?query#fragment", .output = "/synthetic/a b" },
        .{ .windows = false, .input = "file:///x/%2e%2e/a", .output = "/a" },
    }) |row| {
        const got = try url.toPath(a, row.input, row.windows);
        defer a.free(got);
        try std.testing.expectEqualStrings(row.output, got);
    }
    for ([_][]const u8{ "file:///relative", "file:///C:/a%2fb", "file:///C:/a%5Cb", "file:///C:/bad%", "file:///C:/%ff", "file://user@server/share/a", "file://server:80/share/a" }) |input|
        try std.testing.expectError(error.InvalidFileUrl, url.toPath(a, input, true));
    try std.testing.expectError(error.InvalidFileUrl, url.toPath(a, "file://server/share/a", false));
}

test "c05b-r3-authorities production normalizer refuses instead of opening a literal" {
    // Explicit Round3 divergence from Pi utils/paths.js:77-79 (Node UTS #46).
    // The named refusal must survive target resolution too; no file is opened.
    for ([_][]const u8{ "file://BÜCHER/share/a", "file://xn--bcher-kva/share/a", "file://%C3%BC/share/a" }) |input| {
        const normalized = pi_exec.normalizePath(a, input, .{});
        defer if (normalized) |value| a.free(value) else |_| {};
        try std.testing.expectError(error.UnsupportedFileUrlAuthority, normalized);
        const target = pi_exec.target(a, input, if (pi_exec.is_windows) "C:\\synthetic" else "/synthetic", null);
        defer if (target) |value| value.deinit(a) else |_| {};
        try std.testing.expectError(error.UnsupportedFileUrlAuthority, target);
    }
}

test "c05b-r2-paths URL and tilde allocation failures unwind" {
    try std.testing.checkAllAllocationFailures(a, urlAllocationCase, .{});
}

fn urlAllocationCase(alloc: std.mem.Allocator) !void {
    const got = try @import("file_url.zig").toPath(alloc, "file://server/share/x/%2e%2e/a%20b", true);
    defer alloc.free(got);
    try std.testing.expectEqualStrings("\\\\server\\share\\a b", got);
    const joined = try pi_exec.normalizePath(alloc, "~//../leaf/", .{ .home = "relative-home" });
    defer alloc.free(joined);
    try std.testing.expectEqualStrings(if (pi_exec.is_windows) "leaf\\" else "leaf/", joined);
}

const Probe = struct {
    present: []const []const u8,
    seen: [8][]const u8 = undefined,
    seen_len: usize = 0,

    fn exists(ctx: ?*anyopaque, path: []const u8) read.Err!bool {
        const self: *Probe = @ptrCast(@alignCast(ctx.?));
        if (self.seen_len == self.seen.len) return error.TooLarge;
        self.seen[self.seen_len] = try a.dupe(u8, path);
        self.seen_len += 1;
        for (self.present) |candidate| if (std.mem.eql(u8, path, candidate)) return true;
        return false;
    }

    fn deinit(self: *Probe) void {
        for (self.seen[0..self.seen_len]) |s| a.free(s);
    }

    fn resolve(self: *Probe, path: []const u8) ![]u8 {
        return read.resolveReadPath(a, path, .{ .context = self, .exists = exists });
    }
};

test "c05b-r2-read-fallback original then screenshot then NFD then curly then NFD curly" {
    const path = "/synthetic/Capture d'écran 9.01 PM.png";
    const screenshot = "/synthetic/Capture d'écran 9.01\u{202f}PM.png";
    const nfd = "/synthetic/Capture d'e\u{301}cran 9.01 PM.png";
    const curly = "/synthetic/Capture d’écran 9.01 PM.png";
    const combined = "/synthetic/Capture d’e\u{301}cran 9.01 PM.png";
    const variants = [_][]const u8{ path, screenshot, nfd, curly, combined };
    for (variants, 0..) |want, index| {
        var probe: Probe = .{ .present = variants[index..] };
        defer probe.deinit();
        const got = try probe.resolve(path);
        defer a.free(got);
        try std.testing.expectEqualStrings(want, got);
        try std.testing.expectEqual(index + 1, probe.seen_len);
        for (variants[0 .. index + 1], probe.seen[0..probe.seen_len]) |expected, seen| try std.testing.expectEqualStrings(expected, seen);
    }
    var missing: Probe = .{ .present = &.{} };
    defer missing.deinit();
    const got = try missing.resolve(path);
    defer a.free(got);
    const summary = try std.fmt.allocPrint(a, "path={s};probes={d}", .{ got, missing.seen_len });
    defer a.free(summary);
    try oh.snap(@src(),
        \\[]u8
        \\  "path=/synthetic/Capture d'écran 9.01 PM.png;probes=5"
    ).expectEqual(summary);
}

test "c05b-r2-read-fallback screenshot is global case preserving exact dot match" {
    const input = "/synthetic/ AM. am. pM. PM. PM am AMx.txt";
    const want = "/synthetic/\u{202f}AM.\u{202f}am.\u{202f}pM.\u{202f}PM. PM am AMx.txt";
    var probe: Probe = .{ .present = &.{want} };
    defer probe.deinit();
    const got = try probe.resolve(input);
    defer a.free(got);
    try std.testing.expectEqualStrings(want, got);
    try std.testing.expectEqual(@as(usize, 2), probe.seen_len);
}

test "c05b-r2-read-fallback no screenshot composition with NFD or curly" {
    const input = "/synthetic/d'écran AM.png";
    // Pi does not chain the screenshot transformation into its later variants.
    var probe: Probe = .{ .present = &.{ "/synthetic/d’e\u{301}cran\u{202f}AM.png", "/synthetic/d'écran\u{202f}am.png" } };
    defer probe.deinit();
    const got = try probe.resolve(input);
    defer a.free(got);
    try std.testing.expectEqualStrings(input, got);
    try std.testing.expectEqual(@as(usize, 5), probe.seen_len);
}

test "c05b-r2-read-fallback NFD is canonical recursive Hangul and stable combining order" {
    for ([_]struct { input: []const u8, output: []const u8 }{
        .{ .input = "/synthetic/é-Å-Ǻ-\u{212b}-각", .output = "/synthetic/e\u{301}-A\u{30a}-A\u{30a}\u{301}-A\u{30a}-\u{1100}\u{1161}\u{11a8}" },
        .{ .input = "/synthetic/a\u{315}\u{300}\u{301}\u{327}", .output = "/synthetic/a\u{327}\u{300}\u{301}\u{315}" },
        .{ .input = "/synthetic/\u{1d15e}-\u{fb01}-\u{ff21}", .output = "/synthetic/\u{1d157}\u{1d165}-\u{fb01}-\u{ff21}" },
        .{ .input = "/synthetic/a\u{345}\u{34f}\u{334}", .output = "/synthetic/a\u{345}\u{34f}\u{334}" },
    }) |row| {
        var probe: Probe = .{ .present = &.{row.output} };
        defer probe.deinit();
        const got = try probe.resolve(row.input);
        defer a.free(got);
        try std.testing.expectEqualStrings(row.output, got);
    }
}

test "c05b-r2-read-fallback apostrophes global and unchanged variants are not probed" {
    var probe: Probe = .{ .present = &.{"/synthetic/a’b’c"} };
    defer probe.deinit();
    const got = try probe.resolve("/synthetic/a'b'c");
    defer a.free(got);
    try std.testing.expectEqualStrings("/synthetic/a’b’c", got);
    try std.testing.expectEqual(@as(usize, 2), probe.seen_len);
    var plain: Probe = .{ .present = &.{} };
    defer plain.deinit();
    const missing = try plain.resolve("/synthetic/plain");
    defer a.free(missing);
    const summary = try std.fmt.allocPrint(a, "path={s};probes={d}", .{ missing, plain.seen_len });
    defer a.free(summary);
    try oh.snap(@src(),
        \\[]u8
        \\  "path=/synthetic/plain;probes=1"
    ).expectEqual(summary);
}

test "c05b-r2-read-fallback access errors are missing but allocation failures propagate" {
    const Failure = struct {
        fn exists(_: ?*anyopaque, _: []const u8) read.Err!bool { return error.Io; }
    };
    // Owner ruling: Pi catches every access(F_OK) exception and retains the
    // original if no candidate exists. Allocation failure is still an error.
    const original = try read.resolveReadPath(a, "/synthetic/é", .{ .exists = Failure.exists });
    defer a.free(original);
    try std.testing.expectEqualStrings("/synthetic/é", original);
    try std.testing.checkAllAllocationFailures(a, allocationCase, .{});
}

fn allocationCase(alloc: std.mem.Allocator) !void {
    const Missing = struct {
        fn exists(_: ?*anyopaque, _: []const u8) read.Err!bool { return false; }
    };
    const out = try read.resolveReadPath(alloc, "/synthetic/d'écran AM.png", .{ .exists = Missing.exists });
    defer alloc.free(out);
}
