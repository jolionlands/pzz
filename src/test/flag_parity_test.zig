//! The flag-parity contract: the behaviours pi has and pz did not.
//!
//! This file is written so that it also compiles against the tree that
//! predates the flag slice. That makes it the before/after evidence: run it
//! on the old tree and every test fails, run it on the new tree and every
//! test passes. It therefore uses only API that exists in both trees.
const std = @import("std");
const iog = @import("iog");
const args = @import("../app/args.zig");
const cli = @import("../app/cli.zig");
const builtin = @import("../core/tools/builtin.zig");

test "EVIDENCE exclude-tools removes the tool from the run mask" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var cmd = try cli.parse(std.testing.allocator, tmp.dir, &.{"--exclude-tools", "bash"}, .{});
    defer cmd.deinit(std.testing.allocator);

    switch (cmd) {
        .run => |run| try std.testing.expectEqual(@as(u16, 0), run.tool_mask & builtin.mask_bash),
        else => return error.TestUnexpectedResult,
    }
}

test "EVIDENCE no-builtin-tools removes the built-in tools from the run mask" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var cmd = try cli.parse(std.testing.allocator, tmp.dir, &.{"--no-builtin-tools"}, .{});
    defer cmd.deinit(std.testing.allocator);

    switch (cmd) {
        .run => |run| try std.testing.expectEqual(@as(u16, 0), run.tool_mask),
        else => return error.TestUnexpectedResult,
    }
}

test "EVIDENCE append-system-prompt reads a file" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "extra.md", .data = "from the file" });
    const base = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(base);
    const path = try std.fmt.allocPrint(alloc, "{s}{c}extra.md", .{ base, std.fs.path.sep });
    defer alloc.free(path);

    var cmd = try cli.parse(alloc, tmp.dir, &.{ "--append-system-prompt", path }, .{});
    defer cmd.deinit(alloc);

    switch (cmd) {
        .run => |run| {
            const got = run.append_system_prompt orelse return error.TestUnexpectedResult;
            try std.testing.expect(std.mem.indexOf(u8, got, "from the file") != null);
        },
        else => return error.TestUnexpectedResult,
    }
}

test "EVIDENCE append-system-prompt is repeatable" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var cmd = try cli.parse(std.testing.allocator, tmp.dir, &.{ "--append-system-prompt", "one", "--append-system-prompt", "two" }, .{});
    defer cmd.deinit(std.testing.allocator);

    switch (cmd) {
        .run => |run| {
            const got = run.append_system_prompt orelse return error.TestUnexpectedResult;
            try std.testing.expect(std.mem.indexOf(u8, got, "one") != null);
            try std.testing.expect(std.mem.indexOf(u8, got, "two") != null);
        },
        else => return error.TestUnexpectedResult,
    }
}

test "EVIDENCE thinking max is distinct from xhigh" {
    const max = args.parse(&.{"--thinking", "max"}) catch |err| {
        std.debug.print("--thinking max was rejected: {s}\n", .{@errorName(err)});
        return error.TestUnexpectedResult;
    };
    const xhigh = try args.parse(&.{"--thinking", "xhigh"});

    const max_opts = max.thinking.toProviderOpts();
    const xhigh_opts = xhigh.thinking.toProviderOpts();
    try std.testing.expect(max_opts.thinking_budget > xhigh_opts.thinking_budget);
}
