//! Decide when a branch or repository-root command could find a workspace.
const std = @import("std");
const iog = @import("iog");

pub const Candidates = struct {
    git: bool,
    jj: bool,

    pub const all: Candidates = .{ .git = true, .jj = true };

    pub fn detect(cwd: []const u8, env: *const fn ([]const u8) ?[]const u8) Candidates {
        if (!std.fs.path.isAbsolute(cwd)) return all;
        var found: Candidates = .{
            .git = hasEnv(env, &.{ "GIT_DIR", "GIT_WORK_TREE", "GIT_COMMON_DIR" }),
            .jj = hasEnv(env, &.{ "JJ_REPO", "JJ_WORKSPACE_ROOT", "JJ_WORKING_COPY", "JJ_CONFIG" }),
        };
        var current: ?[]const u8 = cwd;
        while (current) |path| {
            if (found.git and found.jj) break;
            var dir = std.Io.Dir.openDirAbsolute(iog.get(), path, .{}) catch return all;
            defer dir.close(iog.get());
            // .git can be a gitfile in a linked worktree. Bare repositories
            // have a HEAD at their root. Git still decides if either is valid.
            found.include(dir);
            current = std.fs.path.dirname(path);
        }
        return found;
    }

    fn include(self: *Candidates, dir: std.Io.Dir) void {
        if (!self.git) self.git = couldExist(dir, ".git") or couldExist(dir, "HEAD");
        if (!self.jj) self.jj = couldExist(dir, ".jj");
    }

    fn hasEnv(env: *const fn ([]const u8) ?[]const u8, names: []const []const u8) bool {
        for (names) |name| if (env(name) != null) return true;
        return false;
    }

    fn couldExist(dir: std.Io.Dir, name: []const u8) bool {
        dir.access(iog.get(), name, .{}) catch |err| switch (err) {
            error.FileNotFound => return false,
            else => return true,
        };
        return true;
    }
};

test "startup VCS discovers nested worktrees and bare repositories and defers overrides and uncertain paths" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(iog.get(), "outer/inner/deep");
    const cwd = try iog.realpathAlloc(a, tmp.dir, "outer/inner/deep");
    defer a.free(cwd);
    const Env = struct {
        fn empty(_: []const u8) ?[]const u8 {
            return null;
        }
        fn overridden(name: []const u8) ?[]const u8 {
            if (std.mem.eql(u8, name, "GIT_DIR") or std.mem.eql(u8, name, "JJ_REPO")) return "elsewhere";
            return null;
        }
    };
    var empty: Candidates = .{ .git = false, .jj = false };
    empty.include(tmp.dir);
    try std.testing.expect(!empty.git and !empty.jj);
    const unknown = Candidates.detect("relative", Env.empty);
    try std.testing.expect(unknown.git and unknown.jj);
    const overridden = Candidates.detect(cwd, Env.overridden);
    try std.testing.expect(overridden.git and overridden.jj);
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "outer/inner/.git", .data = "gitdir: elsewhere" });
    try std.testing.expect(Candidates.detect(cwd, Env.empty).git);
    try tmp.dir.createDir(iog.get(), "outer/.jj", .default_dir);
    const nested = Candidates.detect(cwd, Env.empty);
    try std.testing.expect(nested.git and nested.jj);
    try tmp.dir.deleteFile(iog.get(), "outer/inner/.git");
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "outer/HEAD", .data = "ref: refs/heads/trunk\n" });
    var bare = try tmp.dir.openDir(iog.get(), "outer", .{});
    defer bare.close(iog.get());
    empty.include(bare);
    try std.testing.expect(empty.git);
}
