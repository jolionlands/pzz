//! Tests for the context file discovery: the `CLAUDE.md` of a directory, the
//! `AGENTS.override.md` that replaces it, and the `SYSTEM.md` and the
//! `APPEND_SYSTEM.md` of a run.

const std = @import("std");
const iog = @import("iog");
const context = @import("context.zig");
const path_guard = @import("tools/path_guard.zig");

const testing = std.testing;

/// True when `haystack` holds `needle`.
fn holds(haystack: []const u8, needle: []const u8) bool {
    return std.mem.indexOf(u8, haystack, needle) != null;
}

test "CTX-02 a directory with CLAUDE.md contributes it" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "CLAUDE.md", .data = "claude context" });

    var cwd = try path_guard.CwdGuard.enter(tmp.dir);
    defer cwd.deinit();

    const got = (try context.load(testing.allocator, null)) orelse return error.TestUnexpectedResult;
    defer testing.allocator.free(got);
    try testing.expect(holds(got, "claude context"));
}

test "CTX-02 AGENTS.md wins over CLAUDE.md in the same directory" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "AGENTS.md", .data = "agents context" });
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "CLAUDE.md", .data = "claude context" });

    var cwd = try path_guard.CwdGuard.enter(tmp.dir);
    defer cwd.deinit();

    const got = (try context.load(testing.allocator, null)) orelse return error.TestUnexpectedResult;
    defer testing.allocator.free(got);
    try testing.expect(holds(got, "agents context"));
    try testing.expect(!holds(got, "claude context"));
}

test "CTX2-01 AGENTS.override.md replaces the context of its own directory" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "AGENTS.md", .data = "agents context" });
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "CLAUDE.md", .data = "claude context" });
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "AGENTS.override.md", .data = "override context" });

    var cwd = try path_guard.CwdGuard.enter(tmp.dir);
    defer cwd.deinit();

    const got = (try context.load(testing.allocator, null)) orelse return error.TestUnexpectedResult;
    defer testing.allocator.free(got);
    try testing.expect(holds(got, "override context"));
    try testing.expect(!holds(got, "agents context"));
    try testing.expect(!holds(got, "claude context"));
}

test "CTX2-01 an override leaves the other directories of the walk alone" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    // The global directory of the run is the `.pz` of the home, which is
    // the directory of the test here.
    try tmp.dir.createDirPath(iog.get(), ".pz");
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = ".pz/AGENTS.md", .data = "global context" });
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "AGENTS.md", .data = "project agents" });
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "AGENTS.override.md", .data = "project override" });

    var cwd = try path_guard.CwdGuard.enter(tmp.dir);
    defer cwd.deinit();

    const home = try iog.cwdAlloc(testing.allocator);
    defer testing.allocator.free(home);

    const got = (try context.load(testing.allocator, home)) orelse return error.TestUnexpectedResult;
    defer testing.allocator.free(got);
    try testing.expect(holds(got, "global context"));
    try testing.expect(holds(got, "project override"));
    try testing.expect(!holds(got, "project agents"));
}

test "CTX-03 the SYSTEM.md of the project is found" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(iog.get(), ".pz");
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = ".pz/SYSTEM.md", .data = "system prompt" });

    var cwd = try path_guard.CwdGuard.enter(tmp.dir);
    defer cwd.deinit();

    var files = try context.loadSystemFiles(testing.allocator, null, .{});
    defer files.deinit(testing.allocator);
    try testing.expectEqualStrings("system prompt", files.replace orelse return error.TestUnexpectedResult);
    try testing.expect(files.append == null);
}

test "CTX-03 the SYSTEM.md of the home is the fallback" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(iog.get(), ".pz");
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = ".pz/SYSTEM.md", .data = "global system" });

    var cwd = try path_guard.CwdGuard.enter(tmp.dir);
    defer cwd.deinit();

    const home = try iog.cwdAlloc(testing.allocator);
    defer testing.allocator.free(home);

    var files = try context.loadSystemFiles(testing.allocator, home, .{});
    defer files.deinit(testing.allocator);
    try testing.expectEqualStrings("global system", files.replace orelse return error.TestUnexpectedResult);
}

test "CTX-03 the project wins over the home" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(iog.get(), ".pz");
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = ".pz/SYSTEM.md", .data = "project system" });
    // The home of the run is a directory of its own, so the two do not
    // fight over the same `.pz`.
    try tmp.dir.createDirPath(iog.get(), "home");
    try tmp.dir.createDirPath(iog.get(), "home/.pz");
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "home/.pz/SYSTEM.md", .data = "global system" });

    var cwd = try path_guard.CwdGuard.enter(tmp.dir);
    defer cwd.deinit();

    const base = try iog.cwdAlloc(testing.allocator);
    defer testing.allocator.free(base);
    const home = try std.fs.path.join(testing.allocator, &.{ base, "home" });
    defer testing.allocator.free(home);

    var files = try context.loadSystemFiles(testing.allocator, home, .{});
    defer files.deinit(testing.allocator);
    try testing.expectEqualStrings("project system", files.replace orelse return error.TestUnexpectedResult);
}

test "CTX-04 the APPEND_SYSTEM.md of the project is found" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(iog.get(), ".pz");
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = ".pz/APPEND_SYSTEM.md", .data = "appended" });

    var cwd = try path_guard.CwdGuard.enter(tmp.dir);
    defer cwd.deinit();

    var files = try context.loadSystemFiles(testing.allocator, null, .{});
    defer files.deinit(testing.allocator);
    try testing.expectEqualStrings("appended", files.append orelse return error.TestUnexpectedResult);
    try testing.expect(files.replace == null);
}

test "CTX-03 the policy lock refuses the system prompt files" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(iog.get(), ".pz");
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = ".pz/SYSTEM.md", .data = "system prompt" });

    var cwd = try path_guard.CwdGuard.enter(tmp.dir);
    defer cwd.deinit();

    try testing.expectError(
        error.PolicyLockedSystemPrompt,
        context.loadSystemFiles(testing.allocator, null, .{ .system_prompt_locked = true }),
    );
}

test "CTX-04 the policy lock refuses the append file" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(iog.get(), ".pz");
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = ".pz/APPEND_SYSTEM.md", .data = "appended" });

    var cwd = try path_guard.CwdGuard.enter(tmp.dir);
    defer cwd.deinit();

    try testing.expectError(
        error.PolicyLockedSystemPrompt,
        context.loadSystemFiles(testing.allocator, null, .{ .system_prompt_locked = true }),
    );
}

test "CTX-03 an untrusted project has no system prompt of its own" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(iog.get(), ".pz");
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = ".pz/SYSTEM.md", .data = "system prompt" });

    var cwd = try path_guard.CwdGuard.enter(tmp.dir);
    defer cwd.deinit();

    var files = try context.loadSystemFiles(testing.allocator, null, .{ .project_trusted = false });
    defer files.deinit(testing.allocator);
    try testing.expect(files.replace == null);
}
