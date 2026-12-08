//! Pi 1.4.0 context discovery for runs with a selected Pi profile (the candidate list and
//! the walk are unchanged since 0.85.1; only the linked-worktree comparison moved, see
//! `loadContextFiles`).
//!
//! Ports `loadProjectContextFiles`, `loadContextFileFromDir` and `findShadowedContextFile`
//! of `dist/core/resource-loader.js` (with `findGitPaths` of `footer-data-provider.js`),
//! `discoverSystemPromptFile`, `discoverAppendSystemPromptFile` and `resolvePromptInput`,
//! and the package-directory rule of `dist/config.js` (`getPackageDir`).
//!
//! Pi reads every `AGENTS.override.md`, `AGENTS.md`, `AGENTS.MD`, `CLAUDE.md` or
//! `CLAUDE.MD` (the first that is a file) from the profile directory and then from every
//! ancestor of the working directory, root first, with no trust gate, so this module takes
//! a file system interface: `pi_context_test.zig` replays the oracle tree in memory, and
//! `SysFs` is the real one.
//!
//! The text of a file is decoded like Node's `readFileSync(path, "utf-8")` (invalid bytes
//! become U+FFFD) and loses a leading byte order mark. The reported path is `dir` joined
//! with the candidate spelling that matched, which on a case-insensitive file system is not
//! always the spelling on disk.
//!
//! Documented divergences from Pi:
//! * A path given to `--system-prompt` or `--append-system-prompt` that exists but cannot be
//!   read is `error.PromptFileUnreadable`; Pi warns and uses the path text as the prompt.
//! * A file larger than `max_file_bytes` is skipped with a warning, like an unreadable one.
//! * Warnings are returned, not printed; the caller reports them.
const std = @import("std");
const builtin = @import("builtin");
const iog = @import("iog");
const jstext = @import("jstext.zig");

const Allocator = std.mem.Allocator;

pub const Flavor = enum { win32, posix };
pub const native_flavor: Flavor = if (builtin.os.tag == .windows) .win32 else .posix;

/// What a path is after following links. `other` is a device, pipe or socket: it exists but
/// is not a file.
pub const PathKind = enum { none, file, dir, other };
pub const ReadError = error{ OutOfMemory, TooLarge, Unreadable };

pub const Fs = struct {
    context: *anyopaque,
    /// `none` when the path is absent or cannot be examined.
    kind_fn: *const fn (context: *anyopaque, path: []const u8) PathKind,
    read_fn: *const fn (context: *anyopaque, alloc: Allocator, path: []const u8, max: usize) ReadError![]u8,
    /// The canonical path with links resolved, or null when it cannot be resolved.
    real_fn: *const fn (context: *anyopaque, alloc: Allocator, path: []const u8) Allocator.Error!?[]u8,
};

pub const Ctx = struct { fs: Fs, flavor: Flavor = native_flavor };

/// Pi has no limit; an explicit one keeps a stray multi-gigabyte file out of the prompt.
pub const max_file_bytes: usize = 8 * 1024 * 1024;

/// The candidate names of one directory, in Pi's order.
pub const candidates = [_][]const u8{ "AGENTS.override.md", "AGENTS.md", "AGENTS.MD", "CLAUDE.md", "CLAUDE.MD" };

pub const File = struct { path: []const u8, content: []const u8 };

pub const Loaded = struct {
    arena: std.heap.ArenaAllocator,
    /// Profile directory file first, then one per ancestor from the root down to the cwd.
    files: []const File,
    /// "Warning: Could not read <path>: <reason>", one per skipped file.
    warnings: []const []const u8,

    pub fn deinit(self: *Loaded) void {
        self.arena.deinit();
    }
};

pub const PathError = error{ OutOfMemory, InvalidPath };

// ---------------------------------------------------------------------------
// Paths (the parts of node:path that Pi's loaders use, for absolute paths).
// ---------------------------------------------------------------------------

fn sepOf(flavor: Flavor) u8 {
    return if (flavor == .win32) '\\' else '/';
}

fn isSep(flavor: Flavor, byte: u8) bool {
    return byte == '/' or (flavor == .win32 and byte == '\\');
}

/// The length of the root of an already normalized path: `C:\`, `\\server\share\` or `/`.
fn rootLength(flavor: Flavor, path: []const u8) usize {
    if (flavor == .posix) return if (path.len > 0 and path[0] == '/') 1 else 0;
    if (path.len >= 3 and std.ascii.isAlphabetic(path[0]) and path[1] == ':' and path[2] == '\\') return 3;
    if (path.len >= 2 and path[0] == '\\' and path[1] == '\\') {
        const server_end = std.mem.indexOfScalarPos(u8, path, 2, '\\') orelse return path.len;
        const share_end = std.mem.indexOfScalarPos(u8, path, server_end + 1, '\\') orelse return path.len;
        return share_end + 1;
    }
    return 0;
}

/// `path.resolve` of an absolute path: separators unified, `.`/`..`/empty segments gone, no
/// trailing separator except on a root. Relative paths and drive-relative forms are
/// `error.InvalidPath`; the caller makes them absolute first.
pub fn normalize(alloc: Allocator, flavor: Flavor, path: []const u8) PathError![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    const sep = sepOf(flavor);
    var rest: []const u8 = undefined;
    if (flavor == .posix) {
        if (path.len == 0 or path[0] != '/') return error.InvalidPath;
        try out.append(alloc, '/');
        rest = path[1..];
    } else if (path.len >= 2 and std.ascii.isAlphabetic(path[0]) and path[1] == ':') {
        if (path.len >= 3 and !isSep(flavor, path[2])) return error.InvalidPath;
        try out.appendSlice(alloc, path[0..2]);
        try out.append(alloc, '\\');
        rest = if (path.len >= 3) path[3..] else path[2..];
    } else if (path.len >= 2 and isSep(flavor, path[0]) and isSep(flavor, path[1])) {
        var parts = std.mem.tokenizeAny(u8, path[2..], "/\\");
        const server = parts.next() orelse return error.InvalidPath;
        const share = parts.next() orelse return error.InvalidPath;
        try out.appendSlice(alloc, "\\\\");
        try out.appendSlice(alloc, server);
        try out.append(alloc, '\\');
        try out.appendSlice(alloc, share);
        try out.append(alloc, '\\');
        rest = parts.rest();
    } else return error.InvalidPath;
    var segments: std.ArrayList([]const u8) = .empty;
    defer segments.deinit(alloc);
    var it = std.mem.tokenizeAny(u8, rest, if (flavor == .win32) "/\\" else "/");
    while (it.next()) |segment| {
        if (std.mem.eql(u8, segment, ".")) continue;
        if (std.mem.eql(u8, segment, "..")) {
            _ = segments.pop();
            continue;
        }
        try segments.append(alloc, segment);
    }
    for (segments.items, 0..) |segment, index| {
        if (index > 0) try out.append(alloc, sep);
        try out.appendSlice(alloc, segment);
    }
    return out.toOwnedSlice(alloc);
}

/// `path.dirname` of a normalized path. A root is its own parent (the same string).
pub fn dirname(flavor: Flavor, path: []const u8) []const u8 {
    const root = rootLength(flavor, path);
    if (path.len <= root) return path;
    const last = std.mem.lastIndexOfScalar(u8, path[root..], sepOf(flavor)) orelse return path[0..root];
    return path[0 .. root + last];
}

/// `path.basename` of a normalized path.
pub fn basename(flavor: Flavor, path: []const u8) []const u8 {
    const root = rootLength(flavor, path);
    const tail = path[@min(root, path.len)..];
    const last = std.mem.lastIndexOfScalar(u8, tail, sepOf(flavor)) orelse return tail;
    return tail[last + 1 ..];
}

/// `path.join(dir, name)` for a normalized `dir` and a plain `name`.
pub fn join(alloc: Allocator, flavor: Flavor, dir: []const u8, name: []const u8) Allocator.Error![]u8 {
    const sep = sepOf(flavor);
    if (dir.len > 0 and dir[dir.len - 1] == sep) return std.mem.concat(alloc, u8, &.{ dir, name });
    return std.mem.concat(alloc, u8, &.{ dir, &.{sep}, name });
}

fn isAbsolute(flavor: Flavor, path: []const u8) bool {
    if (flavor == .posix) return path.len > 0 and path[0] == '/';
    if (path.len >= 3 and std.ascii.isAlphabetic(path[0]) and path[1] == ':' and isSep(flavor, path[2])) return true;
    return path.len >= 2 and isSep(flavor, path[0]) and isSep(flavor, path[1]);
}

/// `path.resolve(base, rel)`: `rel` itself when absolute, else under `base`.
fn resolveFrom(alloc: Allocator, flavor: Flavor, base: []const u8, rel: []const u8) PathError![]u8 {
    if (isAbsolute(flavor, rel)) return normalize(alloc, flavor, rel);
    const joined = try join(alloc, flavor, base, rel);
    defer alloc.free(joined);
    return normalize(alloc, flavor, joined);
}

/// A canonical path from the real file system carries `\\?\` (or `\\?\UNC\`); Node's does not.
pub fn stripVerbatimAlloc(alloc: Allocator, path: []const u8) Allocator.Error![]u8 {
    if (std.mem.startsWith(u8, path, "\\\\?\\UNC\\")) {
        return std.mem.concat(alloc, u8, &.{ "\\\\", path["\\\\?\\UNC\\".len..] });
    }
    if (path.len >= 6 and std.mem.startsWith(u8, path, "\\\\?\\") and std.ascii.isAlphabetic(path[4]) and path[5] == ':') {
        return alloc.dupe(u8, path[4..]);
    }
    return alloc.dupe(u8, path);
}

// ---------------------------------------------------------------------------
// Text.
// ---------------------------------------------------------------------------

const replacement = "\xEF\xBF\xBD";

/// Node's UTF-8 decoding: every maximal invalid subsequence becomes U+FFFD (the WHATWG
/// decoder). Valid text is returned unchanged.
pub fn decodeLossy(alloc: Allocator, bytes: []const u8) Allocator.Error![]u8 {
    var out = try std.ArrayList(u8).initCapacity(alloc, bytes.len);
    errdefer out.deinit(alloc);
    var needed: u8 = 0;
    var seen: u8 = 0;
    var lower: u8 = 0x80;
    var upper: u8 = 0xBF;
    var start: usize = 0;
    var at: usize = 0;
    while (at < bytes.len) {
        const byte = bytes[at];
        if (needed == 0) {
            start = at;
            at += 1;
            switch (byte) {
                0x00...0x7F => try out.append(alloc, byte),
                0xC2...0xDF => needed = 1,
                0xE0...0xEF => {
                    if (byte == 0xE0) lower = 0xA0;
                    if (byte == 0xED) upper = 0x9F;
                    needed = 2;
                },
                0xF0...0xF4 => {
                    if (byte == 0xF0) lower = 0x90;
                    if (byte == 0xF4) upper = 0x8F;
                    needed = 3;
                },
                else => try out.appendSlice(alloc, replacement),
            }
            continue;
        }
        if (byte < lower or byte > upper) {
            // The sequence ends here; the byte is read again as a new start.
            needed = 0;
            seen = 0;
            lower = 0x80;
            upper = 0xBF;
            try out.appendSlice(alloc, replacement);
            continue;
        }
        at += 1;
        lower = 0x80;
        upper = 0xBF;
        seen += 1;
        if (seen == needed) {
            try out.appendSlice(alloc, bytes[start..at]);
            needed = 0;
            seen = 0;
        }
    }
    if (needed != 0) try out.appendSlice(alloc, replacement);
    return out.toOwnedSlice(alloc);
}

fn stripBom(text: []const u8) []const u8 {
    return if (std.mem.startsWith(u8, text, "\xEF\xBB\xBF")) text[3..] else text;
}

// ---------------------------------------------------------------------------
// Context files.
// ---------------------------------------------------------------------------

fn warn(alloc: Allocator, warnings: *std.ArrayList([]const u8), path: []const u8, reason: []const u8) Allocator.Error!void {
    const text = try std.fmt.allocPrint(alloc, "Warning: Could not read {s}: {s}", .{ path, reason });
    try warnings.append(alloc, text);
}

/// `loadContextFileFromDir`. `alloc` should be an arena: intermediate buffers are not freed.
pub fn loadFromDir(alloc: Allocator, ctx: Ctx, dir: []const u8, warnings: *std.ArrayList([]const u8)) PathError!?File {
    for (candidates) |name| {
        const path = try join(alloc, ctx.flavor, dir, name);
        if (ctx.fs.kind_fn(ctx.fs.context, path) != .file) continue;
        const bytes = ctx.fs.read_fn(ctx.fs.context, alloc, path, max_file_bytes) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.TooLarge => {
                const reason = try std.fmt.allocPrint(alloc, "larger than {d} bytes", .{max_file_bytes});
                try warn(alloc, warnings, path, reason);
                continue;
            },
            error.Unreadable => {
                try warn(alloc, warnings, path, "unreadable");
                continue;
            },
        };
        const text = try decodeLossy(alloc, bytes);
        return .{ .path = path, .content = stripBom(text) };
    }
    return null;
}

fn canonicalize(alloc: Allocator, ctx: Ctx, path: []const u8) Allocator.Error![]const u8 {
    return (try ctx.fs.real_fn(ctx.fs.context, alloc, path)) orelse path;
}

const GitPaths = struct { repo_dir: []const u8, common_git_dir: []const u8 };

/// `findGitPaths`: the nearest `.git`, directory or `gitdir:` file, walking up from `cwd`.
fn findGitPaths(alloc: Allocator, ctx: Ctx, cwd: []const u8) PathError!?GitPaths {
    var dir = cwd;
    while (true) {
        const git_path = try join(alloc, ctx.flavor, dir, ".git");
        switch (ctx.fs.kind_fn(ctx.fs.context, git_path)) {
            .file => {
                const bytes = ctx.fs.read_fn(ctx.fs.context, alloc, git_path, max_file_bytes) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => return null,
                };
                const content = jstext.trim(try decodeLossy(alloc, bytes));
                if (std.mem.startsWith(u8, content, "gitdir: ")) {
                    const git_dir = resolveFrom(alloc, ctx.flavor, dir, jstext.trim(content["gitdir: ".len..])) catch |err| switch (err) {
                        error.OutOfMemory => return error.OutOfMemory,
                        error.InvalidPath => return null,
                    };
                    const head = try join(alloc, ctx.flavor, git_dir, "HEAD");
                    if (ctx.fs.kind_fn(ctx.fs.context, head) == .none) return null;
                    const common_file = try join(alloc, ctx.flavor, git_dir, "commondir");
                    var common = git_dir;
                    if (ctx.fs.kind_fn(ctx.fs.context, common_file) != .none) {
                        const common_bytes = ctx.fs.read_fn(ctx.fs.context, alloc, common_file, max_file_bytes) catch |err| switch (err) {
                            error.OutOfMemory => return error.OutOfMemory,
                            else => return null,
                        };
                        common = resolveFrom(alloc, ctx.flavor, git_dir, jstext.trim(try decodeLossy(alloc, common_bytes))) catch |err| switch (err) {
                            error.OutOfMemory => return error.OutOfMemory,
                            error.InvalidPath => return null,
                        };
                    }
                    return .{ .repo_dir = dir, .common_git_dir = common };
                }
            },
            .dir => {
                const head = try join(alloc, ctx.flavor, git_path, "HEAD");
                if (ctx.fs.kind_fn(ctx.fs.context, head) == .none) return null;
                return .{ .repo_dir = dir, .common_git_dir = git_path };
            },
            .none, .other => {},
        }
        const parent = dirname(ctx.flavor, dir);
        if (std.mem.eql(u8, parent, dir)) return null;
        dir = parent;
    }
}

/// `findShadowedContextFile`: for a linked worktree nested inside its main repository, the
/// main repository's copy of the context file that the worktree's own copy shadows.
fn findShadowed(alloc: Allocator, ctx: Ctx, cwd: []const u8, warnings: *std.ArrayList([]const u8)) PathError!?[]const u8 {
    const git = (try findGitPaths(alloc, ctx, cwd)) orelse return null;
    const common = try canonicalize(alloc, ctx, git.common_git_dir);
    const worktree_root = try canonicalize(alloc, ctx, git.repo_dir);
    const main_root = dirname(ctx.flavor, common);
    // `${mainRepoRoot}${sep}`, concatenated as is (a drive root never matches).
    const prefix = try std.mem.concat(alloc, u8, &.{ main_root, &.{sepOf(ctx.flavor)} });
    if (!std.mem.startsWith(u8, worktree_root, prefix)) return null;
    const main_git = try join(alloc, ctx.flavor, main_root, ".git");
    if (!std.mem.eql(u8, try canonicalize(alloc, ctx, main_git), common)) return null;
    const own = (try loadFromDir(alloc, ctx, worktree_root, warnings)) orelse return null;
    return try join(alloc, ctx.flavor, main_root, basename(ctx.flavor, own.path));
}

fn containsPath(list: []const []const u8, path: []const u8) bool {
    for (list) |item| if (std.mem.eql(u8, item, path)) return true;
    return false;
}

/// `loadProjectContextFiles`.
pub fn loadContextFiles(backing: Allocator, ctx: Ctx, cwd: []const u8, agent_dir: []const u8) PathError!Loaded {
    var arena = std.heap.ArenaAllocator.init(backing);
    errdefer arena.deinit();
    const a = arena.allocator();
    const resolved_cwd = try normalize(a, ctx.flavor, cwd);
    const resolved_agent = try normalize(a, ctx.flavor, agent_dir);

    var warnings: std.ArrayList([]const u8) = .empty;
    var files: std.ArrayList(File) = .empty;
    var seen: std.ArrayList([]const u8) = .empty;
    if (try loadFromDir(a, ctx, resolved_agent, &warnings)) |global| {
        try files.append(a, global);
        try seen.append(a, global.path);
    }

    const shadowed = try findShadowed(a, ctx, resolved_cwd, &warnings);
    var nearest_first: std.ArrayList(File) = .empty;
    var current: []const u8 = resolved_cwd;
    while (true) {
        if (try loadFromDir(a, ctx, current, &warnings)) |file| {
            // Compare the directory's real path, not the file's: a worktree `AGENTS.md` that
            // symlinks to the main repo's file resolves to the shadowed path itself, and
            // dropping it would lose the worktree's only context (Pi 1.4.0, A.5).
            var is_shadowed = false;
            if (shadowed) |target| {
                const real_dir = try canonicalize(a, ctx, current);
                const candidate = try join(a, ctx.flavor, real_dir, basename(ctx.flavor, file.path));
                is_shadowed = std.mem.eql(u8, candidate, target);
            }
            if (!is_shadowed and !containsPath(seen.items, file.path)) {
                try nearest_first.append(a, file);
                try seen.append(a, file.path);
            }
        }
        const parent = dirname(ctx.flavor, current);
        if (std.mem.eql(u8, parent, current)) break;
        current = parent;
    }
    var index = nearest_first.items.len;
    while (index > 0) {
        index -= 1;
        try files.append(a, nearest_first.items[index]);
    }
    const file_slice = try files.toOwnedSlice(a);
    const warning_slice = try warnings.toOwnedSlice(a);
    return .{ .arena = arena, .files = file_slice, .warnings = warning_slice };
}

// ---------------------------------------------------------------------------
// SYSTEM.md, APPEND_SYSTEM.md and the prompt flags.
// ---------------------------------------------------------------------------

pub const PromptInputs = struct {
    /// `--system-prompt`: a file path or the text itself. An empty value is not "absent".
    system_prompt: ?[]const u8 = null,
    /// `--append-system-prompt`, one entry per occurrence. Empty means the flag was not given.
    append_system_prompts: []const []const u8 = &.{},
    /// The project is trusted: `<cwd>/.pi/SYSTEM.md` and `APPEND_SYSTEM.md` are considered.
    trusted: bool = false,
};

pub const PromptError = DocsError || error{ InvalidPath, PromptFileUnreadable };

pub const Prompts = struct {
    arena: std.heap.ArenaAllocator,
    /// May be empty text; the prompt builder treats that as absent, as Pi does.
    custom_prompt: ?[]const u8,
    /// The appended texts joined with a blank line; null when there are none.
    append_system_prompt: ?[]const u8,

    pub fn deinit(self: *Prompts) void {
        self.arena.deinit();
    }
};

/// `discoverSystemPromptFile` / `discoverAppendSystemPromptFile`: the project file when the
/// project is trusted and the path exists (a directory counts, as `existsSync` says), else
/// the profile directory's.
fn discoverPromptFile(alloc: Allocator, ctx: Ctx, cwd: []const u8, agent_dir: []const u8, trusted: bool, name: []const u8) PathError!?[]const u8 {
    if (trusted) {
        const pi_dir = try join(alloc, ctx.flavor, cwd, ".pi");
        const project = try join(alloc, ctx.flavor, pi_dir, name);
        if (ctx.fs.kind_fn(ctx.fs.context, project) != .none) return project;
    }
    const global = try join(alloc, ctx.flavor, agent_dir, name);
    if (ctx.fs.kind_fn(ctx.fs.context, global) != .none) return global;
    return null;
}

/// `resolvePromptInput`: null for empty input, the file's text (BOM stripped) when the input
/// names something that exists, else the input itself.
fn resolveInput(alloc: Allocator, ctx: Ctx, input: []const u8) PromptError!?[]const u8 {
    if (input.len == 0) return null;
    if (ctx.fs.kind_fn(ctx.fs.context, input) == .none) return try alloc.dupe(u8, input);
    const bytes = ctx.fs.read_fn(ctx.fs.context, alloc, input, max_file_bytes) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.PromptFileUnreadable,
    };
    return stripBom(try decodeLossy(alloc, bytes));
}

/// The custom system prompt and the appended text of one run, as `DefaultResourceLoader.reload`
/// computes them.
pub fn resolvePrompts(backing: Allocator, ctx: Ctx, cwd: []const u8, agent_dir: []const u8, inputs: PromptInputs) PromptError!Prompts {
    var arena = std.heap.ArenaAllocator.init(backing);
    errdefer arena.deinit();
    const a = arena.allocator();
    const resolved_cwd = try normalize(a, ctx.flavor, cwd);
    const resolved_agent = try normalize(a, ctx.flavor, agent_dir);

    const system_source = inputs.system_prompt orelse try discoverPromptFile(a, ctx, resolved_cwd, resolved_agent, inputs.trusted, "SYSTEM.md");
    const custom: ?[]const u8 = if (system_source) |source| try resolveInput(a, ctx, source) else null;

    var append_sources: []const []const u8 = inputs.append_system_prompts;
    var discovered: [1][]const u8 = undefined;
    if (append_sources.len == 0) {
        if (try discoverPromptFile(a, ctx, resolved_cwd, resolved_agent, inputs.trusted, "APPEND_SYSTEM.md")) |path| {
            discovered[0] = path;
            append_sources = &discovered;
        }
    }
    var parts: std.ArrayList([]const u8) = .empty;
    for (append_sources) |source| {
        if (try resolveInput(a, ctx, source)) |text| try parts.append(a, text);
    }
    const append: ?[]const u8 = if (parts.items.len == 0) null else try std.mem.join(a, "\n\n", parts.items);
    return .{ .arena = arena, .custom_prompt = custom, .append_system_prompt = append };
}

// ---------------------------------------------------------------------------
// The installed Pi package.
// ---------------------------------------------------------------------------

pub const Env = struct {
    context: ?*const anyopaque = null,
    get_fn: *const fn (context: ?*const anyopaque, name: []const u8) ?[]const u8,

    pub fn get(self: Env, name: []const u8) ?[]const u8 {
        return self.get_fn(self.context, name);
    }
};

pub const DocsSource = enum { env, appdata };

pub const package_name = "@earendil-works/pi-coding-agent";

/// The Pi version pz was checked against: the coding agent and pi-ai, at one number
/// (`identity.pi_version`). The profile files pz reads and the session format it writes are that
/// version's.
pub const mirrored_version = @import("providers/identity.zig").pi_version;

pub const PiDocs = struct {
    arena: std.heap.ArenaAllocator,
    root: []const u8,
    readme: []const u8,
    docs: []const u8,
    examples: []const u8,
    source: DocsSource,
    /// The `version` of the package.json at `root`, when that file names Pi and a version.
    /// `manifest` says why there is none.
    version: ?[]const u8,
    manifest: Manifest,

    pub fn deinit(self: *PiDocs) void {
        self.arena.deinit();
    }
};

/// What the package.json of the installed Pi says about its version.
pub const Manifest = enum {
    /// It names Pi and a version.
    versioned,
    /// There is none. Pi does not check its `PI_PACKAGE_DIR` override for one, and without one
    /// under `%APPDATA%` there is no install.
    absent,
    /// It is there and gives no JSON object: it cannot be read, is too large, or is not JSON.
    unreadable,
    /// It names another package.
    foreign,
    /// It names Pi and no version.
    unversioned,
};

/// The lookup of the installed Pi: its folders when there is an install, and what its
/// package.json says about the version either way. A package.json under `%APPDATA%` that
/// cannot be read leaves `docs` null, as before, and is still worth a warning.
pub const PiInstall = struct { docs: ?PiDocs, manifest: Manifest };

/// `normalizeWindowsShellPath`: `/c/dir`, `/mnt/c/dir` and `/cygdrive/c/dir` name `C:\dir`.
fn shellPath(alloc: Allocator, path: []const u8) Allocator.Error![]const u8 {
    if (path.len == 0 or path[0] != '/' or std.mem.startsWith(u8, path, "//") or std.mem.indexOfScalar(u8, path, '\\') != null) return path;
    var rest = path[1..];
    if (std.ascii.startsWithIgnoreCase(rest, "mnt/")) {
        rest = rest["mnt/".len..];
    } else if (std.ascii.startsWithIgnoreCase(rest, "cygdrive/")) {
        rest = rest["cygdrive/".len..];
    }
    if (rest.len == 0 or !std.ascii.isAlphabetic(rest[0])) return path;
    if (rest.len > 1 and rest[1] != '/') return path;
    const tail = if (rest.len > 2) rest[2..] else "";
    const out = try std.fmt.allocPrint(alloc, "{c}:\\{s}", .{ std.ascii.toUpper(rest[0]), tail });
    for (out) |*byte| {
        if (byte.* == '/') byte.* = '\\';
    }
    return out;
}

/// `normalizePath` then `resolve`: Git Bash drive paths, `~`, and relative paths under `cwd`.
fn packageDir(alloc: Allocator, ctx: Ctx, raw: []const u8, home: ?[]const u8, cwd: []const u8) PathError![]u8 {
    var path = raw;
    if (ctx.flavor == .win32) path = try shellPath(alloc, path);
    if (std.mem.eql(u8, path, "~")) {
        path = home orelse return error.InvalidPath;
    } else if (std.mem.startsWith(u8, path, "~/") or (ctx.flavor == .win32 and std.mem.startsWith(u8, path, "~\\"))) {
        const base = home orelse return error.InvalidPath;
        const joined = try join(alloc, ctx.flavor, base, path[2..]);
        path = joined;
    }
    if (std.mem.startsWith(u8, path, "file://")) {
        // Pi utils/paths.js:76-79 decodes before path.resolve. The helper
        // returns owned storage (not a view of raw); keep it until resolveFrom
        // has copied it, including when the allocator can fold static inputs.
        const decoded = @import("tools/file_url.zig").toPath(alloc, path, ctx.flavor == .win32) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.InvalidPath,
        };
        defer alloc.free(decoded);
        return resolveFrom(alloc, ctx.flavor, cwd, decoded);
    }
    return resolveFrom(alloc, ctx.flavor, cwd, path);
}

const Located = struct { root: []const u8, source: DocsSource, version: ?[]const u8 };

/// What `locate` found: the package directory, when there is one, and the state of its
/// package.json.
const Lookup = struct { located: ?Located, manifest: Manifest };

const ManifestRead = struct { manifest: Manifest, version: ?[]const u8 = null };

/// The package.json of a package directory, read for the version.
fn manifestOf(a: Allocator, ctx: Ctx, root: []const u8) Allocator.Error!ManifestRead {
    const path = try join(a, ctx.flavor, root, "package.json");
    const bytes = ctx.fs.read_fn(ctx.fs.context, a, path, 1024 * 1024) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        // A file that is there and gives no bytes is not the same as no file.
        error.TooLarge, error.Unreadable => return .{
            .manifest = if (ctx.fs.kind_fn(ctx.fs.context, path) == .none) .absent else .unreadable,
        },
    };
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, a, bytes, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .manifest = .unreadable },
    };
    if (parsed != .object) return .{ .manifest = .unreadable };
    if (!namesPi(parsed.object)) return .{ .manifest = .foreign };
    const version = versionOf(parsed.object) orelse return .{ .manifest = .unversioned };
    return .{ .manifest = .versioned, .version = version };
}

fn namesPi(manifest: std.json.ObjectMap) bool {
    const name = manifest.get("name") orelse return false;
    return name == .string and std.mem.eql(u8, name.string, package_name);
}

fn versionOf(manifest: std.json.ObjectMap) ?[]const u8 {
    const version = manifest.get("version") orelse return null;
    return if (version == .string) version.string else null;
}

/// Whether a version can go to a terminal as it is: short, and made of the characters a
/// semantic version is written with. The text comes from a file on disk.
fn printable(version: []const u8) bool {
    if (version.len == 0 or version.len > 64) return false;
    for (version) |byte| switch (byte) {
        '0'...'9', 'a'...'z', 'A'...'Z', '.', '-', '+' => {},
        else => return false,
    };
    return true;
}

/// The line a run prints, and `--inspect-pi-profile` reports, when the installed Pi is not the
/// version pz was checked against, or when its package.json is there and does not say which
/// version it is: what pz shares with Pi (the profile files, the session format) may have
/// changed. Null when it is that version, when there is no package.json (Pi does not ask for
/// one under `PI_PACKAGE_DIR`), and when the file is another package's.
pub fn versionWarning(alloc: Allocator, manifest: Manifest, installed: ?[]const u8) Allocator.Error!?[]u8 {
    const tail = "pz was checked against Pi " ++ mirrored_version ++ ": the profile files and the session format it shares with Pi may have changed";
    switch (manifest) {
        .versioned => {},
        .absent, .foreign => return null,
        .unreadable => return try alloc.dupe(u8, "Warning: installed Pi has a package.json that cannot be read, " ++ tail),
        .unversioned => return try alloc.dupe(u8, "Warning: installed Pi has a package.json without a version, " ++ tail),
    }
    const found = installed orelse return null;
    if (std.mem.eql(u8, found, mirrored_version)) return null;
    if (!printable(found)) return try alloc.dupe(u8, "Warning: installed Pi has a version that is not printable, " ++ tail);
    return try std.fmt.allocPrint(alloc, "Warning: installed Pi is {s}, " ++ tail, .{found});
}

/// Where Pi's package directory is, without building the paths inside it.
fn locate(a: Allocator, ctx: Ctx, env: Env, home: ?[]const u8, cwd: []const u8) PathError!Lookup {
    if (env.get("PI_PACKAGE_DIR")) |raw| {
        if (raw.len > 0) {
            // Pi takes the override as it is. pz reads the package.json there for the version
            // alone: a directory without one, or with another package's, stays the root.
            const root = try packageDir(a, ctx, raw, home, cwd);
            const read = try manifestOf(a, ctx, root);
            return .{ .located = .{ .root = root, .source = .env, .version = read.version }, .manifest = read.manifest };
        }
    }
    const appdata = env.get("APPDATA") orelse return .{ .located = null, .manifest = .absent };
    if (appdata.len == 0) return .{ .located = null, .manifest = .absent };
    var root = try normalize(a, ctx.flavor, appdata);
    for ([_][]const u8{ "npm", "node_modules", "@earendil-works", "pi-coding-agent" }) |part| {
        root = try join(a, ctx.flavor, root, part);
    }
    const read = try manifestOf(a, ctx, root);
    return switch (read.manifest) {
        // Under `%APPDATA%` only a package.json that names Pi makes the folder Pi's install.
        .absent, .unreadable, .foreign => .{ .located = null, .manifest = read.manifest },
        .versioned, .unversioned => .{ .located = .{ .root = root, .source = .appdata, .version = read.version }, .manifest = read.manifest },
    };
}

pub const DocsError = error{ OutOfMemory, PiPackageDirInvalid };

/// The installed Pi package, by Pi's own rule: `PI_PACKAGE_DIR` when set, else the global npm
/// install under `%APPDATA%` whose package.json names `@earendil-works/pi-coding-agent`.
/// Null when neither exists: pz never invents a documentation path. Invalid roots are a
/// docs-specific error so generic path consumers do not acquire Pi environment advice.
pub fn findPiDocs(backing: Allocator, ctx: Ctx, env: Env, home: ?[]const u8, cwd: []const u8) DocsError!?PiDocs {
    return (try findPi(backing, ctx, env, home, cwd)).docs;
}

/// `findPiDocs`, with the state of the package.json when there is no install to return.
pub fn findPi(backing: Allocator, ctx: Ctx, env: Env, home: ?[]const u8, cwd: []const u8) DocsError!PiInstall {
    return buildPiDocs(backing, ctx, env, home, cwd) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidPath => return error.PiPackageDirInvalid,
    };
}

fn buildPiDocs(backing: Allocator, ctx: Ctx, env: Env, home: ?[]const u8, cwd: []const u8) PathError!PiInstall {
    var arena = std.heap.ArenaAllocator.init(backing);
    errdefer arena.deinit();
    const a = arena.allocator();
    const lookup = try locate(a, ctx, env, home, cwd);
    const found = lookup.located orelse {
        arena.deinit();
        return .{ .docs = null, .manifest = lookup.manifest };
    };
    const readme = try join(a, ctx.flavor, found.root, "README.md");
    const docs = try join(a, ctx.flavor, found.root, "docs");
    const examples = try join(a, ctx.flavor, found.root, "examples");
    return .{
        .docs = .{ .arena = arena, .root = found.root, .readme = readme, .docs = docs, .examples = examples, .source = found.source, .version = found.version, .manifest = lookup.manifest },
        .manifest = lookup.manifest,
    };
}

// ---------------------------------------------------------------------------
// The real file system.
// ---------------------------------------------------------------------------

/// Whether a value can name a file at all. Node's `existsSync` is false for a value
/// that cannot (`resource-loader.js:100-114` decides on it whether a prompt input is a
/// path or the text itself): one with a NUL, one longer than a path, one with a name
/// longer than a name may be. The std file calls treat a name the kernel refuses as a
/// bug and panic in a debug build, so such a value must not reach them.
pub fn canNameFile(value: []const u8) bool {
    if (value.len == 0) return false;
    if (std.mem.indexOfScalar(u8, value, 0) != null) return false;
    if (builtin.os.tag == .windows) {
        const units = std.unicode.calcUtf16LeLen(value) catch return false;
        if (units >= 32767) return false;
        var parts = std.mem.tokenizeAny(u8, value, "/\\");
        while (parts.next()) |part| {
            const n = std.unicode.calcUtf16LeLen(part) catch return false;
            if (n > 255) return false;
        }
        return true;
    }
    const path_max: usize = if (builtin.os.tag.isDarwin() or builtin.os.tag.isBSD()) 1024 else 4096;
    if (value.len >= path_max) return false;
    var parts = std.mem.tokenizeScalar(u8, value, '/');
    while (parts.next()) |part| {
        if (part.len > std.Io.Dir.max_name_bytes) return false;
    }
    return true;
}

pub const SysFs = struct {
    var marker: u8 = 0;

    pub fn fs() Fs {
        return .{ .context = &marker, .kind_fn = kind, .read_fn = read, .real_fn = real };
    }

    fn kind(_: *anyopaque, path: []const u8) PathKind {
        if (!canNameFile(path)) return .none;
        const stat = std.Io.Dir.cwd().statFile(iog.get(), path, .{}) catch return .none;
        return switch (stat.kind) {
            .file => .file,
            .directory => .dir,
            else => .other,
        };
    }

    fn read(_: *anyopaque, alloc: Allocator, path: []const u8, max: usize) ReadError![]u8 {
        if (!canNameFile(path)) return error.Unreadable;
        const file = (if (std.fs.path.isAbsolute(path))
            iog.openFileAbsolute(path, .{ .mode = .read_only })
        else
            std.Io.Dir.cwd().openFile(iog.get(), path, .{ .mode = .read_only })) catch return error.Unreadable;
        defer iog.close(file);
        return iog.readFileAllocHandle(alloc, file, max) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.StreamTooLong => error.TooLarge,
            else => error.Unreadable,
        };
    }

    fn real(_: *anyopaque, alloc: Allocator, path: []const u8) Allocator.Error!?[]u8 {
        if (!canNameFile(path)) return null;
        const resolved = std.Io.Dir.cwd().realPathFileAlloc(iog.get(), path, alloc) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return null,
        };
        defer alloc.free(resolved);
        return try stripVerbatimAlloc(alloc, resolved);
    }
};
