//! A1F-cli15(b) regression contract for the shared package-dir resolver.
//! Source: pinned Pi dist/utils/paths.js:76-79, then resolvePath().
//! This root needs no registration; run it with the scoped runner.
const std = @import("std");
const docs = @import("../core/pi_context.zig");

fn checkRoot(input: []const u8, expected: []const u8) !void {
    const Values = struct {
        raw: []const u8,
        fn get(ctx: ?*const anyopaque, name: []const u8) ?[]const u8 {
            const self: *const @This() = @ptrCast(@alignCast(ctx.?));
            return if (std.mem.eql(u8, name, "PI_PACKAGE_DIR")) self.raw else null;
        }
    };
    const values: Values = .{ .raw = input };
    var found = (try docs.findPiDocs(std.testing.allocator, .{
        .fs = docs.SysFs.fs(),
    }, .{ .context = &values, .get_fn = Values.get }, null, if (@import("builtin").os.tag == .windows) "C:\\fixture" else "/fixture")) orelse return error.TestUnexpectedResult;
    defer found.deinit();
    const summary = try std.fmt.allocPrint(std.testing.allocator, "root={}; source={}; docs={}", .{
        std.mem.eql(u8, expected, found.root),
        found.source == .env,
        std.mem.endsWith(u8, found.docs, "docs"),
    });
    defer std.testing.allocator.free(summary);
    try (@import("ohsnap"){}).snap(@src(),
        \\[]u8
        \\  "root=true; source=true; docs=true"
    ).expectEqual(summary);
}

test "A1F-cli15b valid file URL decodes before package path policy" {
    const windows = @import("builtin").os.tag == .windows;
    try checkRoot(if (windows) "file:///c:/Pi%20Package/child/..#ignored" else "file:///Pi%20Package/child/..#ignored", if (windows) "c:\\Pi Package" else "/Pi Package");
}

test "A1F-cli15b localhost file URL is local not UNC" {
    const windows = @import("builtin").os.tag == .windows;
    try checkRoot(if (windows) "file://localhost/C:/pi" else "file://localhost/pi", if (windows) "C:\\pi" else "/pi");
}

test "A1F-cli15b bare package path control" {
    try checkRoot("vendor/pi", if (@import("builtin").os.tag == .windows) "C:\\fixture\\vendor\\pi" else "/fixture/vendor/pi");
}

const PackageEnv = struct {
    raw: []const u8,
    fn get(ctx: ?*const anyopaque, name: []const u8) ?[]const u8 {
        const self: *const @This() = @ptrCast(@alignCast(ctx.?));
        return if (std.mem.eql(u8, name, "PI_PACKAGE_DIR")) self.raw else null;
    }
};

/// A file system with nothing in it. The resolver reads `<root>/package.json` for Pi's version
/// (D2). The rows below are about how a value becomes a root, and a UNC root read through the
/// real file system would wait on the network.
const NoFs = struct {
    var marker: u8 = 0;

    fn fs() docs.Fs {
        return .{ .context = &marker, .kind_fn = kind, .read_fn = read, .real_fn = real };
    }

    fn kind(_: *anyopaque, _: []const u8) docs.PathKind {
        return .none;
    }

    fn read(_: *anyopaque, _: std.mem.Allocator, _: []const u8, _: usize) docs.ReadError![]u8 {
        return error.Unreadable;
    }

    fn real(_: *anyopaque, _: std.mem.Allocator, _: []const u8) std.mem.Allocator.Error!?[]u8 {
        return null;
    }
};

fn locate(alloc: std.mem.Allocator, raw: []const u8, flavor: docs.Flavor) !docs.PiDocs {
    const values: PackageEnv = .{ .raw = raw };
    return (try docs.findPiDocs(alloc, .{ .fs = NoFs.fs(), .flavor = flavor },
        .{ .context = &values, .get_fn = PackageEnv.get }, null,
        if (flavor == .win32) "C:\\fixture" else "/fixture")) orelse error.TestUnexpectedResult;
}

fn allocationCase(alloc: std.mem.Allocator, raw: []const u8, flavor: docs.Flavor) !void {
    var found = try locate(alloc, raw, flavor);
    defer found.deinit();
    try std.testing.expect(found.source == .env);
}

test "A1F-cli15b explicit Windows and POSIX URL semantics" {
    const Row = struct { flavor: docs.Flavor, raw: []const u8, root: []const u8 };
    const rows = [_]Row{
        .{ .flavor = .win32, .raw = "file://HOST/share/Pi%20Package/../pi/", .root = "\\\\host\\share\\pi" },
        .{ .flavor = .win32, .raw = "file:///c|/pi/%2e%2e/pkg", .root = "c:\\pkg" },
        .{ .flavor = .win32, .raw = "file:///C%3A/pkg", .root = "C:\\pkg" },
        .{ .flavor = .win32, .raw = "file:///C:/pi%252Fpkg", .root = "C:\\pi%2Fpkg" },
        .{ .flavor = .posix, .raw = "file://localhost/pi%5Cpkg", .root = "/pi\\pkg" },
        .{ .flavor = .posix, .raw = "file:///pi%00pkg", .root = "/pi\x00pkg" },
        .{ .flavor = .win32, .raw = "file:///C:/pi%00pkg", .root = "C:\\pi\x00pkg" },
        .{ .flavor = .posix, .raw = "file:///pi\t/child/../pkg?ignored#ignored", .root = "/pi/pkg" },
        .{ .flavor = .posix, .raw = "file:///C:/../pkg", .root = "/C:/pkg" },
        .{ .flavor = .posix, .raw = "FILE:///pi", .root = "/fixture/FILE:/pi" },
    };
    for (rows) |row| {
        var found = try locate(std.testing.allocator, row.raw, row.flavor);
        defer found.deinit();
        try std.testing.expectEqualStrings(row.root, found.root);
        const summary = try std.fmt.allocPrint(std.testing.allocator, "source={}; readme={}; docs={}; examples={}", .{
            found.source == .env, std.mem.endsWith(u8, found.readme, "README.md"),
            std.mem.endsWith(u8, found.docs, "docs"), std.mem.endsWith(u8, found.examples, "examples"),
        });
        defer std.testing.allocator.free(summary);
        try (@import("ohsnap"){}).snap(@src(),
            \\[]u8
            \\  "source=true; readme=true; docs=true; examples=true"
        ).expectEqual(summary);
    }
}

fn invalidAllocationCase(alloc: std.mem.Allocator, flavor: docs.Flavor) !void {
    var unexpected = locate(alloc, "file:///C:/bad%FF", flavor) catch |err| switch (err) {
        error.PiPackageDirInvalid => return,
        else => return err,
    };
    unexpected.deinit();
    return error.TestExpectedError;
}

test "A1F-cli15b URL allocation failures unwind and propagate OOM" {
    for ([_][]const u8{ "file:///C:/Pi%20Package", "file://HOST/share/pi" }) |raw|
        try std.testing.checkAllAllocationFailures(std.testing.allocator, allocationCase, .{ raw, docs.Flavor.win32 });
    try std.testing.checkAllAllocationFailures(std.testing.allocator, allocationCase, .{ "file:///pi%20package", docs.Flavor.posix });
    for ([_]docs.Flavor{ .win32, .posix }) |flavor|
        try std.testing.checkAllAllocationFailures(std.testing.allocator, invalidAllocationCase, .{flavor});
}

test "D2 package dir: a root that cannot name a file reads no version from the real file system" {
    // The resolver reads `<root>/package.json` (D2). A NUL in the root has to stop at
    // `canNameFile`: the std file calls panic on such a name in a debug build.
    for ([_]docs.Flavor{ .win32, .posix }) |flavor| {
        const values: PackageEnv = .{ .raw = if (flavor == .win32) "file:///C:/pi%00pkg" else "file:///pi%00pkg" };
        var found = (try docs.findPiDocs(std.testing.allocator, .{ .fs = docs.SysFs.fs(), .flavor = flavor },
            .{ .context = &values, .get_fn = PackageEnv.get }, null,
            if (flavor == .win32) "C:\\fixture" else "/fixture")) orelse return error.TestUnexpectedResult;
        defer found.deinit();
        try std.testing.expect(std.mem.indexOfScalar(u8, found.root, 0) != null);
        try std.testing.expect(found.version == null);
    }
}

test "A1F-cli15b URL boundary failures retain classification" {
    for ([_]docs.Flavor{ .win32, .posix }) |flavor| {
        for ([_][]const u8{ "file:///C:/bad%2Fpart", "file:///C:/bad%FF", "file:///C:/bad%C0%80", "file://user@host/share", "file://host:123/share", "file://xn--bcher-kva/share" }) |raw|
            try std.testing.expectError(error.PiPackageDirInvalid, locate(std.testing.allocator, raw, flavor));
        const oversized = try std.testing.allocator.alloc(u8, (1 << 20) + 1);
        defer std.testing.allocator.free(oversized);
        @memset(oversized, 'a');
        @memcpy(oversized[0..8], "file:///");
        try std.testing.expectError(error.PiPackageDirInvalid, locate(std.testing.allocator, oversized, flavor));
    }
    try std.testing.expectError(error.PiPackageDirInvalid, locate(std.testing.allocator, "file:///pi", .win32));
    try std.testing.expectError(error.PiPackageDirInvalid, locate(std.testing.allocator, "file:///C:/bad%5cpart", .win32));
    try std.testing.expectError(error.PiPackageDirInvalid, locate(std.testing.allocator, "file://host/share", .posix));
}

test "A1F-cli15b malformed URL retains docs-specific classification" {
    const Values = struct {
        raw: []const u8,
        fn get(ctx: ?*const anyopaque, _: []const u8) ?[]const u8 {
            const self: *const @This() = @ptrCast(@alignCast(ctx.?));
            return self.raw;
        }
    };
    for ([_][]const u8{ "file:///C:/bad%", "file:///C:/bad%2fpart", "file://user:pass@host/share" }) |raw| {
        const values: Values = .{ .raw = raw };
        try std.testing.expectError(error.PiPackageDirInvalid, docs.findPiDocs(std.testing.allocator, .{
            .fs = docs.SysFs.fs(),
        }, .{ .context = &values, .get_fn = Values.get }, null, if (@import("builtin").os.tag == .windows) "C:\\fixture" else "/fixture"));
    }
}
