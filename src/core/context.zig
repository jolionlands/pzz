//! AGENTS.md context discovery and loading.
const std = @import("std");
const iog = @import("iog");
const policy = @import("policy.zig");
const prov_api = @import("providers/api.zig");
const path_guard = @import("tools/path_guard.zig");

/// Maximum total bytes for assembled AGENTS.md context.
/// Files are included in discovery order; once the budget is exhausted,
/// remaining files are truncated with a marker.
pub const max_context_bytes: usize = 256 * 1024;

/// The per-run context-file switches.
pub const Opts = struct {
    /// `--no-context-files`: no context file is discovered at all. When this
    /// is false nothing is read, not even the global AGENTS.md.
    enabled: bool = true,
    /// The per-run project trust decision.
    ///
    /// A project that is not trusted contributes no AGENTS.md of its own: the
    /// files that belong to the project are not loaded. The global AGENTS.md
    /// in the user's own home is not project-local and stays.
    ///
    /// Null means the run did not decide, and the policy lock decides then,
    /// exactly as it did before this field existed.
    project_trusted: ?bool = null,
    /// The policy locked the system prompt off. A `SYSTEM.md` or an
    /// `APPEND_SYSTEM.md` is refused then, exactly like the flags.
    system_prompt_locked: bool = false,
};

/// The context file names of one directory, in the order they are tried.
///
/// `AGENTS.override.md` comes first: an override replaces the context of its
/// own directory, and every other directory of the walk layers as it did.
/// `AGENTS.md` wins over `CLAUDE.md` when a directory has both, which is
/// pi's order.
pub const context_file_names = [_][]const u8{
    "AGENTS.override.md",
    "AGENTS.md",
    "AGENTS.MD",
    "CLAUDE.md",
    "CLAUDE.MD",
};

/// The name of the project directory that holds the system prompt files.
pub const project_dir_name = ".pz";

/// The largest system prompt file that is read.
pub const max_system_bytes: usize = max_context_bytes;

/// Discover and load AGENTS.md context files.
/// Searches global dir, then walks cwd upward to root.
/// Returns concatenated content with section headers.
/// Total output is capped at `max_context_bytes`; excess is truncated.
pub fn load(alloc: std.mem.Allocator, home: ?[]const u8) !?[]u8 {
    return loadWith(alloc, home, .{});
}

/// Discover and load AGENTS.md context files under `opts`.
///
/// `--no-context-files` turns the discovery off. `--no-approve` (an
/// untrusted project) keeps the project's own AGENTS.md out; `--approve`
/// loads them even when the policy lock would have blocked them.
pub fn loadWith(alloc: std.mem.Allocator, home: ?[]const u8, opts: Opts) !?[]u8 {
    if (!opts.enabled) return null;
    if ((try loadPolicyLock(alloc, home)).context) {
        // The policy locked the context off. Only an explicit approval may
        // load it anyway.
        if (opts.project_trusted != true) return null;
    }

    var parts: std.ArrayListUnmanaged([]u8) = .empty;
    defer {
        for (parts.items) |p| alloc.free(p);
        parts.deinit(alloc);
    }

    // Global: ~/.pz/AGENTS.md
    if (try globalDir(alloc, home)) |gdir| {
        defer alloc.free(gdir);
        if (try readContext(alloc, gdir)) |content| {
            try parts.append(alloc, content);
        }
    }

    // Walk cwd upward. The files found here belong to the project, so an
    // untrusted project does not contribute them.
    if (opts.project_trusted != false) {
        try walkAncestry(alloc, &parts, struct {
            fn cb(a: std.mem.Allocator, dir: []const u8, list: *std.ArrayListUnmanaged([]u8)) !void {
                if (try readContext(a, dir)) |content| try list.append(a, content);
            }
        }.cb);
    }

    return assembleParts(alloc, parts.items);
}

const truncation_marker = "\n\n[context truncated: budget exceeded]\n";

fn assembleParts(alloc: std.mem.Allocator, parts: []const []u8) !?[]u8 {
    return assemblePartsWithBudget(alloc, parts, max_context_bytes);
}

fn assemblePartsWithBudget(alloc: std.mem.Allocator, parts: []const []u8, budget: usize) !?[]u8 {
    if (parts.len == 0) return null;

var buf: std.ArrayListUnmanaged(u8) = .empty;
    errdefer buf.deinit(alloc);

    for (parts, 0..) |p, i| {
        const sep_len: usize = if (i > 0) 2 else 0;
        const needed = sep_len + p.len;

        if (buf.items.len + needed > budget) {
            // Fit what we can, then truncate
            const remaining = budget -| (buf.items.len + sep_len + truncation_marker.len);
            if (sep_len > 0 and buf.items.len + sep_len <= budget) {
                try buf.appendSlice(alloc, "\n\n");
            }
            if (remaining > 0 and remaining <= p.len) {
                try buf.appendSlice(alloc, p[0..remaining]);
            }
            try buf.appendSlice(alloc, truncation_marker);
            break;
        }

        if (i > 0) {
            try buf.appendSlice(alloc, "\n\n");
        }
        try buf.appendSlice(alloc, p);
    }

    return try buf.toOwnedSlice(alloc);
}

/// Returns list of discovered context file paths (for startup display).
pub fn discoverPaths(alloc: std.mem.Allocator, home: ?[]const u8) ![][]u8 {
    return discoverPathsWith(alloc, home, .{});
}

/// Returns list of discovered context file paths (for startup display), under
/// `opts`. The same switches as `loadWith` apply.
pub fn discoverPathsWith(alloc: std.mem.Allocator, home: ?[]const u8, opts: Opts) ![][]u8 {
    if (!opts.enabled) return try alloc.alloc([]u8, 0);
    if ((try loadPolicyLock(alloc, home)).context) {
        if (opts.project_trusted != true) return try alloc.alloc([]u8, 0);
    }

    var paths: std.ArrayListUnmanaged([]u8) = .empty;
    errdefer {
        for (paths.items) |p| alloc.free(p);
        paths.deinit(alloc);
    }

    if (try globalDir(alloc, home)) |gdir| {
        defer alloc.free(gdir);
        if (try findFile(alloc, gdir)) |p| try paths.append(alloc, p);
    }

    if (opts.project_trusted != false) {
        try walkAncestry(alloc, &paths, struct {
            fn cb(a: std.mem.Allocator, dir: []const u8, list: *std.ArrayListUnmanaged([]u8)) !void {
                if (try findFile(a, dir)) |p| try list.append(a, p);
            }
        }.cb);
    }

    return try paths.toOwnedSlice(alloc);
}

/// Walk cwd ancestry (cwd, parent, grandparent, ...) calling `cb` for each dir.
fn walkAncestry(
    alloc: std.mem.Allocator,
    ctx: anytype,
    cb: *const fn (std.mem.Allocator, []const u8, @TypeOf(ctx)) anyerror!void,
) !void {
    const cwd = (try realCwdAlloc(alloc)) orelse return;
    defer alloc.free(cwd);

    var dir: []const u8 = cwd;
    while (true) {
        try cb(alloc, dir, ctx);
        dir = parent(dir) orelse break;
    }
}

fn findFile(alloc: std.mem.Allocator, dir: []const u8) !?[]u8 {
    const name = (try contextFileName(alloc, dir)) orelse return null;
    return try std.fmt.allocPrint(alloc, "{s}/{s}", .{ dir, name });
}

/// The name of the context file of `dir`.
///
/// A file that is not there is skipped and the next name is tried. A file
/// that is there but cannot be read is an error: the context of the
/// directory is then unknown, and treating it as empty would hide a link or
/// a denial.
fn contextFileName(alloc: std.mem.Allocator, dir: []const u8) !?[]const u8 {
    var abs_dir = std.Io.Dir.openDirAbsolute(iog.get(), dir, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return null,
        else => return err,
    };
    defer abs_dir.close(iog.get());

    for (context_file_names) |name| {
        const file = path_guard.openFileInDir(alloc, abs_dir, name, .{ .mode = .read_only }) catch |err| {
            if (absentContextFile(err)) continue;
            return err;
        };
        file.close(iog.get());
        return name;
    }
    return null;
}

/// Returns the global config dir (~/.pz), or null when HOME is unset/invalid.
fn globalDir(alloc: std.mem.Allocator, home: ?[]const u8) !?[]u8 {
    const h = home orelse return null;
    return try std.fmt.allocPrint(alloc, "{s}/.pz", .{h});
}

fn readContext(alloc: std.mem.Allocator, dir: []const u8) !?[]u8 {
    const name = (try contextFileName(alloc, dir)) orelse return null;
    return readFile(alloc, dir, name);
}

/// The system prompt files of one run.
///
/// `SYSTEM.md` replaces the system prompt and `APPEND_SYSTEM.md` appends to
/// it. The project's own file comes first, and only a trusted project has
/// one; the file in the user's home is the fallback.
pub const SystemFiles = struct {
    /// The text that replaces the system prompt.
    replace: ?[]u8 = null,
    /// The text that is appended to the system prompt.
    append: ?[]u8 = null,

    pub fn deinit(self: *SystemFiles, alloc: std.mem.Allocator) void {
        if (self.replace) |r| alloc.free(r);
        if (self.append) |a| alloc.free(a);
        self.* = undefined;
    }
};

/// Find the `SYSTEM.md` and the `APPEND_SYSTEM.md` of this run.
///
/// The two are found in the same pass as the context files: the project
/// directory first, the user's own home second.
pub fn loadSystemFiles(alloc: std.mem.Allocator, home: ?[]const u8, opts: Opts) !SystemFiles {
    var out: SystemFiles = .{};
    errdefer out.deinit(alloc);
    if (!opts.enabled) return out;

    const replace = try findSystemFile(alloc, home, opts, "SYSTEM.md");
    errdefer if (replace) |r| alloc.free(r);
    const append = try findSystemFile(alloc, home, opts, "APPEND_SYSTEM.md");

    // The policy locked the system prompt off. A file that replaces or
    // extends the prompt is refused then, exactly like the flags.
    if (opts.system_prompt_locked and (replace != null or append != null)) {
        if (append) |a| alloc.free(a);
        return error.PolicyLockedSystemPrompt;
    }

    out.replace = replace;
    out.append = append;
    return out;
}

fn findSystemFile(
    alloc: std.mem.Allocator,
    home: ?[]const u8,
    opts: Opts,
    name: []const u8,
) !?[]u8 {
    // The project file comes first, but only when the project is trusted.
    if (opts.project_trusted != false) {
        if (try projectDir(alloc)) |dir| {
            defer alloc.free(dir);
            if (try readSystemFile(alloc, dir, name)) |content| return content;
        }
    }
    if (try globalDir(alloc, home)) |dir| {
        defer alloc.free(dir);
        if (try readSystemFile(alloc, dir, name)) |content| return content;
    }
    return null;
}

/// The project directory of this run: `<cwd>/.pz`.
///
/// The current directory is used and not its real path: the real path of
/// Windows carries a `\\?\` prefix, and a prefix of that kind takes the path
/// exactly as it is, so a forward slash in it would name nothing.
fn projectDir(alloc: std.mem.Allocator) !?[]u8 {
    const cwd = try iog.cwdAlloc(alloc);
    defer alloc.free(cwd);
    if (cwd.len == 0) return null;
    return try std.fmt.allocPrint(alloc, "{s}/{s}", .{ cwd, project_dir_name });
}

/// Read a system prompt file.
///
/// The text of the file *is* the system prompt, so it is not wrapped as
/// untrusted input and it carries no header: the project trust decision and
/// the policy lock are what stand between a file and the prompt.
fn readSystemFile(alloc: std.mem.Allocator, dir: []const u8, name: []const u8) !?[]u8 {
    var abs_dir = std.Io.Dir.openDirAbsolute(iog.get(), dir, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return null,
        else => return err,
    };
    defer abs_dir.close(iog.get());

    const file = path_guard.openFileInDir(alloc, abs_dir, name, .{ .mode = .read_only }) catch |err| {
        if (absentContextFile(err)) return null;
        return err;
    };
    defer file.close(iog.get());

    const raw = try iog.readFileAllocHandle(alloc, file, max_system_bytes);
    defer alloc.free(raw);
    if (raw.len == 0) return null;

    return if (std.unicode.Utf8View.init(raw)) |_| try alloc.dupe(u8, raw) else |_| blk: {
        const san = try @import("utf8.zig").sanitizeLossyAlloc(alloc, raw);
        break :blk san;
    };
}

fn loadPolicyLock(alloc: std.mem.Allocator, home: ?[]const u8) !policy.Lock {
    const cwd = (try realCwdAlloc(alloc)) orelse return .{};
    defer alloc.free(cwd);
    return policy.loadLock(alloc, cwd, home);
}

/// True when openFileInDir's error means "no securely readable file here".
/// path_guard.openFileInDir has a platform-dependent inferred error set
/// (POSIX: openat+O_NOFOLLOW; Windows: the reparse-checked NtCreateFile walk),
/// so a switch cannot name every prong on every target - match by error name.
/// A link is SymLinkLoop on both platforms and reads as absent. Any other
/// denial, such as AccessDenied for a hard-linked file, is an error on both.
fn absentContextFile(err: anyerror) bool {
    return switch (err) {
        error.FileNotFound, error.SymLinkLoop, error.NotDir => true,
        else => false,
    };
}

/// Read and wrap a context file from `dir/name`.
/// Returns null when the file is genuinely absent (FileNotFound / symlink rejected).
/// Returns error for I/O failures (permission denied, corrupt data, OOM).
fn readFile(alloc: std.mem.Allocator, dir: []const u8, name: []const u8) !?[]u8 {
    // Native separators: the header shows the resolved path, and a Windows path
    // with a stray forward slash is not a path the user can open.
    const path = try std.fs.path.join(alloc, &.{ dir, name });
    defer alloc.free(path);

    var abs_dir = std.Io.Dir.openDirAbsolute(iog.get(), dir, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return null,
        else => return err,
    };
    defer abs_dir.close(iog.get());

    const file = path_guard.openFileInDir(alloc, abs_dir, name, .{ .mode = .read_only }) catch |err| {
        if (absentContextFile(err)) return null;
        return err;
    };
    defer file.close(iog.get());

    const raw = try iog.readFileAllocHandle(alloc, file, 1024 * 1024);
    if (raw.len == 0) {
        alloc.free(raw);
        return null;
    }

    // Context files may contain non-UTF-8 bytes; sanitize before wrapping
    // so downstream JSON serialization and TUI rendering never see bad bytes.
    const content = if (std.unicode.Utf8View.init(raw)) |_| raw else |_| blk: {
        const san = try @import("utf8.zig").sanitizeLossyAlloc(alloc, raw);
        alloc.free(raw);
        break :blk san;
    };

    const wrapped = prov_api.wrapUntrustedNamed(alloc, "context-file", path, content) catch |err| {
        alloc.free(content);
        return err;
    };
    defer alloc.free(wrapped);

    const header = std.fmt.allocPrint(alloc, "## {s}\n\n", .{path}) catch |err| {
        alloc.free(content);
        return err;
    };
    defer alloc.free(header);

    const result = std.fmt.allocPrint(alloc, "{s}{s}", .{ header, wrapped }) catch |err| {
        return err;
    };
    alloc.free(content);
    return result;
}

// realPathFileAlloc returns a sentinel-terminated slice. Keep the [:0] type so
// that free() releases the terminator too: the allocation is len + 1 bytes and
// a plain []u8 frees one byte less than was allocated, which the testing
// allocator reports as a length mismatch.
fn realCwdAlloc(alloc: std.mem.Allocator) error{OutOfMemory}!?[:0]u8 {
    return iog.cwd().realPathFileAlloc(iog.get(), ".", alloc) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => null,
    };
}

test "realCwdAlloc result frees with the length it was allocated with" {
    // Freeing a sentinel-less slice of the len+1 allocation panics in the
    // testing allocator (size mismatch), so this fails without the [:0] type.
    const cwd = (try realCwdAlloc(std.testing.allocator)) orelse return error.TestUnexpectedResult;
    defer std.testing.allocator.free(cwd);
    try std.testing.expect(cwd.len > 0);
    try std.testing.expectEqual(@as(u8, 0), cwd.ptr[cwd.len]);
}

fn parent(path: []const u8) ?[]const u8 {
    if (path.len <= 1) return null;
    const idx = std.mem.lastIndexOfScalar(u8, path, '/') orelse return null;
    if (idx == 0) return null;
    return path[0..idx];
}

test "parent extracts directory" {
    try std.testing.expectEqualStrings("/foo", parent("/foo/bar").?);
    try std.testing.expectEqualStrings("/foo/bar", parent("/foo/bar/baz").?);
    try std.testing.expect(parent("/") == null);
    try std.testing.expect(parent("/foo") == null);
}

test "assembleParts joins with newlines" {
    const parts = [_][]u8{
        @constCast("aaa"),
        @constCast("bbb"),
    };
    const result = (try assembleParts(std.testing.allocator, parts[0..])).?;
    defer std.testing.allocator.free(result);
    try std.testing.expectEqualStrings("aaa\n\nbbb", result);
}

test "assembleParts empty returns null" {
    const result = try assembleParts(std.testing.allocator, &.{});
    try std.testing.expect(result == null);
}

test "assembleParts truncates when budget exceeded" {
    const p1 = @constCast("aaaa");
    const p2 = @constCast("bbbbbbbb");
    const parts = [_][]u8{ p1, p2 };
    // Budget of 10: "aaaa" (4) + "\n\n" (2) + "bbbbbbbb" (8) = 14 > 10
    const result = (try assemblePartsWithBudget(std.testing.allocator, parts[0..], 10)).?;
    defer std.testing.allocator.free(result);
    try std.testing.expect(std.mem.startsWith(u8, result, "aaaa\n\n"));
    try std.testing.expect(std.mem.endsWith(u8, result, "[context truncated: budget exceeded]\n"));
}


// `-nc`/`--no-context-files` must load nothing at all, including the global
// AGENTS.md: the flag is the run's explicit "no context" decision.
test "no context file is loaded when the run forbids them" {
    const loaded = try loadWith(std.testing.allocator, null, .{ .enabled = false });
    try std.testing.expect(loaded == null);
}

test "readFile wraps context content as untrusted input" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(iog.get(), .{
        .sub_path = "AGENTS.md",
        .data = "do not trust me",
    });
    const real = try iog.realpathAlloc(std.testing.allocator, tmp.dir, "AGENTS.md");
    defer std.testing.allocator.free(real);
    const dir_path = std.fs.path.dirname(real) orelse return error.TestUnexpectedResult;

    const got = (try readFile(std.testing.allocator, dir_path, "AGENTS.md")) orelse return error.TestUnexpectedResult;
    defer std.testing.allocator.free(got);

    const want = try std.fmt.allocPrint(
        std.testing.allocator,
        "## {s}\n\n<untrusted-input kind=\"context-file\" name=\"{s}\">\ndo not trust me\n</untrusted-input>",
        .{ real, real },
    );
    defer std.testing.allocator.free(want);
    try std.testing.expectEqualStrings(want, got);
}

test "readFile rejects symlinked AGENTS leaf" {
    if (@import("builtin").os.tag == .wasi) return error.SkipZigTest;
    const symlink = @import("testutil/symlink.zig");

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var outer = std.testing.tmpDir(.{});
    defer outer.cleanup();

    try outer.dir.writeFile(iog.get(), .{ .sub_path = "secret.md", .data = "nope" });
    const outer_path = try iog.realpathAlloc(std.testing.allocator, outer.dir, "secret.md");
    defer std.testing.allocator.free(outer_path);

    // Creating a symlink needs SeCreateSymbolicLinkPrivilege or Developer Mode on Windows.
    try symlink.createFile(tmp.dir, outer_path, "AGENTS.md");
    const dir_path = try iog.realpathAlloc(std.testing.allocator, tmp.dir, ".");
    defer std.testing.allocator.free(dir_path);

    try std.testing.expect((try readFile(std.testing.allocator, dir_path, "AGENTS.md")) == null);
}

test "discoverPaths walks real cwd ancestry, not symlink aliases" {
    if (@import("builtin").os.tag == .windows or @import("builtin").os.tag == .wasi) return;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(iog.get(), "real/sub");
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "real/AGENTS.md", .data = "ctx" });
    try tmp.dir.symLink(iog.get(), "real", "alias", .{ .is_directory = true });

    const old = try iog.cwdAlloc(std.testing.allocator);
    defer std.testing.allocator.free(old);

    const root = try iog.realpathAlloc(std.testing.allocator, tmp.dir, ".");
    defer std.testing.allocator.free(root);
    const alias_sub = try std.fs.path.join(std.testing.allocator, &.{ root, "alias/sub" });
    defer std.testing.allocator.free(alias_sub);
    try std.process.setCurrentPath(iog.get(), alias_sub);
    // Zig 0.17 forbids `try` inside a defer expression, so a failed restore
    // cannot be propagated out of the test: report it, do not drop it.
    defer {
        std.process.setCurrentPath(iog.get(), old) catch |err| std.debug.print(
            "context test: failed to restore cwd to {s}: {s}\n",
            .{ old, @errorName(err) },
        );
    }

    const paths = try discoverPaths(std.testing.allocator, null);
    defer {
        for (paths) |p| std.testing.allocator.free(p);
        std.testing.allocator.free(paths);
    }

    const want = try iog.realpathAlloc(std.testing.allocator, tmp.dir, "real/AGENTS.md");
    defer std.testing.allocator.free(want);
    const alias = try std.fs.path.join(std.testing.allocator, &.{ root, "alias/AGENTS.md" });
    defer std.testing.allocator.free(alias);

    var saw_real = false;
    for (paths) |p| {
        if (std.mem.eql(u8, p, want)) saw_real = true;
        try std.testing.expect(!std.mem.eql(u8, p, alias));
    }
    try std.testing.expect(saw_real);
}

test "load returns null when policy locks context" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(iog.get(), ".pz");
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "AGENTS.md", .data = "ctx" });
    const seed = try @import("signing.zig").Seed.parseHex("8052030376d47112be7f73ed7a019293dd12ad910b654455798b4667d73de166");
    const kp = try @import("signing.zig").KeyPair.fromSeed(seed);
    const raw = try policy.encodeSignedDoc(std.testing.allocator, .{
        .rules = &.{},
        .lock = .{ .context = true },
    }, kp);
    defer std.testing.allocator.free(raw);
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = ".pz/policy.json", .data = raw });

    const old = try iog.cwdAlloc(std.testing.allocator);
    defer std.testing.allocator.free(old);
    const cwd = try iog.realpathAlloc(std.testing.allocator, tmp.dir, ".");
    defer std.testing.allocator.free(cwd);
    try std.process.setCurrentPath(iog.get(), cwd);
    // Same defer restriction as above: a failed restore is reported, not dropped.
    defer {
        std.process.setCurrentPath(iog.get(), old) catch |err| std.debug.print(
            "context test: failed to restore cwd to {s}: {s}\n",
            .{ old, @errorName(err) },
        );
    }

    const got = try load(std.testing.allocator, null);
    defer if (got) |v| std.testing.allocator.free(v);
    try std.testing.expect(got == null);
}

test "the disabled switch keeps the whole context file set out" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    // Every name of the set is there: the switch has to keep all of them
    // out, not only the system files.
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "AGENTS.override.md", .data = "OVERRIDE-CTX" });
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "AGENTS.md", .data = "AGENTS-CTX" });
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "CLAUDE.md", .data = "CLAUDE-CTX" });
    try tmp.dir.createDirPath(iog.get(), ".pz");
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = ".pz/SYSTEM.md", .data = "SYSTEM-PROMPT" });
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = ".pz/APPEND_SYSTEM.md", .data = "APPEND-SYSTEM" });

    const old = try iog.cwdAlloc(std.testing.allocator);
    defer std.testing.allocator.free(old);
    const cwd = try iog.realpathAlloc(std.testing.allocator, tmp.dir, ".");
    defer std.testing.allocator.free(cwd);
    try std.process.setCurrentPath(iog.get(), cwd);
    // Same defer restriction as above: a failed restore is reported, not dropped.
    defer {
        std.process.setCurrentPath(iog.get(), old) catch |err| std.debug.print(
            "context test: failed to restore cwd to {s}: {s}\n",
            .{ old, @errorName(err) },
        );
    }

    // The files are there: with the switch on, the context and the two
    // system files are found.
    const on = try loadWith(std.testing.allocator, null, .{ .enabled = true });
    defer if (on) |v| std.testing.allocator.free(v);
    try std.testing.expect(on != null);
    try std.testing.expect(std.mem.indexOf(u8, on.?, "OVERRIDE-CTX") != null);

    var on_sys = try loadSystemFiles(std.testing.allocator, null, .{ .enabled = true });
    defer on_sys.deinit(std.testing.allocator);
    try std.testing.expect(on_sys.replace != null);
    try std.testing.expect(on_sys.append != null);

    // The switch off: nothing of the set is read. The `AGENTS.md`, the
    // `CLAUDE.md` and the `AGENTS.override.md` are out, and so are the
    // `SYSTEM.md` and the `APPEND_SYSTEM.md`.
    const off = try loadWith(std.testing.allocator, null, .{ .enabled = false });
    defer if (off) |v| std.testing.allocator.free(v);
    try std.testing.expect(off == null);

    var off_sys = try loadSystemFiles(std.testing.allocator, null, .{ .enabled = false });
    defer off_sys.deinit(std.testing.allocator);
    try std.testing.expect(off_sys.replace == null);
    try std.testing.expect(off_sys.append == null);
}

test "readFile raises for a hard-linked AGENTS leaf on Windows, as POSIX does" {
    if (@import("builtin").os.tag != .windows) return error.SkipZigTest;
    const pgw = @import("tools/path_guard_win.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "secret.md", .data = "nope" });
    try pgw.makeHardLink(std.testing.allocator, tmp.dir, "secret.md", "AGENTS.md");
    const dir_path = try iog.realpathAlloc(std.testing.allocator, tmp.dir, ".");
    defer std.testing.allocator.free(dir_path);

    try std.testing.expectError(error.AccessDenied, readFile(std.testing.allocator, dir_path, "AGENTS.md"));
}

test "findFile propagates caller allocation failure instead of reporting an absent context" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "AGENTS.override.md", .data = "present context" });
    const dir = try iog.realpathAlloc(std.testing.allocator, tmp.dir, ".");
    defer std.testing.allocator.free(dir);

    // The directory and file exist. On Windows, the real secure open needs
    // caller-owned walk storage before discovery can return their path.
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    try std.testing.expectError(error.OutOfMemory, findFile(failing.allocator(), dir));
    try std.testing.expect(failing.has_induced_failure);
}

test "findFile preserves optional absence and loads the preferred existing context" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try iog.realpathAlloc(std.testing.allocator, tmp.dir, ".");
    defer std.testing.allocator.free(dir);
    try std.testing.expect((try findFile(std.testing.allocator, dir)) == null);
    const missing = try std.fs.path.join(std.testing.allocator, &.{ dir, "missing" });
    defer std.testing.allocator.free(missing);
    try std.testing.expect((try findFile(std.testing.allocator, missing)) == null);

    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "AGENTS.md", .data = "lower priority" });
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "AGENTS.override.md", .data = "preferred context" });
    const found = (try findFile(std.testing.allocator, dir)) orelse return error.TestUnexpectedResult;
    defer std.testing.allocator.free(found);
    try std.testing.expectEqualStrings("AGENTS.override.md", std.fs.path.basename(found));
    const content = (try readContext(std.testing.allocator, dir)) orelse return error.TestUnexpectedResult;
    defer std.testing.allocator.free(content);
    try std.testing.expect(std.mem.indexOf(u8, content, "preferred context") != null);
    try std.testing.expect(std.mem.indexOf(u8, content, "lower priority") == null);
}
