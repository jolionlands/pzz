//! Eligibility for a user-selected directory of HTTP-capable native BMCP binaries.
const std = @import("std");
const hubnames = @import("../names.zig");
const config = @import("config.zig");

pub fn directory(value: ?[]const u8) !?[]const u8 {
    const dir = value orelse return null;
    if (dir.len == 0 or std.mem.eql(u8, dir, "0")) return null;
    if (!std.fs.path.isAbsoluteWindows(dir) or std.fs.path.diskDesignatorWindows(dir).len == 0) return error.SharedMcpDirectoryMustBeAbsolute;
    return dir;
}

fn sameDirectory(left: []const u8, right: []const u8) bool {
    const a = std.mem.trimEnd(u8, left, "/\\");
    const b = std.mem.trimEnd(u8, right, "/\\");
    if (a.len != b.len) return false;
    for (a, b) |x, y| {
        if ((x == '/' or x == '\\') and (y == '/' or y == '\\')) continue;
        if (std.ascii.toLower(x) != std.ascii.toLower(y)) return false;
    }
    return true;
}

pub fn eligible(server: config.ServerConfig, dir: ?[]const u8) bool {
    const root = dir orelse return false;
    if (!server.profile_extension or server.project_scoped or server.isHttp() or
        server.args.len != 0 or server.cwd != null or !std.fs.path.isAbsoluteWindows(server.command)) return false;
    const parent = std.fs.path.dirnameWindows(server.command) orelse return false;
    if (!sameDirectory(parent, root)) return false;
    const filename = std.fs.path.basenameWindows(server.command);
    // These native servers have request-scoped tools or caches of public reference
    // material. A browser context, REPL, thinking chain or open database stays private.
    const supported = [_][]const u8{
        "ai-elements", "arxiv", "ast-grep", "compiler-explorer", "context7", "currency",
        "datetime", "diff-render", "fs", "github", "hn", "huggingface", "markdown-render",
        "package-registry", "rss", "social", "time", "tldr", "weather", "wiki", "zig-docs", "zig-packages",
    };
    for (supported) |name| {
        var buf: [96]u8 = undefined;
        const want = std.fmt.bufPrint(&buf, "{s}{s}.exe", .{ hubnames.real("bmcp-"), name }) catch continue;
        if (std.ascii.eqlIgnoreCase(filename, want)) return true;
    }
    return false;
}

/// The optional PZ-only directory contains independently qualified copies. An
/// absent copy leaves that server on stdio. Connection errors after selection
/// are reported by the manager as for any other configured transport.
pub fn select(arena: std.mem.Allocator, server: config.ServerConfig, dir: []const u8, alternate: ?[]const u8) !?[]const u8 {
    if (!eligible(server, dir)) return null;
    const alt = alternate orelse return server.command;
    const candidate = try std.fs.path.join(arena, &.{ alt, std.fs.path.basenameWindows(server.command) });
    const stat = std.Io.Dir.cwd().statFile(@import("iog").get(), candidate, .{}) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return null,
        else => return err,
    };
    if (stat.kind != .file) return error.InvalidSharedMcpExecutable;
    return candidate;
}

test "shared MCP alternate executable selection preserves unavailable routes on stdio" {
    if (@import("builtin").os.tag != .windows) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const alt = try @import("iog").realpathAlloc(alloc, tmp.dir, ".");
    const server: config.ServerConfig = .{ .name = "clock", .command = "C:/trusted/bmcp-time.exe", .profile_extension = true };
    try std.testing.expect((try select(alloc, server, "C:/trusted", alt)) == null);
    try tmp.dir.writeFile(@import("iog").get(), .{ .sub_path = "bmcp-time.exe", .data = "fixture" });
    try std.testing.expectEqualStrings(server.command, (try select(alloc, server, "C:/trusted", null)).?);
    try std.testing.expectEqualStrings(try std.fs.path.join(alloc, &.{ alt, "bmcp-time.exe" }), (try select(alloc, server, "C:/trusted", alt)).?);
}

test "shared MCP selects only audited profile binaries in the opted-in directory" {
    const dir = try directory("C:/tools/lib/");
    var server = config.ServerConfig{ .name = "papers", .command = "C:\\tools\\lib\\bmcp-arxiv.exe", .profile_extension = true };
    try std.testing.expect(eligible(server, dir));
    try std.testing.expect(!eligible(server, try directory("0")));
    try std.testing.expect(!eligible(server, try directory(null)));
    try std.testing.expectError(error.SharedMcpDirectoryMustBeAbsolute, directory("tools"));
    try std.testing.expectError(error.SharedMcpDirectoryMustBeAbsolute, directory("/tools"));
    try std.testing.expect(!eligible(server, "C:/tools/other"));
    server.args = &.{"--custom"};
    try std.testing.expect(!eligible(server, dir));
    server.args = &.{};
    server.cwd = "C:/elsewhere";
    try std.testing.expect(!eligible(server, dir));
    server.cwd = null;
    server.profile_extension = false;
    try std.testing.expect(!eligible(server, dir));
    server.profile_extension = true;
    server.project_scoped = true;
    try std.testing.expect(!eligible(server, dir));
    server.project_scoped = false;
    server.command = "C:/tools/lib/bmcp-sequentialthinking.exe";
    try std.testing.expect(!eligible(server, dir));
    server.command = "C:/tools/lib/wrapper.exe";
    try std.testing.expect(!eligible(server, dir));
}
