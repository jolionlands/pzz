//! Skill discovery: scan directories for SKILL.md metadata.
const std = @import("std");
const iog = @import("iog");

pub const SkillMeta = struct {
    name: []const u8,
    description: []const u8,
    body: []const u8,
    /// The skill says `disable-model-invocation`: the model may not call it.
    /// The skill belongs to the user alone, and the user reaches it through
    /// the `/skill:<name>` command.
    disable_model_invocation: bool = false,
    /// The skill says `user-invocable`. Null when the key is absent, which is
    /// the same as `true`: a skill the user may invoke, the way pi has it.
    /// `false` makes the skill the model's alone.
    user_invocable: ?bool = null,
};

pub const Source = enum { global, project };

/// The errors of the skill loader.
///
/// `InvalidSkillFile` is a skill file whose frontmatter is there but does not
/// parse. That is an error and never a skill that is quietly skipped: a run
/// that cannot read a skill must say so, not act as if the skill was not there.
pub const Error = error{ InvalidSkillFile, InvalidUtf8 };

/// The per-run skill switches.
pub const Opts = struct {
    /// `--no-skills`: the discovery and the loading are both off. pi's help
    /// says "disable skills discovery and loading", so a skill named with
    /// `--skill` is not loaded either.
    no_discovery: bool = false,
    /// `--skill <path>` entries: extra skill files or directories.
    extra_paths: []const []const u8 = &.{},
    /// Selected profile skills precede native user/project/explicit resources.
    profile_paths: []const []const u8 = &.{},
    /// The per-run project trust decision. A project that is not trusted
    /// contributes no skills of its own. Null means the run did not decide.
    project_trusted: ?bool = null,
};

pub const SkillInfo = struct {
    pi_origin: ?@import("pi_skills.zig").Origin = null,
    meta: SkillMeta,
    dir_name: []const u8,
    source: Source,
    /// The path of the SKILL.md the skill was read from. Empty when the
    /// skill did not come from a file.
    path: []const u8 = "",
};

pub fn findByDirName(skills: []const SkillInfo, dir_name: []const u8) ?*const SkillInfo {
    for (skills) |*skill| {
        if (std.mem.eql(u8, skill.dir_name, dir_name)) return skill;
    }
    return null;
}

/// The skill with this name, by its frontmatter name or by its directory name.
///
/// The frontmatter name wins: it is the name `/skill:<name>` uses. The
/// directory name is the fallback, for a skill whose frontmatter has no name.
pub fn findByName(skills: []const SkillInfo, name: []const u8) ?*const SkillInfo {
    for (skills) |*skill| {
        if (skill.meta.name.len > 0 and std.mem.eql(u8, skill.meta.name, name)) return skill;
    }
    for (skills) |*skill| {
        if (std.mem.eql(u8, skill.dir_name, name)) return skill;
    }
    return null;
}

/// The name a skill is exposed under: its frontmatter name, or its directory
/// name when the frontmatter has none.
pub fn nameOf(skill: SkillInfo) []const u8 {
    if (skill.meta.name.len > 0) return skill.meta.name;
    return skill.dir_name;
}

/// True when the user may invoke the skill as a command.
///
/// A skill that says `user-invocable: false` is the model's alone. Every other
/// skill is the user's too, which is pi's default: `enableSkillCommands` then
/// registers it as `/skill:<name>`.
pub fn userInvocable(meta: SkillMeta) bool {
    if (meta.user_invocable) |v| return v;
    return true;
}

/// True when the model may call the skill.
///
/// A skill that says `disable-model-invocation` is the user's alone, so it is
/// kept out of the model's reach.
pub fn modelVisible(meta: SkillMeta) bool {
    return !meta.disable_model_invocation;
}

const max_frontmatter: usize = 4096;
const max_file: usize = 64 * 1024;

const FrontmatterResult = struct {
    meta: SkillMeta,
    body: []const u8,
};

/// Parse the frontmatter of a skill file.
///
/// Null when the file has no frontmatter at all: it is not a skill file.
/// `error.InvalidSkillFile` when the frontmatter is there but does not parse.
/// A skill with a broken frontmatter is an error, never a skill that is
/// quietly skipped.
pub fn parseFrontmatter(alloc: std.mem.Allocator, raw: []const u8) !?FrontmatterResult {
    // Strip BOM
    var content = raw;
    if (content.len >= 3 and content[0] == 0xEF and content[1] == 0xBB and content[2] == 0xBF) {
        content = content[3..];
    }

    // Must start with ---\n or ---\r\n
    const open_end = if (std.mem.startsWith(u8, content, "---\r\n"))
        @as(usize, 5)
    else if (std.mem.startsWith(u8, content, "---\n"))
        @as(usize, 4)
    else
        return null;

    // Find closing fence
    const after_open = content[open_end..];
    const close_idx = findClosingFence(after_open) orelse return error.InvalidSkillFile;

    const fm_block = after_open[0..close_idx];
    if (fm_block.len > max_frontmatter) return error.InvalidSkillFile;

    // Body starts after the closing fence line
    const fence_line_end = blk: {
        const rest = after_open[close_idx..];
        if (std.mem.startsWith(u8, rest, "---\r\n")) break :blk close_idx + 5;
        if (std.mem.startsWith(u8, rest, "---\n")) break :blk close_idx + 4;
        // fence at EOF with no trailing newline
        if (std.mem.startsWith(u8, rest, "---")) break :blk close_idx + 3;
        return error.InvalidSkillFile;
    };

    const body = try alloc.dupe(u8, after_open[fence_line_end..]);
    errdefer alloc.free(body);

    var name: ?[]const u8 = null;
    var desc: ?[]const u8 = null;
    var disable_model: bool = false;
    var user_inv: ?bool = null;

    var name_d: ?[]const u8 = null;
    errdefer if (name_d) |n| alloc.free(n);
    var desc_d: ?[]const u8 = null;
    errdefer if (desc_d) |d| alloc.free(d);

    var it = LineIter{ .buf = fm_block };
    while (it.next()) |line| {
        if (parseKV(line)) |kv| {
            const key = kv[0];
            const val = stripQuotes(kv[1]);
            if (std.mem.eql(u8, key, "name")) {
                const next_name = try alloc.dupe(u8, val);
                if (name_d) |old| alloc.free(old);
                name_d = next_name;
                name = name_d;
            } else if (std.mem.eql(u8, key, "description")) {
                const next_desc = try alloc.dupe(u8, val);
                if (desc_d) |old| alloc.free(old);
                desc_d = next_desc;
                desc = desc_d;
            } else if (std.mem.eql(u8, key, "disable_model_invocation") or
                std.mem.eql(u8, key, "disable-model-invocation"))
            {
                // pi spells this key with a hyphen. Both spellings are read, so
                // a skill written for pi gates the model here too.
                disable_model = std.mem.eql(u8, val, "true");
            } else if (std.mem.eql(u8, key, "user_invocable") or
                std.mem.eql(u8, key, "user-invocable"))
            {
                user_inv = std.mem.eql(u8, val, "true");
            }
        }
    }

    return .{
        .meta = .{
            .name = name orelse "",
            .description = desc orelse "",
            .body = body,
            .disable_model_invocation = disable_model,
            .user_invocable = user_inv,
        },
        .body = body,
    };
}

const LineIter = struct {
    buf: []const u8,
    pos: usize = 0,

    fn next(self: *LineIter) ?[]const u8 {
        if (self.pos >= self.buf.len) return null;
        const start = self.pos;
        while (self.pos < self.buf.len and self.buf[self.pos] != '\n') : (self.pos += 1) {}
        var end = self.pos;
        if (self.pos < self.buf.len) self.pos += 1; // skip \n
        // strip \r
        if (end > start and self.buf[end - 1] == '\r') end -= 1;
        return self.buf[start..end];
    }
};

fn findClosingFence(buf: []const u8) ?usize {
    var pos: usize = 0;
    while (pos < buf.len) {
        if (std.mem.startsWith(u8, buf[pos..], "---\n") or
            std.mem.startsWith(u8, buf[pos..], "---\r\n") or
            (pos + 3 <= buf.len and std.mem.eql(u8, buf[pos..][0..3], "---") and pos + 3 == buf.len))
        {
            return pos;
        }
        // advance to next line
        while (pos < buf.len and buf[pos] != '\n') : (pos += 1) {}
        if (pos < buf.len) pos += 1;
    }
    return null;
}

fn parseKV(line: []const u8) ?[2][]const u8 {
    const colon = std.mem.indexOfScalar(u8, line, ':') orelse return null;
    const key = std.mem.trim(u8, line[0..colon], " \t");
    if (key.len == 0) return null;
    const val = std.mem.trim(u8, line[colon + 1 ..], " \t");
    return .{ key, val };
}

fn stripQuotes(val: []const u8) []const u8 {
    if (val.len >= 2 and val[0] == '\'' and val[val.len - 1] == '\'') {
        return val[1 .. val.len - 1];
    }
    return val;
}

pub fn isValidDirName(name: []const u8) bool {
    if (name.len == 0) return false;
    for (name) |c| {
        switch (c) {
            'a'...'z', 'A'...'Z', '0'...'9', '_', '.', '-' => {},
            else => return false,
        }
    }
    return true;
}

pub fn discoverAndRead(alloc: std.mem.Allocator, home: ?[]const u8) ![]SkillInfo {
    return discoverAndReadWith(alloc, home, .{});
}

/// Discover and read the skills of this run.
///
/// `--no-skills` turns the directory scanning off; the skills named by
/// `--skill` are still loaded. A project that is not trusted contributes no
/// skills of its own.
pub fn discoverAndReadWith(alloc: std.mem.Allocator, home: ?[]const u8, opts: Opts) ![]SkillInfo {
    var skills = std.ArrayList(SkillInfo).empty;
    errdefer {
        for (skills.items) |s| freeSkill(alloc, s);
        skills.deinit(alloc);
    }

    // Track names for dedup (project wins)
    var seen = std.StringHashMap(usize).init(alloc);
    defer seen.deinit();

    if (!opts.no_discovery) {
        for (opts.profile_paths) |path| {
            const loaded = try loadFromPathAll(alloc, path);
            defer alloc.free(loaded);
            for (loaded) |info| try addSkill(alloc, &skills, &seen, info, .global);
        }
        // The user's own skills: pz's own directory and the shared one.
        if (home) |h| {
            try scanSkillRoot(alloc, &skills, &seen, h, ".pz", .global, .pi);
            try scanSkillRoot(alloc, &skills, &seen, h, ".agents", .global, .agents);
        }

        // The project's own skills, and the shared ones of the project and of
        // every directory above it up to the git root. The project's need the
        // trust decision: pi gates them the same way
        // (`package-manager.js:1978-1980`).
        if (opts.project_trusted != false) {
            const cwd_path = iog.cwd().realPathFileAlloc(iog.get(), ".", alloc) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => null,
            };
            defer if (cwd_path) |p| alloc.free(p);
            if (cwd_path) |cwd| {
                try scanSkillRoot(alloc, &skills, &seen, cwd, ".pz", .project, .pi);
                try scanSkillRoot(alloc, &skills, &seen, cwd, ".agents", .project, .agents);
                try scanAncestorAgentSkills(alloc, &skills, &seen, cwd);
            }
        }
    }

    // The skills named by `--skill`: an explicit path always wins over a
    // discovered one, because the user asked for it by name. `--no-skills`
    // turns the loading off as well, the way pi's help says.
    if (!opts.no_discovery) {
        for (opts.extra_paths) |path| {
            const loaded = try loadFromPathAll(alloc, path);
            defer alloc.free(loaded);
            for (loaded) |info| try addSkill(alloc, &skills, &seen, info, .global);
        }
    }

    return try skills.toOwnedSlice(alloc);
}

/// Load one skill from a path the user named with `--skill`.
///
/// The path is a SKILL.md file, a directory that holds one, or a directory of
/// skill directories. A path that holds no skill is not an error: it yields
/// null, and the caller carries on with the skills it has.
pub fn loadFromPath(alloc: std.mem.Allocator, path: []const u8) !?SkillInfo {
    const stat = std.Io.Dir.cwd().statFile(iog.get(), path, .{}) catch |err| switch (err) {
        error.FileNotFound, error.NotDir, error.BadPathName => return null,
        else => return err,
    };

    if (stat.kind == .directory) {
        // A directory with a SKILL.md in it is one skill.
        if (try readSkillFile(alloc, path, "SKILL.md", basenameOf(path))) |info| return info;
        // Otherwise it is a directory of skills.
        var skills = std.ArrayList(SkillInfo).empty;
        // The first skill is returned; the remaining skills are freed below.
        defer skills.deinit(alloc);
        errdefer {
            for (skills.items) |s| freeSkill(alloc, s);
        }
        var seen = std.StringHashMap(usize).init(alloc);
        defer seen.deinit();
        try scanSkillDir(alloc, &skills, &seen, path, .global, .pi, 0);
        if (skills.items.len == 0) return null;
        for (skills.items[1..]) |s| freeSkill(alloc, s);
        return skills.items[0];
    }

    return try readSkillFile(alloc, "", path, basenameOf(path));
}

/// Load every skill a `--skill` path names. A file is one skill, a directory with a
/// SKILL.md in it is one skill, and any other directory is a directory of skills:
/// pi loads all of them, so returning only the first loses the rest.
pub fn loadFromPathAll(alloc: std.mem.Allocator, path: []const u8) ![]SkillInfo {
    const stat = std.Io.Dir.cwd().statFile(iog.get(), path, .{}) catch |err| switch (err) {
        error.FileNotFound, error.NotDir, error.BadPathName => return &.{},
        else => return err,
    };

    var out = std.ArrayList(SkillInfo).empty;
    errdefer {
        for (out.items) |s| freeSkill(alloc, s);
        out.deinit(alloc);
    }

    if (stat.kind == .directory) {
        if (try readSkillFile(alloc, path, "SKILL.md", basenameOf(path))) |info| {
            try out.append(alloc, info);
        } else {
            var seen = std.StringHashMap(usize).init(alloc);
            defer seen.deinit();
            try scanSkillDir(alloc, &out, &seen, path, .global, .pi, 0);
        }
    } else if (try readSkillFile(alloc, "", path, basenameOf(path))) |info| {
        try out.append(alloc, info);
    }

    return try out.toOwnedSlice(alloc);
}

/// Read one skill file and parse its frontmatter. `dir` is the directory the
/// file sits in, used only to build the label; an empty `dir` means the file
/// path is the file's own path (absolute, or relative to the cwd).
fn readSkillFile(alloc: std.mem.Allocator, dir: []const u8, file: []const u8, label: []const u8) !?SkillInfo {
    const handle = (if (dir.len == 0)
        try openSkillFileAtPath(file)
    else
        try openSkillFileInDir(dir, file)) orelse return null;
    defer handle.close(iog.get());

    const content = try iog.readFileAllocHandle(alloc, handle, max_file);
    defer alloc.free(content);

    if (!std.unicode.utf8ValidateSlice(content)) return error.InvalidUtf8;
    const parsed = (try parseFrontmatter(alloc, content)) orelse return null;
    errdefer freeParsed(alloc, parsed);
    // A skill needs a description (`skills.js:231-235, 252-254`).
    if (parsed.meta.description.len == 0) {
        freeParsed(alloc, parsed);
        return null;
    }

    const dir_name = try alloc.dupe(u8, label);
    errdefer alloc.free(dir_name);
    const path = if (dir.len == 0)
        try alloc.dupe(u8, file)
    else
        try std.fmt.allocPrint(alloc, "{s}{c}{s}", .{ dir, std.fs.path.sep, file });
    errdefer alloc.free(path);
    // pi's name rule (`skills.js:243-245`): the frontmatter name, or the
    // name of the directory the file sits in.
    var meta = parsed.meta;
    if (meta.name.len == 0) {
        meta.name = try alloc.dupe(u8, label);
    }
    return SkillInfo{
        .meta = meta,
        .dir_name = dir_name,
        .source = .global,
        .path = path,
    };
}

/// Open a skill file by path, absolute or relative to the working directory
/// (`--skill ./x.md`). The absolute-only API asserts on a relative path, so
/// go through the cwd handle, which takes both. Null when there is no such file.
fn openSkillFileAtPath(path: []const u8) !?std.Io.File {
    return iog.cwd().openFile(iog.get(), path, .{ .mode = .read_only }) catch |err| switch (err) {
        error.FileNotFound, error.NotDir, error.BadPathName => null,
        else => err,
    };
}

/// Open a skill file inside a directory. Null when there is no such file.
fn openSkillFileInDir(dir_path: []const u8, name: []const u8) !?std.Io.File {
    var dir = std.Io.Dir.cwd().openDir(iog.get(), dir_path, .{}) catch |err| switch (err) {
        error.FileNotFound, error.NotDir, error.BadPathName => return null,
        else => return err,
    };
    defer dir.close(iog.get());
    return dir.openFile(iog.get(), name, .{}) catch |err| switch (err) {
        error.FileNotFound, error.NotDir, error.BadPathName => null,
        else => err,
    };
}

/// The last path component of a path, without its extension.
fn basenameOf(path: []const u8) []const u8 {
    var base = path;
    if (std.mem.lastIndexOfScalar(u8, base, '/')) |sep| base = base[sep + 1 ..];
    if (std.mem.lastIndexOfScalar(u8, base, '\\')) |sep| base = base[sep + 1 ..];
    if (std.mem.lastIndexOfScalar(u8, base, '.')) |dot| {
        if (dot > 0) base = base[0..dot];
    }
    return base;
}

/// pi's two skill-directory rules (`package-manager.js:251-254`):
///
///   - a `.pi/skills` root contributes the `.md` files of the root itself
///   - an `.agents/skills` root contributes the `.md` files of its
///     subdirectories
///
/// and a directory that holds a `SKILL.md` is a skill on its own
/// (`skills.js:137-159`): the search stops there.
const SkillDirMode = enum { pi, agents };

/// How deep the search goes. A skill tree is a tree, not a chain, but a
/// runaway directory must not walk forever.
const max_skill_depth: u32 = 16;

/// One entry of a skills directory.
const SkillEntry = struct {
    name: []const u8,
    is_dir: bool,
};

/// The files of a directory come before its subdirectories, and each group is
/// sorted by name. pi reads the directory in the order the filesystem gives,
/// but a run that lists the same skills in a different order each time is a
/// run the user cannot read.
fn lessSkillEntry(_: void, a: SkillEntry, b: SkillEntry) bool {
    if (a.is_dir != b.is_dir) return !a.is_dir;
    return std.mem.lessThan(u8, a.name, b.name);
}

/// The name of a directory, with no extension stripped: a directory called
/// `my.skills` is called `my.skills`.
fn dirBaseName(path: []const u8) []const u8 {
    var base = path;
    if (std.mem.lastIndexOfScalar(u8, base, '/')) |sep| base = base[sep + 1 ..];
    if (std.mem.lastIndexOfScalar(u8, base, '\\')) |sep| base = base[sep + 1 ..];
    if (base.len == 0) return path;
    return base;
}

// Exact-path operational faults are available only in test builds.
pub const test_faults = if (@import("builtin").is_test) struct {
    pub const DirOpen = struct { path: []const u8, err: anyerror };
    pub threadlocal var dir_open: ?DirOpen = null;
} else struct {};

fn openSkillDir(dir_path: []const u8) !std.Io.Dir {
    if (@import("builtin").is_test) {
        if (test_faults.dir_open) |fault| {
            if (std.mem.eql(u8, fault.path, dir_path)) return fault.err;
        }
    }
    return std.Io.Dir.cwd().openDir(iog.get(), dir_path, .{ .iterate = true });
}

/// Walk one skills directory, and the directories under it.
fn scanSkillDir(
    alloc: std.mem.Allocator,
    skills: *std.ArrayList(SkillInfo),
    seen: *std.StringHashMap(usize),
    dir_path: []const u8,
    source: Source,
    mode: SkillDirMode,
    depth: u32,
) !void {
    if (depth > max_skill_depth) return;

    var dir = openSkillDir(dir_path) catch |err| switch (err) {
        error.FileNotFound, error.NotDir, error.BadPathName => return,
        else => return err,
    };
    defer dir.close(iog.get());

    // A directory that holds a SKILL.md IS the skill: pi stops the search
    // there (`skills.js:137-159`).
    if (try readSkillFile(alloc, dir_path, "SKILL.md", dirBaseName(dir_path))) |info| {
        try addSkill(alloc, skills, seen, info, source);
        return;
    }

    var entries = std.ArrayList(SkillEntry).empty;
    defer {
        for (entries.items) |e| alloc.free(e.name);
        entries.deinit(alloc);
    }
    {
        var iter = dir.iterate();
        while (try iter.next(iog.get())) |entry| {
            // pi skips the entries whose name starts with a dot.
            if (std.mem.startsWith(u8, entry.name, ".")) continue;
            if (entry.kind == .directory) {
                const name = try alloc.dupe(u8, entry.name);
                errdefer alloc.free(name);
                try entries.append(alloc, .{ .name = name, .is_dir = true });
            } else if (entry.kind == .file and std.mem.endsWith(u8, entry.name, ".md")) {
                const name = try alloc.dupe(u8, entry.name);
                errdefer alloc.free(name);
                try entries.append(alloc, .{ .name = name, .is_dir = false });
            }
        }
    }
    std.mem.sort(SkillEntry, entries.items, {}, lessSkillEntry);

    for (entries.items) |entry| {
        if (entry.is_dir) {
            const sub = try std.fmt.allocPrint(alloc, "{s}{c}{s}", .{ dir_path, std.fs.path.sep, entry.name });
            defer alloc.free(sub);
            try scanSkillDir(alloc, skills, seen, sub, source, mode, depth + 1);
            continue;
        }
        // The `.md` files of the root are skills in a `.pi/skills` root; in an
        // `.agents/skills` root it is the `.md` files of the subdirectories
        // that are skills.
        const wanted = switch (mode) {
            .pi => depth == 0,
            .agents => depth > 0,
        };
        if (!wanted) continue;
        if (try readSkillFile(alloc, dir_path, entry.name, dirBaseName(dir_path))) |info| {
            try addSkill(alloc, skills, seen, info, source);
        }
    }
}

/// Add a skill to the list, replacing one of the same name.
/// The skills of one root: the `skills` directory under a `.pz` or an
/// `.agents` directory.
fn scanSkillRoot(
    alloc: std.mem.Allocator,
    skills: *std.ArrayList(SkillInfo),
    seen: *std.StringHashMap(usize),
    base: []const u8,
    dir_name: []const u8,
    source: Source,
    mode: SkillDirMode,
) !void {
    const root = try std.fmt.allocPrint(
        alloc,
        "{s}{c}{s}{c}skills",
        .{ base, std.fs.path.sep, dir_name, std.fs.path.sep },
    );
    defer alloc.free(root);
    try scanSkillDir(alloc, skills, seen, root, source, mode, 0);
}

/// The `.agents/skills` directories of the project and of every directory
/// above it, up to the git root (`package-manager.js:287-303`).
fn scanAncestorAgentSkills(
    alloc: std.mem.Allocator,
    skills: *std.ArrayList(SkillInfo),
    seen: *std.StringHashMap(usize),
    cwd: []const u8,
) !void {
    const git_root = try findGitRepoRoot(alloc, cwd);
    defer if (git_root) |g| alloc.free(g);

    var dir_path = cwd;
    while (true) {
        const root = try std.fmt.allocPrint(
            alloc,
            "{s}{c}.agents{c}skills",
            .{ dir_path, std.fs.path.sep, std.fs.path.sep },
        );
        defer alloc.free(root);
        try scanSkillDir(alloc, skills, seen, root, .project, .agents, 0);

        if (git_root) |g| {
            if (std.mem.eql(u8, dir_path, g)) break;
        }
        const parent = std.fs.path.dirname(dir_path) orelse break;
        if (parent.len == 0 or std.mem.eql(u8, parent, dir_path)) break;
        dir_path = parent;
    }
}

/// The git root of a directory: the nearest directory at or above it that
/// holds a `.git` (`package-manager.js:274-286`).
fn findGitRepoRoot(alloc: std.mem.Allocator, start: []const u8) !?[]u8 {
    var dir_path = start;
    while (true) {
        const marker = try std.fmt.allocPrint(alloc, "{s}{c}.git", .{ dir_path, std.fs.path.sep });
        defer alloc.free(marker);
        const stat = (std.Io.Dir.cwd().statFile(iog.get(), marker, .{}) catch |err| switch (err) {
            error.FileNotFound, error.NotDir, error.BadPathName => null,
            else => return err,
        }) orelse null;
        if (stat) |s| {
            if (s.kind == .directory or s.kind == .file) {
                return try alloc.dupe(u8, dir_path);
            }
        }
        const parent = std.fs.path.dirname(dir_path) orelse return null;
        if (parent.len == 0 or std.mem.eql(u8, parent, dir_path)) return null;
        dir_path = parent;
    }
}

fn addSkill(
    alloc: std.mem.Allocator,
    skills: *std.ArrayList(SkillInfo),
    seen: *std.StringHashMap(usize),
    info: SkillInfo,
    source: Source,
) !void {
    var skill = info;
    errdefer freeSkill(alloc, skill);
    skill.source = source;
    if (seen.getEntry(skill.dir_name)) |entry| {
        const idx = entry.value_ptr.*;
        entry.key_ptr.* = skill.dir_name;
        // The project wins over the user's.
        freeSkill(alloc, skills.items[idx]);
        skills.items[idx] = skill;
    } else {
        try seen.put(skill.dir_name, skills.items.len);
        try skills.append(alloc, skill);
    }
}

fn freeSkill(alloc: std.mem.Allocator, s: SkillInfo) void {
    alloc.free(s.dir_name);
    if (s.path.len > 0) alloc.free(s.path);
    if (s.meta.body.len > 0) alloc.free(s.meta.body);
    if (s.meta.name.len > 0) alloc.free(s.meta.name);
    if (s.meta.description.len > 0) alloc.free(s.meta.description);
}

/// Free one skill and the strings it owns.
pub fn freeSkillInfo(alloc: std.mem.Allocator, s: SkillInfo) void {
    freeSkill(alloc, s);
}

/// Free the parts of a parsed frontmatter that the parser allocated.
pub fn freeParsed(alloc: std.mem.Allocator, r: FrontmatterResult) void {
    if (r.meta.body.len > 0) alloc.free(r.meta.body);
    if (r.meta.name.len > 0) alloc.free(r.meta.name);
    if (r.meta.description.len > 0) alloc.free(r.meta.description);
}

pub fn freeSkills(alloc: std.mem.Allocator, skills: []SkillInfo) void {
    for (skills) |s| freeSkill(alloc, s);
    alloc.free(skills);
}

test "parseFrontmatter: valid" {
    const input =
        \\---
        \\name: 'my-skill'
        \\description: 'A test skill'
        \\disable_model_invocation: true
        \\user_invocable: false
        \\---
        \\Hello body
    ;
    const result = try parseFrontmatter(std.testing.allocator, input);
    defer {
        if (result) |r| {
            std.testing.allocator.free(r.meta.body);
            std.testing.allocator.free(r.meta.name);
            std.testing.allocator.free(r.meta.description);
        }
    }
    try std.testing.expect(result != null);
    const r = result.?;
    try std.testing.expectEqualStrings("my-skill", r.meta.name);
    try std.testing.expectEqualStrings("A test skill", r.meta.description);
    try std.testing.expect(r.meta.disable_model_invocation);
    try std.testing.expectEqual(false, r.meta.user_invocable.?);
    try std.testing.expectEqualStrings("Hello body", r.meta.body);
}

test "parseFrontmatter: the pi hyphenated keys" {
    const input =
        \\---
        \\name: 'pi-skill'
        \\disable-model-invocation: true
        \\user-invocable: true
        \\---
        \\Hello body
    ;
    const result = try parseFrontmatter(std.testing.allocator, input);
    defer freeParsed(std.testing.allocator, result.?);
    const r = result.?;
    try std.testing.expect(r.meta.disable_model_invocation);
    try std.testing.expectEqual(true, r.meta.user_invocable.?);
    try std.testing.expect(userInvocable(r.meta));
    try std.testing.expect(!modelVisible(r.meta));
}

test "parseFrontmatter: an absent user-invocable leaves the skill the user's" {
    const input =
        \\---
        \\name: 'plain'
        \\---
        \\Hello body
    ;
    const result = try parseFrontmatter(std.testing.allocator, input);
    defer freeParsed(std.testing.allocator, result.?);
    const r = result.?;
    try std.testing.expectEqual(@as(?bool, null), r.meta.user_invocable);
    try std.testing.expect(userInvocable(r.meta));
    try std.testing.expect(modelVisible(r.meta));
}

test "parseFrontmatter: missing" {
    const result = try parseFrontmatter(std.testing.allocator, "no frontmatter here");
    try std.testing.expect(result == null);
}

test "parseFrontmatter: BOM" {
    const input = "\xEF\xBB\xBF---\nname: bomtest\n---\nbody";
    const result = try parseFrontmatter(std.testing.allocator, input);
    defer {
        if (result) |r| {
            std.testing.allocator.free(r.meta.body);
            std.testing.allocator.free(r.meta.name);
        }
    }
    try std.testing.expect(result != null);
    try std.testing.expectEqualStrings("bomtest", result.?.meta.name);
    try std.testing.expectEqualStrings("body", result.?.meta.body);
}

test "parseFrontmatter: CRLF" {
    const input = "---\r\nname: 'crlf'\r\ndescription: 'desc'\r\n---\r\nbody\r\n";
    const result = try parseFrontmatter(std.testing.allocator, input);
    defer {
        if (result) |r| {
            std.testing.allocator.free(r.meta.body);
            std.testing.allocator.free(r.meta.name);
            std.testing.allocator.free(r.meta.description);
        }
    }
    try std.testing.expect(result != null);
    try std.testing.expectEqualStrings("crlf", result.?.meta.name);
    try std.testing.expectEqualStrings("desc", result.?.meta.description);
}

test "parseFrontmatter: no closing fence" {
    const input = "---\nname: test\nno closing fence";
    // A frontmatter that is there but does not parse is an error, not a skill
    // that is quietly skipped.
    try std.testing.expectError(
        error.InvalidSkillFile,
        parseFrontmatter(std.testing.allocator, input),
    );
}

test "parseFrontmatter: oversized" {
    const alloc = std.testing.allocator;
    // >4KB frontmatter block
    // Build: "---\n" + 4100 x's + "\n---\nbody"
var list: std.ArrayListUnmanaged(u8) = .empty;
    defer list.deinit(alloc);
    try list.appendSlice(alloc, "---\n");
    try list.appendNTimes(alloc, 'x', 4100);
    try list.append(alloc, '\n');
    try list.appendSlice(alloc, "---\nbody");
    try std.testing.expectError(
        error.InvalidSkillFile,
        parseFrontmatter(alloc, list.items),
    );
}

test "isValidDirName: valid" {
    try std.testing.expect(isValidDirName("my-skill"));
    try std.testing.expect(isValidDirName("skill_v2.0"));
    try std.testing.expect(isValidDirName("ABC123"));
    try std.testing.expect(isValidDirName("a"));
}

test "isValidDirName: invalid" {
    try std.testing.expect(!isValidDirName(""));
    try std.testing.expect(!isValidDirName("foo/bar"));
    try std.testing.expect(!isValidDirName("has space"));
    try std.testing.expect(!isValidDirName("no@special"));
}

// --- CTX-09 RED: the search finds what pi finds ---

/// A file in a temporary tree, with the directories of its path made first.
fn writeAt(tmp: *std.testing.TmpDir, path: []const u8, data: []const u8) !void {
    if (std.fs.path.dirname(path)) |dir| {
        if (dir.len > 0) try tmp.dir.createDirPath(iog.get(), dir);
    }
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = path, .data = data });
}

/// A skill file with a name and a description.
fn writeSkillAt(tmp: *std.testing.TmpDir, path: []const u8, name: []const u8, description: []const u8) !void {
    const alloc = std.testing.allocator;
    const data = try std.fmt.allocPrint(
        alloc,
        "---\nname: {s}\ndescription: {s}\n---\nThe body of {s}\n",
        .{ name, description, name },
    );
    defer alloc.free(data);
    try writeAt(tmp, path, data);
}

/// The home of a temporary tree.
fn tmpHome(alloc: std.mem.Allocator, tmp: *std.testing.TmpDir) ![]u8 {
    return iog.realpathAlloc(alloc, tmp.dir, ".");
}

test "the search finds a skill in a subdirectory of the skills directory" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmpHome(alloc, &tmp);
    defer alloc.free(home);

    try writeSkillAt(&tmp, ".pz/skills/group/deep/SKILL.md", "deep", "A skill under a group");

    const skills = try discoverAndReadWith(alloc, home, .{ .project_trusted = false });
    defer freeSkills(alloc, skills);

    try std.testing.expectEqual(@as(usize, 1), skills.len);
    try std.testing.expectEqualStrings("deep", skills[0].meta.name);
    try std.testing.expectEqualStrings("deep", skills[0].dir_name);
    try std.testing.expectEqual(Source.global, skills[0].source);
}

test "the search finds a markdown file in the root of the skills directory" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmpHome(alloc, &tmp);
    defer alloc.free(home);

    try writeSkillAt(&tmp, ".pz/skills/root-skill.md", "root-skill", "A skill of its own");

    const skills = try discoverAndReadWith(alloc, home, .{ .project_trusted = false });
    defer freeSkills(alloc, skills);

    try std.testing.expectEqual(@as(usize, 1), skills.len);
    try std.testing.expectEqualStrings("root-skill", skills[0].meta.name);
    try std.testing.expectEqualStrings("skills", skills[0].dir_name);
}

test "a markdown file in the root of the skills directory without a description is not a skill" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmpHome(alloc, &tmp);
    defer alloc.free(home);

    try writeAt(&tmp, ".pz/skills/notes.md", "---\nname: notes\n---\nJust a note\n");

    const skills = try discoverAndReadWith(alloc, home, .{ .project_trusted = false });
    defer freeSkills(alloc, skills);

    try std.testing.expectEqual(@as(usize, 0), skills.len);
}

test "the search finds the shared skills of the .agents directory" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmpHome(alloc, &tmp);
    defer alloc.free(home);

    try writeSkillAt(&tmp, ".agents/skills/shared/SKILL.md", "shared", "A shared skill");

    const skills = try discoverAndReadWith(alloc, home, .{ .project_trusted = false });
    defer freeSkills(alloc, skills);

    try std.testing.expectEqual(@as(usize, 1), skills.len);
    try std.testing.expectEqualStrings("shared", skills[0].meta.name);
    try std.testing.expectEqual(Source.global, skills[0].source);
}

test "the shared skills directory holds the markdown files of a subdirectory" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmpHome(alloc, &tmp);
    defer alloc.free(home);

    try writeSkillAt(&tmp, ".agents/skills/top.md", "top", "At the top");
    try writeSkillAt(&tmp, ".agents/skills/group/nested.md", "nested", "In a group");

    const skills = try discoverAndReadWith(alloc, home, .{ .project_trusted = false });
    defer freeSkills(alloc, skills);

    try std.testing.expectEqual(@as(usize, 1), skills.len);
    try std.testing.expectEqualStrings("nested", skills[0].meta.name);
}

test "the skills of a run come in the same order every time" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmpHome(alloc, &tmp);
    defer alloc.free(home);

    try writeSkillAt(&tmp, ".pz/skills/a.md", "aaa", "The first");
    try writeSkillAt(&tmp, ".pz/skills/a/SKILL.md", "bbb", "The second");
    try writeSkillAt(&tmp, ".pz/skills/b/SKILL.md", "ccc", "The third");
    try writeSkillAt(&tmp, ".pz/skills/z/deep/SKILL.md", "ddd", "The fourth");

    const skills = try discoverAndReadWith(alloc, home, .{ .project_trusted = false });
    defer freeSkills(alloc, skills);

    try std.testing.expectEqual(@as(usize, 4), skills.len);
    try std.testing.expectEqualStrings("aaa", skills[0].meta.name);
    try std.testing.expectEqualStrings("bbb", skills[1].meta.name);
    try std.testing.expectEqualStrings("ccc", skills[2].meta.name);
    try std.testing.expectEqualStrings("ddd", skills[3].meta.name);

    const again = try discoverAndReadWith(alloc, home, .{ .project_trusted = false });
    defer freeSkills(alloc, again);
    try std.testing.expectEqual(@as(usize, 4), again.len);
    for (skills, again) |a, b| {
        try std.testing.expectEqualStrings(a.meta.name, b.meta.name);
    }
}

fn skillOwnershipCase(alloc: std.mem.Allocator, path: []const u8, expected_path: []const u8) !void {
    const info = (try loadFromPath(alloc, path)) orelse return error.TestUnexpectedResult;
    defer freeSkillInfo(alloc, info);
    const summary = try std.fmt.allocPrint(
        alloc,
        "{s}|{s}|{s}|{s}|{s}|{}|{}|{}",
        .{
            info.meta.name,
            info.meta.description,
            std.mem.trim(u8, info.meta.body, "\r\n"),
            info.dir_name,
            @tagName(info.source),
            info.meta.disable_model_invocation,
            info.meta.user_invocable.?,
            std.mem.eql(u8, expected_path, info.path),
        },
    );
    defer alloc.free(summary);
    try (@import("ohsnap"){}).snap(@src(),
        \\[]u8
        \\  "alpha|First skill|Use alpha|alpha|global|true|false|true"
    ).expectEqual(summary);
}

const ownership_skill = "---\nname: alpha\ndescription: First skill\ndisable-model-invocation: true\nuser-invocable: false\n---\nUse alpha\n";

test "RO01 skill metadata survives loading and releases partial allocation failures" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeAt(&tmp, "alpha/SKILL.md", ownership_skill);
    const root = try tmpHome(alloc, &tmp);
    defer alloc.free(root);
    const path = try std.fs.path.join(alloc, &.{ root, "alpha" });
    defer alloc.free(path);
    const expected_path = try std.fs.path.join(alloc, &.{ path, "SKILL.md" });
    defer alloc.free(expected_path);
    try std.testing.checkAllAllocationFailures(alloc, skillOwnershipCase, .{ path, expected_path });
}

test "RO01 unnamed skill owns its fallback name through allocation failures" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeAt(&tmp, "alpha/SKILL.md", "---\ndescription: First skill\ndisable-model-invocation: true\nuser-invocable: false\n---\nUse alpha\n");
    const root = try tmpHome(alloc, &tmp);
    defer alloc.free(root);
    const path = try std.fs.path.join(alloc, &.{ root, "alpha" });
    defer alloc.free(path);
    const expected_path = try std.fs.path.join(alloc, &.{ path, "SKILL.md" });
    defer alloc.free(expected_path);
    try std.testing.checkAllAllocationFailures(alloc, skillOwnershipCase, .{ path, expected_path });
}

test "RO01 directory without SKILL.md releases unreturned skills and allocation failures" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeAt(&tmp, "bundle/alpha/SKILL.md", ownership_skill);
    try writeSkillAt(&tmp, "bundle/beta/SKILL.md", "beta", "Second skill");
    const root = try tmpHome(alloc, &tmp);
    defer alloc.free(root);
    const path = try std.fs.path.join(alloc, &.{ root, "bundle" });
    defer alloc.free(path);
    const expected_path = try std.fs.path.join(alloc, &.{ path, "alpha", "SKILL.md" });
    defer alloc.free(expected_path);
    try std.testing.checkAllAllocationFailures(alloc, skillOwnershipCase, .{ path, expected_path });
}


// `--skill <dir>` names a directory of skills: pi loads all of them. Returning
// only the first silently dropped the rest.
test "OPT-23 a --skill directory loads every skill in it" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeAt(&tmp, "bundle/alpha/SKILL.md", ownership_skill);
    try writeSkillAt(&tmp, "bundle/beta/SKILL.md", "beta", "Second skill");
    const root = try tmpHome(alloc, &tmp);
    defer alloc.free(root);
    const path = try std.fs.path.join(alloc, &.{ root, "bundle" });
    defer alloc.free(path);

    const skills = try loadFromPathAll(alloc, path);
    defer {
        for (skills) |skill_info| freeSkill(alloc, skill_info);
        alloc.free(skills);
    }
    try std.testing.expectEqual(@as(usize, 2), skills.len);
}

// `--skill ./my-skill.md` names a file by a relative path. The file open used
// the absolute-path API, which asserts (a ReleaseSafe panic) on a relative
// path instead of resolving it against the working directory.
test "a --skill file named by a relative path loads against the working directory" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeSkillAt(&tmp, "rel-skill.md", "rel-skill", "Relative skill file");
    var root = try tmp.dir.openDir(iog.get(), ".", .{});
    defer root.close(iog.get());
    var guard = try @import("tools/path_guard.zig").CwdGuard.enter(root);
    defer guard.deinit();

    const skills = try loadFromPathAll(alloc, "rel-skill.md");
    defer {
        for (skills) |skill_info| freeSkill(alloc, skill_info);
        alloc.free(skills);
    }
    try std.testing.expectEqual(@as(usize, 1), skills.len);
    try std.testing.expectEqualStrings("rel-skill", skills[0].meta.name);

    const one = (try loadFromPath(alloc, "rel-skill.md")) orelse return error.TestUnexpectedResult;
    defer freeSkillInfo(alloc, one);
    try std.testing.expectEqualStrings("rel-skill", one.meta.name);
}

test "RO01 absent optional skill paths and empty directories remain absent" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(iog.get(), "empty");
    const root = try tmpHome(alloc, &tmp);
    defer alloc.free(root);
    for ([_][]const u8{ "missing", "empty" }) |name| {
        const path = try std.fs.path.join(alloc, &.{ root, name });
        defer alloc.free(path);
        const info = try loadFromPath(alloc, path);
        defer if (info) |owned| freeSkillInfo(alloc, owned);
        try std.testing.expect(info == null);
    }
}

fn duplicateNameOwnershipCase(alloc: std.mem.Allocator) !void {
    const parsed = (try parseFrontmatter(alloc, "---\nname: first\nname: 'last'\n---\nUse last")) orelse return error.TestUnexpectedResult;
    defer freeParsed(alloc, parsed);
    const summary = try std.fmt.allocPrint(
        alloc,
        "{s}|{s}|{s}|{s}|{}|{?}",
        .{
            parsed.meta.name,
            parsed.meta.description,
            parsed.meta.body,
            parsed.body,
            parsed.meta.disable_model_invocation,
            parsed.meta.user_invocable,
        },
    );
    defer alloc.free(summary);
    try (@import("ohsnap"){}).snap(@src(),
        \\[]u8
        \\  "last||Use last|Use last|false|null"
    ).expectEqual(summary);
}

test "RO02 duplicate name preserves the last value through allocation failures" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, duplicateNameOwnershipCase, .{});
}

fn duplicateDescriptionOwnershipCase(alloc: std.mem.Allocator) !void {
    const parsed = (try parseFrontmatter(alloc, "---\ndescription: first\ndescription: 'Last description'\n---\nDescription body")) orelse return error.TestUnexpectedResult;
    defer freeParsed(alloc, parsed);
    const summary = try std.fmt.allocPrint(
        alloc,
        "{s}|{s}|{s}|{s}|{}|{?}",
        .{
            parsed.meta.name,
            parsed.meta.description,
            parsed.meta.body,
            parsed.body,
            parsed.meta.disable_model_invocation,
            parsed.meta.user_invocable,
        },
    );
    defer alloc.free(summary);
    try (@import("ohsnap"){}).snap(@src(),
        \\[]u8
        \\  "|Last description|Description body|Description body|false|null"
    ).expectEqual(summary);
}

test "RO02 duplicate description preserves the last value through allocation failures" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, duplicateDescriptionOwnershipCase, .{});
}
