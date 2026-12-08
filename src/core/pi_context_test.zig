//! CORE-A1 replay and unit tests for Pi context discovery (`pi_context.zig`).
//!
//! The eight discoveries come from `pi_prompt_reference.json` (system_prompt_oracle.mjs
//! run against the installed `dist/core/resource-loader.js` on Windows). The oracle tree
//! is rebuilt in memory with its exact Windows paths, so the walk to the drive root,
//! case-insensitive candidate spelling, BOM stripping, directory skipping and linked
//! worktree shadowing are replayed without touching the real file system (an ancestor
//! walk below the owner's home would read the owner's own AGENTS.md files).
//!
//! The `PI140-P10-*` tests add the Pi 1.4.0 linked-worktree fix (audit A.5): the shadow
//! comparison uses the directory's real path, so a worktree `AGENTS.md` that links into
//! the main repository is kept instead of being dropped as the shadowed file.
const std = @import("std");
const iog = @import("iog");
const pc = @import("pi_context.zig");
const symlink = @import("testutil/symlink.zig");

const Allocator = std.mem.Allocator;
const Value = std.json.Value;

const reference = @embedFile("pi_prompt_reference.json");

const MemFs = struct {
    const Entry = struct {
        path: []const u8,
        dir: bool = false,
        content: []const u8 = "",
        unreadable: bool = false,
        /// A symlink: the absolute, already normalized path it points at (what the real
        /// adapter gets from `realpath`). `kind` and `read` follow it like the OS does.
        link: ?[]const u8 = null,
    };

    entries: []const Entry,
    ci: bool,
    sep: u8,

    fn fs(self: *MemFs) pc.Fs {
        return .{ .context = self, .kind_fn = kind, .read_fn = read, .real_fn = real };
    }

    fn same(self: *const MemFs, a: []const u8, b: []const u8) bool {
        return if (self.ci) std.ascii.eqlIgnoreCase(a, b) else std.mem.eql(u8, a, b);
    }

    fn entryAt(self: *const MemFs, path: []const u8) ?Entry {
        for (self.entries) |entry| if (self.same(entry.path, path)) return entry;
        return null;
    }

    /// The entry at `path` with symlinks followed; null bounds a link cycle.
    fn find(self: *const MemFs, path: []const u8) ?Entry {
        var current = path;
        var hops: u8 = 0;
        while (hops < 8) : (hops += 1) {
            const entry = self.entryAt(current) orelse return null;
            current = entry.link orelse return entry;
        }
        return null;
    }

    fn kindOf(self: *const MemFs, path: []const u8) pc.PathKind {
        if (self.find(path)) |entry| return if (entry.dir) .dir else .file;
        for (self.entries) |entry| {
            if (entry.path.len > path.len and self.same(entry.path[0..path.len], path) and
                (path[path.len - 1] == self.sep or entry.path[path.len] == self.sep)) return .dir;
        }
        return .none;
    }

    fn kind(context: *anyopaque, path: []const u8) pc.PathKind {
        const self: *MemFs = @ptrCast(@alignCast(context));
        return self.kindOf(path);
    }

    fn read(context: *anyopaque, alloc: Allocator, path: []const u8, max: usize) pc.ReadError![]u8 {
        const self: *MemFs = @ptrCast(@alignCast(context));
        const entry = self.find(path) orelse return error.Unreadable;
        if (entry.dir or entry.unreadable) return error.Unreadable;
        if (entry.content.len > max) return error.TooLarge;
        return alloc.dupe(u8, entry.content);
    }

    fn real(context: *anyopaque, alloc: Allocator, path: []const u8) Allocator.Error!?[]u8 {
        const self: *MemFs = @ptrCast(@alignCast(context));
        if (self.kindOf(path) == .none) return null;
        // The canonical path of a symlink is its target's; anything else is itself.
        var current = path;
        var hops: u8 = 0;
        while (hops < 8) : (hops += 1) {
            const entry = self.entryAt(current) orelse return try alloc.dupe(u8, path);
            const target = entry.link orelse return try alloc.dupe(u8, current);
            current = target;
        }
        return try alloc.dupe(u8, current);
    }
};

/// The value of an optional result of the code under test; a missing one fails the test.
fn need(value: anytype) !@typeInfo(@TypeOf(value)).optional.child {
    return value orelse error.TestUnexpectedResult;
}

fn wantStr(expected: []const u8, actual: ?[]const u8) !void {
    const text = actual orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings(expected, text);
}

const R = "C:\\tmp\\pzwf\\sysprompt-oracle-r1";

/// The tree system_prompt_oracle.mjs wrote under the fixture root.
const oracle_entries = [_]MemFs.Entry{
    .{ .path = R ++ "\\agent\\AGENTS.md", .content = "AGENT-DIR" },
    .{ .path = R ++ "\\AGENTS.md", .content = "ROOT-AGENTS" },
    .{ .path = R ++ "\\a\\CLAUDE.MD", .content = "A-CLAUDE-UPPER" },
    .{ .path = R ++ "\\a\\b\\AGENTS.override.md", .content = "B-OVERRIDE" },
    .{ .path = R ++ "\\a\\b\\AGENTS.md", .content = "B-AGENTS-SHADOWED" },
    .{ .path = R ++ "\\a\\b\\c\\AGENTS.MD", .content = "\u{feff}C-UPPER-BOM" },
    .{ .path = R ++ "\\a\\b\\c\\d\\AGENTS.md", .dir = true },
    .{ .path = R ++ "\\a\\b\\c\\d\\CLAUDE.md", .content = "D-CLAUDE-AFTER-DIR" },
    .{ .path = R ++ "\\repo\\.git\\HEAD", .content = "ref: refs/heads/main\n" },
    .{ .path = R ++ "\\repo\\AGENTS.md", .content = "MAIN-REPO" },
    .{ .path = R ++ "\\repo\\.git\\worktrees\\wt\\commondir", .content = "../..\n" },
    .{ .path = R ++ "\\repo\\.git\\worktrees\\wt\\HEAD", .content = "ref: refs/heads/wt\n" },
    .{ .path = R ++ "\\repo\\wt\\.git", .content = "gitdir: " ++ R ++ "\\repo\\.git\\worktrees\\wt\n" },
    .{ .path = R ++ "\\repo\\wt\\AGENTS.md", .content = "WORKTREE" },
    .{ .path = R ++ "\\repo\\wt\\sub\\CLAUDE.md", .content = "WT-SUB" },
};

test "CA1C replay: the eight oracle context discoveries" {
    const alloc = std.testing.allocator;
    var parsed = try std.json.parseFromSlice(Value, alloc, reference, .{});
    defer parsed.deinit();
    const root = parsed.value.object;
    try std.testing.expectEqualStrings(R, root.get("fixtureRoot").?.string);
    const cases = root.get("discoveries").?.array.items;
    // Pinned: a regenerated oracle with another count must be reviewed, not absorbed.
    try std.testing.expectEqual(@as(usize, 8), cases.len);
    var mem = MemFs{ .entries = &oracle_entries, .ci = true, .sep = '\\' };
    const ctx: pc.Ctx = .{ .fs = mem.fs(), .flavor = .win32 };
    for (cases) |case| {
        const cwd = case.object.get("cwd").?.string;
        var loaded = try pc.loadContextFiles(alloc, ctx, cwd, case.object.get("agentDir").?.string);
        defer loaded.deinit();
        const want = case.object.get("files").?.array.items;
        std.testing.expectEqual(want.len, loaded.files.len) catch |err| {
            std.debug.print("oracle cwd: {s}\n", .{cwd});
            return err;
        };
        for (want, loaded.files) |expected, got| {
            std.testing.expectEqualStrings(expected.object.get("path").?.string, got.path) catch |err| {
                std.debug.print("oracle cwd: {s}\n", .{cwd});
                return err;
            };
            try std.testing.expectEqualStrings(expected.object.get("content").?.string, got.content);
        }
        try std.testing.expectEqual(@as(usize, 0), loaded.warnings.len);
    }
}

test "CA1C candidates: a case-sensitive file system reports the spelling that exists" {
    const alloc = std.testing.allocator;
    const entries = [_]MemFs.Entry{
        .{ .path = "/p/AGENTS.MD", .content = "upper" },
        .{ .path = "/p/CLAUDE.md", .content = "claude" },
        .{ .path = "/q/CLAUDE.MD", .content = "claude-upper" },
    };
    var mem = MemFs{ .entries = &entries, .ci = false, .sep = '/' };
    const ctx: pc.Ctx = .{ .fs = mem.fs(), .flavor = .posix };
    var warnings: std.ArrayList([]const u8) = .empty;
    defer warnings.deinit(alloc);
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const p = try need(try pc.loadFromDir(arena.allocator(), ctx, "/p", &warnings));
    try std.testing.expectEqualStrings("/p/AGENTS.MD", p.path);
    try std.testing.expectEqualStrings("upper", p.content);
    const q = try need(try pc.loadFromDir(arena.allocator(), ctx, "/q", &warnings));
    try std.testing.expectEqualStrings("/q/CLAUDE.MD", q.path);
    try std.testing.expect((try pc.loadFromDir(arena.allocator(), ctx, "/missing", &warnings)) == null);
}

test "CA1C candidates: an unreadable file is a warning and the next candidate is tried" {
    const alloc = std.testing.allocator;
    const entries = [_]MemFs.Entry{
        .{ .path = "C:\\w\\AGENTS.md", .unreadable = true },
        .{ .path = "C:\\w\\CLAUDE.md", .content = "fallback" },
    };
    var mem = MemFs{ .entries = &entries, .ci = true, .sep = '\\' };
    const ctx: pc.Ctx = .{ .fs = mem.fs(), .flavor = .win32 };
    var loaded = try pc.loadContextFiles(alloc, ctx, "C:\\w", "C:\\agent");
    defer loaded.deinit();
    try std.testing.expectEqual(@as(usize, 1), loaded.files.len);
    try std.testing.expectEqualStrings("C:\\w\\CLAUDE.md", loaded.files[0].path);
    // On a case-insensitive file system the `AGENTS.MD` candidate is the same unreadable
    // file, so Pi reports it twice too.
    try std.testing.expectEqual(@as(usize, 2), loaded.warnings.len);
    try std.testing.expectEqualStrings("Warning: Could not read C:\\w\\AGENTS.md: unreadable", loaded.warnings[0]);
    try std.testing.expectEqualStrings("Warning: Could not read C:\\w\\AGENTS.MD: unreadable", loaded.warnings[1]);
}

test "CA1C paths: win32 resolve, dirname and join" {
    const alloc = std.testing.allocator;
    const Row = struct { input: []const u8, want: []const u8 };
    const rows = [_]Row{
        .{ .input = "C:/tmp//x/./y/../z/", .want = "C:\\tmp\\x\\z" },
        .{ .input = "c:\\", .want = "c:\\" },
        .{ .input = "C:\\a\\..\\..\\b", .want = "C:\\b" },
        .{ .input = "\\\\srv\\share\\a\\..\\b", .want = "\\\\srv\\share\\b" },
        .{ .input = "C:", .want = "C:\\" },
    };
    for (rows) |row| {
        const got = try pc.normalize(alloc, .win32, row.input);
        defer alloc.free(got);
        try std.testing.expectEqualStrings(row.want, got);
    }
    try std.testing.expectError(error.InvalidPath, pc.normalize(alloc, .win32, "a\\b"));
    try std.testing.expectError(error.InvalidPath, pc.normalize(alloc, .win32, ""));
    const posix = try pc.normalize(alloc, .posix, "/a//b/../c/");
    defer alloc.free(posix);
    try std.testing.expectEqualStrings("/a/c", posix);

    try std.testing.expectEqualStrings("C:\\a", pc.dirname(.win32, "C:\\a\\b"));
    try std.testing.expectEqualStrings("C:\\", pc.dirname(.win32, "C:\\a"));
    try std.testing.expectEqualStrings("C:\\", pc.dirname(.win32, "C:\\"));
    try std.testing.expectEqualStrings("\\\\srv\\share\\", pc.dirname(.win32, "\\\\srv\\share\\a"));
    try std.testing.expectEqualStrings("/a", pc.dirname(.posix, "/a/b"));
    try std.testing.expectEqualStrings("/", pc.dirname(.posix, "/a"));
    try std.testing.expectEqualStrings("/", pc.dirname(.posix, "/"));

    const root_join = try pc.join(alloc, .win32, "C:\\", "x");
    defer alloc.free(root_join);
    try std.testing.expectEqualStrings("C:\\x", root_join);
    const nested = try pc.join(alloc, .win32, "C:\\a", "x");
    defer alloc.free(nested);
    try std.testing.expectEqualStrings("C:\\a\\x", nested);

    for ([_][2][]const u8{
        .{ "\\\\?\\C:\\x", "C:\\x" },
        .{ "\\\\?\\UNC\\srv\\share\\x", "\\\\srv\\share\\x" },
        .{ "C:\\x", "C:\\x" },
        .{ "\\\\srv\\share\\x", "\\\\srv\\share\\x" },
    }) |row| {
        const got = try pc.stripVerbatimAlloc(alloc, row[0]);
        defer alloc.free(got);
        try std.testing.expectEqualStrings(row[1], got);
    }
}

test "CA1C decoding: invalid UTF-8 becomes U+FFFD like Node and the BOM goes" {
    const alloc = std.testing.allocator;
    const Row = struct { input: []const u8, want: []const u8 };
    const rows = [_]Row{
        .{ .input = "plain ✓", .want = "plain ✓" },
        .{ .input = "a\xffb", .want = "a\u{fffd}b" },
        .{ .input = "\xe2\x82", .want = "\u{fffd}" },
        .{ .input = "\xf0\x9f\x98", .want = "\u{fffd}" },
        .{ .input = "a\xc3(b", .want = "a\u{fffd}(b" },
        .{ .input = "\xed\xa0\x80", .want = "\u{fffd}\u{fffd}\u{fffd}" },
        .{ .input = "\xc0\x80", .want = "\u{fffd}\u{fffd}" },
        .{ .input = "\xf4\x90\x80\x80", .want = "\u{fffd}\u{fffd}\u{fffd}\u{fffd}" },
        .{ .input = "\xef\xbb\xbfbom", .want = "\xef\xbb\xbfbom" },
    };
    for (rows) |row| {
        const got = try pc.decodeLossy(alloc, row.input);
        defer alloc.free(got);
        try std.testing.expectEqualStrings(row.want, got);
    }
}

fn tmpRoot(alloc: Allocator, tmp: anytype) ![]u8 {
    const raw = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(raw);
    return pc.stripVerbatimAlloc(alloc, raw);
}

test "CA1C real file system: candidate order, BOM, directory skipping and canonical paths" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try iog.makePath(tmp.dir, "one");
    try iog.makePath(tmp.dir, "two/AGENTS.md");
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "one/AGENTS.md", .data = "\xef\xbb\xbfONE-AGENTS" });
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "one/CLAUDE.md", .data = "ONE-CLAUDE" });
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "two/CLAUDE.md", .data = "TWO-CLAUDE" });
    const root = try tmpRoot(alloc, tmp);
    defer alloc.free(root);
    const ctx: pc.Ctx = .{ .fs = pc.SysFs.fs() };
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    var warnings: std.ArrayList([]const u8) = .empty;
    defer warnings.deinit(alloc);

    const one_dir = try std.fs.path.join(alloc, &.{ root, "one" });
    defer alloc.free(one_dir);
    const one = try need(try pc.loadFromDir(arena.allocator(), ctx, one_dir, &warnings));
    try std.testing.expectEqualStrings("ONE-AGENTS", one.content);
    const one_path = try std.fs.path.join(alloc, &.{ root, "one", "AGENTS.md" });
    defer alloc.free(one_path);
    try std.testing.expectEqualStrings(one_path, one.path);

    const two_dir = try std.fs.path.join(alloc, &.{ root, "two" });
    defer alloc.free(two_dir);
    const two = try need(try pc.loadFromDir(arena.allocator(), ctx, two_dir, &warnings));
    try std.testing.expectEqualStrings("TWO-CLAUDE", two.content);

    const missing = try std.fs.path.join(alloc, &.{ root, "absent" });
    defer alloc.free(missing);
    try std.testing.expect((try pc.loadFromDir(arena.allocator(), ctx, missing, &warnings)) == null);
    try std.testing.expectEqual(@as(usize, 0), warnings.items.len);

    // The file system adapter itself.
    try std.testing.expectEqual(pc.PathKind.dir, ctx.fs.kind_fn(ctx.fs.context, one_dir));
    try std.testing.expectEqual(pc.PathKind.file, ctx.fs.kind_fn(ctx.fs.context, one_path));
    try std.testing.expectEqual(pc.PathKind.none, ctx.fs.kind_fn(ctx.fs.context, missing));
    const bytes = try ctx.fs.read_fn(ctx.fs.context, alloc, one_path, 1024);
    defer alloc.free(bytes);
    try std.testing.expectEqualStrings("\xef\xbb\xbfONE-AGENTS", bytes);
    try std.testing.expectError(error.TooLarge, ctx.fs.read_fn(ctx.fs.context, alloc, one_path, 4));
    const canonical = try need(try ctx.fs.real_fn(ctx.fs.context, alloc, one_dir));
    defer alloc.free(canonical);
    try std.testing.expectEqualStrings(one_dir, canonical);
    try std.testing.expect((try ctx.fs.real_fn(ctx.fs.context, alloc, missing)) == null);
}

// A nested linked worktree: `wt` lives inside its main repository `p`, `.git` is a
// `gitdir:` file whose `commondir` points at the main repo's `.git`. The worktree's own
// context file is a symlink into the main repo, the shape `git worktree add` and a
// hand-made link both produce.
const worktree_link_entries = [_]MemFs.Entry{
    .{ .path = "/p/.git/HEAD", .content = "ref: refs/heads/main\n" },
    .{ .path = "/p/AGENTS.md", .content = "MAIN-REPO" },
    .{ .path = "/p/.git/worktrees/wt/commondir", .content = "../..\n" },
    .{ .path = "/p/.git/worktrees/wt/HEAD", .content = "ref: refs/heads/wt\n" },
    .{ .path = "/p/wt/.git", .content = "gitdir: /p/.git/worktrees/wt\n" },
    .{ .path = "/p/wt/AGENTS.md", .link = "/p/AGENTS.md" },
};

/// The same tree with a real copy of the worktree's own context file.
const worktree_plain_entries = [_]MemFs.Entry{
    .{ .path = "/p/.git/HEAD", .content = "ref: refs/heads/main\n" },
    .{ .path = "/p/AGENTS.md", .content = "MAIN-REPO" },
    .{ .path = "/p/.git/worktrees/wt/commondir", .content = "../..\n" },
    .{ .path = "/p/.git/worktrees/wt/HEAD", .content = "ref: refs/heads/wt\n" },
    .{ .path = "/p/wt/.git", .content = "gitdir: /p/.git/worktrees/wt\n" },
    .{ .path = "/p/wt/AGENTS.md", .content = "WORKTREE" },
};

test "PI140-P10-worktree-agents-symlink: a linked worktree copy is kept, the shadowed one is dropped" {
    const alloc = std.testing.allocator;
    var mem = MemFs{ .entries = &worktree_link_entries, .ci = false, .sep = '/' };
    const ctx: pc.Ctx = .{ .fs = mem.fs(), .flavor = .posix };
    var loaded = try pc.loadContextFiles(alloc, ctx, "/p/wt", "/p/agent");
    defer loaded.deinit();
    // Pi 1.4.0 compares `join(canonicalizePath(currentDir), basename(file.path))`, the
    // directory's real path rather than the file's: the worktree's link is its own copy and
    // survives, while the main repository's file, reached from `/p`, is still dropped.
    try std.testing.expectEqual(@as(usize, 1), loaded.files.len);
    try std.testing.expectEqualStrings("/p/wt/AGENTS.md", loaded.files[0].path);
    try std.testing.expectEqualStrings("MAIN-REPO", loaded.files[0].content);
    for (loaded.files) |file| try std.testing.expect(!std.mem.eql(u8, "/p/AGENTS.md", file.path));
    try std.testing.expectEqual(@as(usize, 0), loaded.warnings.len);

    // Control: without the link the same walk keeps the worktree's copy and drops the main
    // repository's, so the two assertions above are not vacuous.
    var plain_mem = MemFs{ .entries = &worktree_plain_entries, .ci = false, .sep = '/' };
    const plain_ctx: pc.Ctx = .{ .fs = plain_mem.fs(), .flavor = .posix };
    var plain = try pc.loadContextFiles(alloc, plain_ctx, "/p/wt", "/p/agent");
    defer plain.deinit();
    try std.testing.expectEqual(@as(usize, 1), plain.files.len);
    try std.testing.expectEqualStrings("/p/wt/AGENTS.md", plain.files[0].path);
    try std.testing.expectEqualStrings("WORKTREE", plain.files[0].content);
    for (plain.files) |file| try std.testing.expect(!std.mem.eql(u8, "/p/AGENTS.md", file.path));
}

test "PI140-P10-worktree-agents-symlink-real-fs: the same fix through SysFs and realpath" {
    if (@import("builtin").os.tag == .wasi) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try iog.makePath(tmp.dir, "p/.git/worktrees/wt");
    try iog.makePath(tmp.dir, "p/wt");
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "p/.git/HEAD", .data = "ref: refs/heads/main\n" });
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "p/.git/worktrees/wt/commondir", .data = "../..\n" });
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "p/.git/worktrees/wt/HEAD", .data = "ref: refs/heads/wt\n" });
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "p/AGENTS.md", .data = "MAIN-REPO" });
    // Creating a symlink needs SeCreateSymbolicLinkPrivilege or Developer Mode on Windows.
    try symlink.createFile(tmp.dir, "../AGENTS.md", "p/wt/AGENTS.md");
    const root = try tmpRoot(alloc, tmp);
    defer alloc.free(root);
    const wt_dir = try std.fs.path.join(alloc, &.{ root, "p", "wt" });
    defer alloc.free(wt_dir);
    const wt_agents = try std.fs.path.join(alloc, &.{ wt_dir, "AGENTS.md" });
    defer alloc.free(wt_agents);
    const main_agents = try std.fs.path.join(alloc, &.{ root, "p", "AGENTS.md" });
    defer alloc.free(main_agents);
    const git_dir = try std.fs.path.join(alloc, &.{ root, "p", ".git", "worktrees", "wt" });
    defer alloc.free(git_dir);
    const gitdir_line = try std.fmt.allocPrint(alloc, "gitdir: {s}\n", .{git_dir});
    defer alloc.free(gitdir_line);
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "p/wt/.git", .data = gitdir_line });

    const agent_dir = try std.fs.path.join(alloc, &.{ root, "agent" });
    defer alloc.free(agent_dir);
    const ctx: pc.Ctx = .{ .fs = pc.SysFs.fs() };
    var loaded = try pc.loadContextFiles(alloc, ctx, wt_dir, agent_dir);
    defer loaded.deinit();
    var kept = false;
    for (loaded.files) |file| {
        try std.testing.expect(!std.mem.eql(u8, main_agents, file.path));
        if (std.mem.eql(u8, wt_agents, file.path)) {
            try std.testing.expectEqualStrings("MAIN-REPO", file.content);
            kept = true;
        }
    }
    try std.testing.expect(kept);
}

const prompt_entries = [_]MemFs.Entry{
    .{ .path = "C:\\w\\proj\\.pi\\SYSTEM.md", .content = "PROJECT-SYS" },
    .{ .path = "C:\\w\\agent\\SYSTEM.md", .content = "\u{feff}GLOBAL-SYS" },
    .{ .path = "C:\\w\\agent\\APPEND_SYSTEM.md", .content = "GLOBAL-APP" },
    .{ .path = "C:\\w\\empty.md", .content = "" },
    .{ .path = "C:\\w\\other\\SYSTEM.md", .content = "" },
};

fn promptCtx(mem: *MemFs) pc.Ctx {
    return .{ .fs = mem.fs(), .flavor = .win32 };
}

test "CA1C prompts: SYSTEM.md and APPEND_SYSTEM.md come from a trusted project, else the profile" {
    const alloc = std.testing.allocator;
    var mem = MemFs{ .entries = &prompt_entries, .ci = true, .sep = '\\' };
    var trusted = try pc.resolvePrompts(alloc, promptCtx(&mem), "C:\\w\\proj", "C:\\w\\agent", .{ .trusted = true });
    defer trusted.deinit();
    try wantStr("PROJECT-SYS", trusted.custom_prompt);
    // The project has no APPEND_SYSTEM.md: the profile's file is the fallback.
    try wantStr("GLOBAL-APP", trusted.append_system_prompt);

    var untrusted = try pc.resolvePrompts(alloc, promptCtx(&mem), "C:\\w\\proj", "C:\\w\\agent", .{ .trusted = false });
    defer untrusted.deinit();
    // The BOM of the profile file is stripped.
    try wantStr("GLOBAL-SYS", untrusted.custom_prompt);
    try wantStr("GLOBAL-APP", untrusted.append_system_prompt);

    var none = try pc.resolvePrompts(alloc, promptCtx(&mem), "C:\\w\\proj", "C:\\w\\nowhere", .{ .trusted = false });
    defer none.deinit();
    try std.testing.expect(none.custom_prompt == null);
    try std.testing.expect(none.append_system_prompt == null);
}

test "CA1C prompts: flags are a file or the text itself, appends join with a blank line" {
    const alloc = std.testing.allocator;
    var mem = MemFs{ .entries = &prompt_entries, .ci = true, .sep = '\\' };
    const ctx = promptCtx(&mem);

    var text = try pc.resolvePrompts(alloc, ctx, "C:\\w\\proj", "C:\\w\\agent", .{
        .system_prompt = "You are a pirate.\nArr.",
        .append_system_prompts = &.{ "C:\\w\\agent\\APPEND_SYSTEM.md", "plain text" },
        .trusted = true,
    });
    defer text.deinit();
    // The flag replaces the discovered SYSTEM.md; the appends replace APPEND_SYSTEM.md.
    try wantStr("You are a pirate.\nArr.", text.custom_prompt);
    try wantStr("GLOBAL-APP\n\nplain text", text.append_system_prompt);

    var file = try pc.resolvePrompts(alloc, ctx, "C:\\w\\proj", "C:\\w\\agent", .{ .system_prompt = "C:\\w\\agent\\SYSTEM.md" });
    defer file.deinit();
    try wantStr("GLOBAL-SYS", file.custom_prompt);

    // An empty flag value is not nullish in Pi: it suppresses the discovered file.
    var empty_flags = try pc.resolvePrompts(alloc, ctx, "C:\\w\\proj", "C:\\w\\agent", .{
        .system_prompt = "",
        .append_system_prompts = &.{""},
        .trusted = true,
    });
    defer empty_flags.deinit();
    try std.testing.expect(empty_flags.custom_prompt == null);
    try std.testing.expect(empty_flags.append_system_prompt == null);

    // An empty file counts as an entry: the blank line before the next one stays.
    var kept = try pc.resolvePrompts(alloc, ctx, "C:\\w\\proj", "C:\\w\\agent", .{
        .append_system_prompts = &.{ "C:\\w\\empty.md", "x" },
    });
    defer kept.deinit();
    try wantStr("\n\nx", kept.append_system_prompt);

    // A discovered SYSTEM.md with no text is an empty custom prompt (absent to the builder).
    var blank = try pc.resolvePrompts(alloc, ctx, "C:\\w\\other", "C:\\w\\other", .{});
    defer blank.deinit();
    try wantStr("", blank.custom_prompt);
}

test "CA1C prompts: a path that exists but cannot be read is an error, not the path text" {
    const alloc = std.testing.allocator;
    var mem = MemFs{ .entries = &prompt_entries, .ci = true, .sep = '\\' };
    try std.testing.expectError(error.PromptFileUnreadable, pc.resolvePrompts(alloc, promptCtx(&mem), "C:\\w\\proj", "C:\\w\\agent", .{ .system_prompt = "C:\\w\\agent" }));
    try std.testing.expectError(error.PromptFileUnreadable, pc.resolvePrompts(alloc, promptCtx(&mem), "C:\\w\\proj", "C:\\w\\agent", .{ .append_system_prompts = &.{"C:\\w\\proj"} }));
}

const FakeEnv = struct {
    pairs: []const [2][]const u8,

    fn env(self: *const FakeEnv) pc.Env {
        return .{ .context = self, .get_fn = get };
    }

    fn get(context: ?*const anyopaque, name: []const u8) ?[]const u8 {
        const self: *const FakeEnv = @ptrCast(@alignCast(context.?));
        for (self.pairs) |pair| if (std.mem.eql(u8, pair[0], name)) return pair[1];
        return null;
    }
};

const pkg_root = "C:\\Users\\u\\AppData\\Roaming\\npm\\node_modules\\@earendil-works\\pi-coding-agent";

test "CA1C docs: PI_PACKAGE_DIR wins, else the APPDATA install whose package.json names Pi" {
    const alloc = std.testing.allocator;
    const entries = [_]MemFs.Entry{
        .{ .path = pkg_root ++ "\\package.json", .content = "{\"name\":\"@earendil-works/pi-coding-agent\",\"version\":\"0.85.1\"}" },
        .{ .path = "C:\\other\\npm\\node_modules\\@earendil-works\\pi-coding-agent\\package.json", .content = "{\"name\":\"something-else\"}" },
    };
    var mem = MemFs{ .entries = &entries, .ci = true, .sep = '\\' };
    const ctx = promptCtx(&mem);

    const appdata = FakeEnv{ .pairs = &.{.{ "APPDATA", "C:\\Users\\u\\AppData\\Roaming" }} };
    var found = try need(try pc.findPiDocs(alloc, ctx, appdata.env(), "C:\\Users\\u", "C:\\w"));
    defer found.deinit();
    try std.testing.expectEqualStrings(pkg_root, found.root);
    try std.testing.expectEqualStrings(pkg_root ++ "\\README.md", found.readme);
    try std.testing.expectEqualStrings(pkg_root ++ "\\docs", found.docs);
    try std.testing.expectEqualStrings(pkg_root ++ "\\examples", found.examples);
    try std.testing.expectEqual(pc.DocsSource.appdata, found.source);
    try wantStr("0.85.1", found.version);

    // Pi's own override: normalized, not checked for a package.json.
    const forced = FakeEnv{ .pairs = &.{ .{ "APPDATA", "C:\\Users\\u\\AppData\\Roaming" }, .{ "PI_PACKAGE_DIR", "D:/pkg//pi/" } } };
    var env_found = try need(try pc.findPiDocs(alloc, ctx, forced.env(), "C:\\Users\\u", "C:\\w"));
    defer env_found.deinit();
    try std.testing.expectEqualStrings("D:\\pkg\\pi", env_found.root);
    try std.testing.expectEqualStrings("D:\\pkg\\pi\\README.md", env_found.readme);
    try std.testing.expectEqual(pc.DocsSource.env, env_found.source);
    // No package.json under the override: the root stands, the version is unknown.
    try std.testing.expect(env_found.version == null);

    const tilde = FakeEnv{ .pairs = &.{.{ "PI_PACKAGE_DIR", "~/pi" }} };
    var tilde_found = try need(try pc.findPiDocs(alloc, ctx, tilde.env(), "C:\\Users\\u", "C:\\w"));
    defer tilde_found.deinit();
    try std.testing.expectEqualStrings("C:\\Users\\u\\pi", tilde_found.root);

    const git_bash = FakeEnv{ .pairs = &.{.{ "PI_PACKAGE_DIR", "/c/tools/pi" }} };
    var shell_found = try need(try pc.findPiDocs(alloc, ctx, git_bash.env(), null, "C:\\w"));
    defer shell_found.deinit();
    try std.testing.expectEqualStrings("C:\\tools\\pi", shell_found.root);

    const relative = FakeEnv{ .pairs = &.{.{ "PI_PACKAGE_DIR", "vendor\\pi" }} };
    var rel_found = try need(try pc.findPiDocs(alloc, ctx, relative.env(), null, "C:\\w"));
    defer rel_found.deinit();
    try std.testing.expectEqualStrings("C:\\w\\vendor\\pi", rel_found.root);
}

test "CA1F docs: invalid package roots have a dedicated error, not generic InvalidPath" {
    const alloc = std.testing.allocator;
    var mem = MemFs{ .entries = &.{}, .ci = true, .sep = '\\' };
    const ctx = promptCtx(&mem);
    const url = FakeEnv{ .pairs = &.{.{ "PI_PACKAGE_DIR", "file:///pi" }} };
    try std.testing.expectError(error.PiPackageDirInvalid, pc.findPiDocs(alloc, ctx, url.env(), null, "C:\\w"));
    const tilde = FakeEnv{ .pairs = &.{.{ "PI_PACKAGE_DIR", "~/pi" }} };
    try std.testing.expectError(error.PiPackageDirInvalid, pc.findPiDocs(alloc, ctx, tilde.env(), null, "C:\\w"));
    const appdata = FakeEnv{ .pairs = &.{.{ "APPDATA", "relative" }} };
    try std.testing.expectError(error.PiPackageDirInvalid, pc.findPiDocs(alloc, ctx, appdata.env(), null, "C:\\w"));
    // Other path consumers retain the generic error.
    try std.testing.expectError(error.InvalidPath, pc.normalize(alloc, .win32, "relative"));
}

test "CA1F docs: a relative PI_PACKAGE_DIR resolves from cwd on POSIX too" {
    const alloc = std.testing.allocator;
    var mem = MemFs{ .entries = &.{}, .ci = false, .sep = '/' };
    const ctx: pc.Ctx = .{ .fs = mem.fs(), .flavor = .posix };
    const env = FakeEnv{ .pairs = &.{.{ "PI_PACKAGE_DIR", "vendor/pi" }} };
    var found = try need(try pc.findPiDocs(alloc, ctx, env.env(), null, "/work/project"));
    defer found.deinit();
    const summary = try std.fmt.allocPrint(alloc, "source={s}; root={s}", .{ @tagName(found.source), found.root });
    defer alloc.free(summary);
    try (@import("ohsnap"){}).snap(@src(),
        \\[]u8
        \\  "source=env; root=/work/project/vendor/pi"
    ).expectEqual(summary);
}

test "CA1C docs: with no installed Pi the block is absent, never a guessed path" {
    const alloc = std.testing.allocator;
    const entries = [_]MemFs.Entry{
        .{ .path = "C:\\other\\npm\\node_modules\\@earendil-works\\pi-coding-agent\\package.json", .content = "{\"name\":\"something-else\"}" },
        .{ .path = "C:\\bad\\npm\\node_modules\\@earendil-works\\pi-coding-agent\\package.json", .content = "{not json" },
    };
    var mem = MemFs{ .entries = &entries, .ci = true, .sep = '\\' };
    const ctx = promptCtx(&mem);
    const empty = FakeEnv{ .pairs = &.{} };
    try std.testing.expect((try pc.findPiDocs(alloc, ctx, empty.env(), null, "C:\\w")) == null);
    const wrong = FakeEnv{ .pairs = &.{.{ "APPDATA", "C:\\other" }} };
    try std.testing.expect((try pc.findPiDocs(alloc, ctx, wrong.env(), null, "C:\\w")) == null);
    const invalid = FakeEnv{ .pairs = &.{.{ "APPDATA", "C:\\bad" }} };
    try std.testing.expect((try pc.findPiDocs(alloc, ctx, invalid.env(), null, "C:\\w")) == null);
    const missing = FakeEnv{ .pairs = &.{.{ "APPDATA", "C:\\nowhere" }} };
    try std.testing.expect((try pc.findPiDocs(alloc, ctx, missing.env(), null, "C:\\w")) == null);
    // Control: the same lookup does find a real install, so the refusals above are not vacuous.
    const good_entries = [_]MemFs.Entry{
        .{ .path = "C:\\good\\npm\\node_modules\\@earendil-works\\pi-coding-agent\\package.json", .content = "{\"name\":\"@earendil-works/pi-coding-agent\"}" },
    };
    var good_mem = MemFs{ .entries = &good_entries, .ci = true, .sep = '\\' };
    const good = FakeEnv{ .pairs = &.{.{ "APPDATA", "C:\\good" }} };
    var control = try need(try pc.findPiDocs(alloc, promptCtx(&good_mem), good.env(), null, "C:\\w"));
    defer control.deinit();
    try std.testing.expectEqualStrings("C:\\good\\npm\\node_modules\\@earendil-works\\pi-coding-agent", control.root);
    // A package.json that names Pi and no version: found, version unknown.
    try std.testing.expect(control.version == null);
}

fn versionCase(alloc: Allocator, mem: *MemFs, env: pc.Env) !void {
    var found = try need(try pc.findPiDocs(alloc, promptCtx(mem), env, null, "C:\\w"));
    defer found.deinit();
    const line = try need(try pc.versionWarning(alloc, found.manifest, found.version));
    defer alloc.free(line);
    try std.testing.expect(std.mem.indexOf(u8, line, "installed Pi is 9.0.0, pz was checked against Pi " ++ pc.mirrored_version) != null);
}

test "D2 docs: the version read and its warning unwind on a failed allocation, under both lookups" {
    const manifest = "{\"name\":\"@earendil-works/pi-coding-agent\",\"version\":\"9.0.0\",\"bin\":{\"pi\":\"dist/cli.js\"}}";
    const entries = [_]MemFs.Entry{
        .{ .path = pkg_root ++ "\\package.json", .content = manifest },
        .{ .path = "D:\\pkg\\pi\\package.json", .content = manifest },
    };
    var mem = MemFs{ .entries = &entries, .ci = true, .sep = '\\' };
    const appdata = FakeEnv{ .pairs = &.{.{ "APPDATA", "C:\\Users\\u\\AppData\\Roaming" }} };
    const forced = FakeEnv{ .pairs = &.{.{ "PI_PACKAGE_DIR", "D:/pkg/pi" }} };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, versionCase, .{ &mem, appdata.env() });
    try std.testing.checkAllAllocationFailures(std.testing.allocator, versionCase, .{ &mem, forced.env() });
}
