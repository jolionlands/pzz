//! pz-owned git worktrees: the owner's `pi-worktree` 1.3.3 package (row P27),
//! native.
//!
//! Pi loads the package's `extensions/worktree.ts`, which registers four slash
//! commands (`/worktree`, `/worktree-create`, `/worktree-destroy`,
//! `/worktree-list`) and the `--worktree` flag. pz cannot run a TypeScript
//! extension, so the four commands and the flag are native here, and a
//! Pi-profile run publishes them exactly when it would have loaded the package
//! (`Availability`).
//!
//! Every text below is the package's. The published source is
//! `.pi-ref/packages/pi-worktree@1.3.3/extensions/worktree.ts` at `7613250`;
//! `file:line` citations name it.
//!
//! ## The naming and location rule
//!
//! A worktree pz owns is all three of:
//!
//!   * at `<repo root>/<dir>/<name>`, where `<dir>` is the `dir` of the
//!     project's `.pi/worktree.json` and `".worktrees"` when the file is
//!     absent (`getWorktreeDir`, `:184-190`: `resolve(repoRoot,
//!     expandHome(config.dir ?? ".worktrees"))`);
//!   * on the branch `<branchPrefix><name>`, `"worktree/"` by default
//!     (`getBranchPrefix`, `:192-194`); and
//!   * reported by `git worktree list --porcelain` at that path.
//!
//! The repo root is `dirname` of `git rev-parse --path-format=absolute
//! --git-common-dir` (`getRepoRoot`, `:145-155`), so the rule answers the same
//! way from inside a worktree. A name matches `/^[a-zA-Z0-9_-]+$/`
//! (`handleCreate`, `:487`); the refusal when it does not is the package's
//! (`:488-493`).
//!
//! ## What destroy refuses
//!
//! The package confirm-then-force-removes: `ctx.ui.confirm("Destroy
//! worktree?", ...)` at `:531-534`, then `git worktree remove --force` and
//! `git branch -D` (`:549-575`). pz has no modal confirm in this path, and row
//! P27's captured acceptance requires that unsafe cleanup be refused and dirty
//! data retained, so the confirmation is replaced by three checks that keep
//! the same guarantee:
//!
//!   * uncommitted changes (tracked or untracked) — `git status --porcelain`
//!     is not empty, and the worktree is left exactly as it is;
//!   * commits that are neither pushed nor merged — `git rev-list --count HEAD
//!     --not --remotes <base>` is not zero, where `<base>` is the run's HEAD;
//!   * the worktree the run is standing in, which would delete the run's own
//!     working directory.
//!
//! Once those pass nothing can be lost, so destroy removes the worktree and
//! deletes the branch the way the package does.
//!
//! ## Selecting
//!
//! `/worktree <name>` and `--worktree <name>` make the worktree the run's
//! working directory: the process cwd moves there, which is what every tool,
//! the session directory and the footer read.
const std = @import("std");
const builtin = @import("builtin");
const iog = @import("iog");

const Allocator = std.mem.Allocator;
const is_windows = builtin.os.tag == .windows;

/// `config.dir ?? ".worktrees"` (`getWorktreeDir`, extensions/worktree.ts:184-190):
/// the directory pz puts its worktrees in, under the repository root.
pub const dir_name = ".worktrees";
/// `config.branchPrefix ?? "worktree/"` (`getBranchPrefix`, extensions/worktree.ts:192-194).
pub const branch_prefix = "worktree/";
/// The project configuration file the package reads (`loadConfig`,
/// extensions/worktree.ts:167-177), relative to the repository root.
pub const config_path = ".pi/worktree.json";
/// `/^[a-zA-Z0-9_-]+$/` (`handleCreate`, extensions/worktree.ts:487) bounds a
/// name to characters only; this bounds the allocation a runaway name would need.
pub const max_name = 1024;

pub const Error = error{
    OutOfMemory,
    /// `git` could not be started at all (not on PATH).
    GitMissing,
    /// A git command exited non-zero, or answered something unreadable.
    GitFailed,
    /// The process cwd is not inside a git repository.
    NotAGitRepo,
    /// The name is not one path segment pz may own.
    InvalidName,
    /// A pz worktree with that name is already registered or on disk.
    Exists,
    /// No pz worktree has that name.
    Missing,
    /// The path git reports is not the one the name derives.
    NotOwned,
    /// The worktree has uncommitted changes.
    Dirty,
    /// The worktree has commits that are neither pushed nor merged.
    Unpushed,
    /// The worktree is the run's own working directory.
    InPlace,
    /// The repository has no commit to branch from yet.
    NoHead,
};

// ---------------------------------------------------------------------------
// git, through one injected runner.
// ---------------------------------------------------------------------------

pub const Ran = struct {
    stdout: []u8,
    stderr: []u8,
    /// The exit code; null when the child did not exit normally.
    code: ?i32,

    pub fn deinit(self: Ran, alloc: Allocator) void {
        alloc.free(self.stdout);
        alloc.free(self.stderr);
    }

    pub fn ok(self: Ran) bool {
        return (self.code orelse -1) == 0;
    }
};

pub const Runner = struct {
    context: ?*anyopaque = null,
    run_fn: *const fn (context: ?*anyopaque, alloc: Allocator, argv: []const []const u8) Error!Ran,

    pub fn run(self: Runner, alloc: Allocator, argv: []const []const u8) Error!Ran {
        return self.run_fn(self.context, alloc, argv);
    }
};

/// The most any git answer may hold. `worktree list`, `status` and `rev-list`
/// are small; this only stops a runaway child from eating the process.
pub const max_output = 8 * 1024 * 1024;

/// The system `git`: no console window, bounded output, the inherited cwd.
pub const system_runner: Runner = .{ .run_fn = runSystem };

fn runSystem(_: ?*anyopaque, alloc: Allocator, argv: []const []const u8) Error!Ran {
    const result = std.process.run(alloc, iog.get(), .{
        .argv = argv,
        .stdout_limit = .limited(max_output),
        .stderr_limit = .limited(max_output),
        .create_no_window = true,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.StreamTooLong => return error.GitFailed,
        else => return error.GitMissing,
    };
    const code: ?i32 = switch (result.term) {
        .exited => |c| c,
        else => null,
    };
    return .{ .stdout = result.stdout, .stderr = result.stderr, .code = code };
}

/// One session of git calls: the runner, and what the last refusal said.
pub const Host = struct {
    alloc: Allocator,
    runner: Runner,
    /// The first line of the last non-zero git answer; owned, replaced per
    /// refusal, so an error text can say what git said.
    last: []u8 = &.{},
    /// The count the last refusal found: changed paths, or commits that are
    /// neither pushed nor merged. Zero when the refusal has no count.
    count: usize = 0,

    pub fn init(alloc: Allocator, runner: Runner) Host {
        return .{ .alloc = alloc, .runner = runner };
    }

    pub fn deinit(self: *Host) void {
        if (self.last.len != 0) self.alloc.free(self.last);
        self.last = &.{};
    }

    /// Remember what git said. The text is one line, so a report stays one line.
    fn remember(self: *Host, stderr: []const u8) Error!void {
        if (self.last.len != 0) self.alloc.free(self.last);
        self.last = &.{};
        const line = firstLine(stderr);
        self.last = try self.alloc.dupe(u8, line);
    }

    fn forget(self: *Host) void {
        if (self.last.len != 0) self.alloc.free(self.last);
        self.last = &.{};
        self.count = 0;
    }
};

fn firstLine(text: []const u8) []const u8 {
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    const end = std.mem.indexOfAny(u8, trimmed, "\r\n") orelse trimmed.len;
    return trimmed[0..@min(end, 200)];
}

fn trimDup(alloc: Allocator, text: []const u8) Error![]u8 {
    return alloc.dupe(u8, std.mem.trim(u8, text, " \t\r\n")) catch error.OutOfMemory;
}

/// `git <args>`, or `git -C <dir> <args>`. An absolute `-C` is the only way pz
/// changes the directory of a git call: the program's own cwd is the run's, and
/// a worktree that is not the run's must not be entered.
fn git(host: *Host, dir: ?[]const u8, args: []const []const u8) Error!Ran {
    var argv: [10][]const u8 = undefined;
    var n: usize = 0;
    argv[n] = "git";
    n += 1;
    if (dir) |d| {
        argv[n] = "-C";
        n += 1;
        argv[n] = d;
        n += 1;
    }
    if (n + args.len > argv.len) return error.GitFailed;
    @memcpy(argv[n..][0..args.len], args);
    n += args.len;
    return host.runner.run(host.alloc, argv[0..n]);
}

/// Run git and require success, keeping git's own words for a refusal.
fn gitExpected(host: *Host, dir: ?[]const u8, args: []const []const u8) Error!void {
    const ran = try git(host, dir, args);
    defer ran.deinit(host.alloc);
    if (ran.ok()) return;
    try host.remember(ran.stderr);
    return error.GitFailed;
}

/// Run git, require success, and take the trimmed stdout.
fn gitText(host: *Host, dir: ?[]const u8, args: []const []const u8) Error![]u8 {
    const ran = try git(host, dir, args);
    defer ran.deinit(host.alloc);
    if (!ran.ok()) {
        try host.remember(ran.stderr);
        return error.GitFailed;
    }
    return trimDup(host.alloc, ran.stdout);
}

// ---------------------------------------------------------------------------
// Paths: `/` everywhere, and case-insensitive only where the file system is.
// ---------------------------------------------------------------------------

/// A path without its trailing separators, so a path git printed and a path pz
/// built compare equal. A drive root (`C:/`) keeps its separator.
fn stripTrailing(path: []const u8) []const u8 {
    var end = path.len;
    while (end > 1 and (path[end - 1] == '/' or path[end - 1] == '\\') and path[end - 2] != ':') end -= 1;
    return path[0..end];
}

pub fn pathsEqual(a: []const u8, b: []const u8) bool {
    const x = stripTrailing(a);
    const y = stripTrailing(b);
    if (x.len != y.len) return false;
    for (x, y) |ca, cb| {
        if (ca == cb) continue;
        // A path pz built uses `/`; the same path from the file system or from
        // `git rev-parse` may use the host's separator.
        if ((ca == '/' or ca == '\\') and (cb == '/' or cb == '\\')) continue;
        if (is_windows and std.ascii.toLower(ca) == std.ascii.toLower(cb)) continue;
        return false;
    }
    return true;
}

/// `\\` becomes `/`, so a path git printed and a path pz built compare equal.
/// The buffer keeps its length: the caller still frees what it allocated.
fn normalizeInPlace(buf: []u8) []u8 {
    if (is_windows) {
        for (buf) |*c| if (c.* == '\\') {
            c.* = '/';
        };
    }
    return buf;
}

fn normalizeAlloc(alloc: Allocator, path: []const u8) Error![]u8 {
    const copy = alloc.dupe(u8, path) catch return error.OutOfMemory;
    return normalizeInPlace(copy);
}

/// The package's name rule: `/^[a-zA-Z0-9_-]+$/` (`handleCreate`,
/// extensions/worktree.ts:487). It keeps `..`, `a/b`, a drive letter and an
/// absolute path out of the namespace; a leading `.` or `-` is a name the
/// package accepts, so pz accepts it too.
pub fn validName(name: []const u8) bool {
    if (name.len == 0 or name.len > max_name) return false;
    for (name) |c| {
        if (std.ascii.isAlphanumeric(c)) continue;
        if (c == '_' or c == '-') continue;
        return false;
    }
    return true;
}

/// `"Name must be alphanumeric with hyphens/underscores only"`
/// (`handleCreate`, extensions/worktree.ts:488-493).
pub const invalid_name_text = "Name must be alphanumeric with hyphens/underscores only";

/// `generateName` (`extensions/worktree.ts:16-124`): one adjective, one noun,
/// joined with `-`. The two word lists are the package's, in its order.
pub const adjectives = [_][]const u8{
    "bright", "calm",  "cool",  "dark",  "dry",   "fast",  "firm", "flat",  "fresh", "gold",
    "green",  "keen",  "kind",  "late",  "lean",  "live",  "long", "loud",  "neat",  "new",
    "nice",   "odd",   "old",   "pale",  "pink",  "pure",  "rare", "raw",   "red",   "rich",
    "ripe",   "safe",  "shy",   "slim",  "slow",  "soft",  "sour", "tall",  "thin",  "warm",
    "weak",   "wide",  "wild",  "wise",  "bold",  "cold",  "deep", "fair",  "free",  "glad",
};
pub const nouns = [_][]const u8{
    "ant",  "ape",  "bat",  "bee",  "bug",  "cat",  "cod",  "cow",  "cub",  "doe",
    "dog",  "eel",  "elk",  "emu",  "ewe",  "fly",  "fox",  "gnu",  "hen",  "hog",
    "jay",  "kit",  "koi",  "lark", "lynx", "moth", "mule", "newt", "owl",  "pika",
    "pony", "pug",  "ram",  "ray",  "seal", "slug", "swan", "toad", "wasp", "wren",
    "yak",  "bass", "bear", "boar", "buck", "bull", "carp", "clam", "colt", "crab",
};

/// `generateName`: `` `${adj}-${noun}` `` (`extensions/worktree.ts:120-124`).
/// `pick` returns a value in `0..n`, so a test can make the choice deterministic.
pub fn generateName(alloc: Allocator, pick: *const fn (n: usize) usize) Error![]u8 {
    const adj = adjectives[pick(adjectives.len)];
    const noun = nouns[pick(nouns.len)];
    return std.fmt.allocPrint(alloc, "{s}-{s}", .{ adj, noun }) catch error.OutOfMemory;
}

fn randomIndex(n: usize) usize {
    var bytes: [8]u8 = undefined;
    iog.randomBytes(&bytes);
    return std.mem.readInt(u64, &bytes, .little) % n;
}

/// The package's auto-generated name for `/worktree` and `--worktree` with no
/// argument, from `Math.random()`.
pub fn randomName(alloc: Allocator) Error![]u8 {
    return generateName(alloc, randomIndex);
}

// ---------------------------------------------------------------------------
// The repository, and the worktrees pz owns in it.
// ---------------------------------------------------------------------------

pub const Repo = struct {
    alloc: Allocator,
    /// `git rev-parse --path-format=absolute --git-common-dir`, `/` separators.
    /// The same directory from the repository and from every linked worktree.
    common_dir: []u8,
    /// The working tree the run is in (`--show-toplevel`), `/` separators.
    top: []u8,
    /// `dirname(common_dir)`: the repository root the package calls `repoRoot`
    /// (`getRepoRoot`, extensions/worktree.ts:145-155).
    root_dir: []u8,
    /// `config.dir ?? ".worktrees"` (`getWorktreeDir`, `:184-190`), `~` expanded.
    dir: []u8,
    /// `config.branchPrefix ?? "worktree/"` (`getBranchPrefix`, `:192-194`).
    prefix: []u8,

    pub fn deinit(self: *Repo) void {
        self.alloc.free(self.common_dir);
        self.alloc.free(self.top);
        self.alloc.free(self.root_dir);
        self.alloc.free(self.dir);
        self.alloc.free(self.prefix);
        self.* = undefined;
    }

    /// `<repo root>/<dir>`: the only place pz owns worktrees.
    pub fn root(self: *const Repo, alloc: Allocator) Error![]u8 {
        return std.fmt.allocPrint(alloc, "{s}/{s}", .{ stripTrailing(self.root_dir), stripTrailing(self.dir) }) catch error.OutOfMemory;
    }

    pub fn path(self: *const Repo, alloc: Allocator, name: []const u8) Error![]u8 {
        return std.fmt.allocPrint(alloc, "{s}/{s}/{s}", .{ stripTrailing(self.root_dir), stripTrailing(self.dir), name }) catch error.OutOfMemory;
    }

    pub fn branch(self: *const Repo, alloc: Allocator, name: []const u8) Error![]u8 {
        return std.fmt.allocPrint(alloc, "{s}{s}", .{ self.prefix, name }) catch error.OutOfMemory;
    }
};

/// `loadConfig` (`extensions/worktree.ts:167-177`): `<repo root>/.pi/worktree.json`.
/// A missing file, an unreadable one and one that is not JSON all leave the
/// defaults, exactly as the package's `{}` fallback does. Both fields are owned.
const Config = struct {
    dir: []u8,
    prefix: []u8,

    fn deinit(self: Config, alloc: Allocator) void {
        alloc.free(self.dir);
        alloc.free(self.prefix);
    }
};

fn loadConfig(alloc: Allocator, repo_root: []const u8) Error!Config {
    const path = std.fmt.allocPrint(alloc, "{s}/{s}", .{ stripTrailing(repo_root), config_path }) catch return error.OutOfMemory;
    defer alloc.free(path);
    return readConfig(alloc, path) catch .{
        .dir = alloc.dupe(u8, dir_name) catch return error.OutOfMemory,
        .prefix = alloc.dupe(u8, branch_prefix) catch return error.OutOfMemory,
    };
}

fn readConfig(alloc: Allocator, path: []const u8) Error!Config {
    var raw: []const u8 = dir_name;
    var raw_prefix: []const u8 = branch_prefix;
    if (std.fs.path.isAbsolute(path)) read_cfg: {
        const bytes = std.Io.Dir.cwd().readFileAlloc(iog.get(), path, alloc, .limited(1024 * 1024)) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => break :read_cfg,
        };
        defer alloc.free(bytes);
        var parsed = std.json.parseFromSlice(std.json.Value, alloc, bytes, .{ .allocate = .alloc_always }) catch break :read_cfg;
        // The two slices are copied before the parse arena goes away.
        defer parsed.deinit();
        if (parsed.value != .object) break :read_cfg;
        if (parsed.value.object.get("dir")) |value| if (value == .string) {
            raw = value.string;
        };
        if (parsed.value.object.get("branchPrefix")) |value| if (value == .string) {
            raw_prefix = value.string;
        };
        return .{
            .dir = try expandHome(alloc, raw),
            .prefix = alloc.dupe(u8, raw_prefix) catch return error.OutOfMemory,
        };
    }
    return .{
        .dir = try expandHome(alloc, raw),
        .prefix = alloc.dupe(u8, raw_prefix) catch return error.OutOfMemory,
    };
}

/// `expandHome` (`extensions/worktree.ts:180-186`): a leading `~` or `~/` is the
/// user's home directory; nothing else is expanded.
fn expandHome(alloc: Allocator, dir: []const u8) Error![]u8 {
    if (dir.len == 0 or dir[0] != '~') return alloc.dupe(u8, dir) catch error.OutOfMemory;
    var env = iog.environMap(alloc) catch return alloc.dupe(u8, dir) catch error.OutOfMemory;
    defer env.deinit();
    const home = env.get(if (is_windows) "USERPROFILE" else "HOME") orelse
        return alloc.dupe(u8, dir) catch error.OutOfMemory;
    // `home` belongs to the environment map; `env.deinit()` frees it.
    if (dir.len == 1) return alloc.dupe(u8, home) catch error.OutOfMemory;
    if (dir[1] != '/' and dir[1] != '\\') return alloc.dupe(u8, dir) catch error.OutOfMemory;
    return std.fmt.allocPrint(alloc, "{s}/{s}", .{ stripTrailing(home), dir[2..] }) catch error.OutOfMemory;
}

/// The repository the process cwd is in. A linked worktree answers with the
/// same common dir, so `/worktree-list` inside a pz worktree lists them all.
pub fn open(host: *Host) Error!Repo {
    return openAt(host, null);
}

/// The repository `dir` is in; null is the process cwd. A subagent worktree is
/// settled from the parent's recorded top directory, so the answer does not
/// depend on where the run stands when the child ends.
pub fn openAt(host: *Host, dir: ?[]const u8) Error!Repo {
    host.forget();
    // Not a repository is the one answer the user can act on, so it keeps its
    // own name instead of becoming a git failure.
    const common = gitText(host, dir, &.{ "rev-parse", "--path-format=absolute", "--git-common-dir" }) catch |err| switch (err) {
        error.GitFailed => return error.NotAGitRepo,
        else => return err,
    };
    errdefer host.alloc.free(common);
    const top = gitText(host, dir, &.{ "rev-parse", "--path-format=absolute", "--show-toplevel" }) catch |err| switch (err) {
        error.GitFailed => return error.NotAGitRepo,
        else => return err,
    };
    if (common.len == 0 or top.len == 0) {
        host.alloc.free(top);
        return error.NotAGitRepo;
    }
    const common_norm = normalizeInPlace(common);
    const top_norm = normalizeInPlace(top);
    // `getRepoRoot`: `dirname(commonDir)` — the same root from a linked worktree.
    const root_src = std.fs.path.dirname(common_norm) orelse common_norm;
    const root_dir = host.alloc.dupe(u8, root_src) catch {
        host.alloc.free(common_norm);
        host.alloc.free(top_norm);
        return error.OutOfMemory;
    };
    errdefer host.alloc.free(root_dir);
    // A worktree directory outside the working tree would make `git status`
    // report every file of every worktree; the package's `dir` is a project
    // setting, so an absolute one is honoured as given.
    const cfg = try loadConfig(host.alloc, root_dir);
    errdefer cfg.deinit(host.alloc);
    return .{
        .alloc = host.alloc,
        .common_dir = common_norm,
        .top = top_norm,
        .root_dir = root_dir,
        .dir = cfg.dir,
        .prefix = cfg.prefix,
    };
}

pub const Entry = struct {
    name: []u8,
    path: []u8,
    /// As git reports it (`pz-worktree/<name>`), or empty when detached.
    branch: []u8,
};

pub fn freeEntries(alloc: Allocator, entries: []Entry) void {
    for (entries) |entry| {
        alloc.free(entry.name);
        alloc.free(entry.path);
        alloc.free(entry.branch);
    }
    alloc.free(entries);
}

fn entryLessThan(_: void, a: Entry, b: Entry) bool {
    return std.mem.order(u8, a.name, b.name) == .lt;
}

/// Push the entry a `worktree list --porcelain` block describes, when its path
/// is inside pz's namespace.
fn pushEntry(alloc: Allocator, out: *std.ArrayList(Entry), root: []const u8, path: []const u8, ref: []const u8) Error!void {
    const normalized = try normalizeAlloc(alloc, stripTrailing(path));
    errdefer alloc.free(normalized);
    const name = std.fs.path.basename(normalized);
    const parent = std.fs.path.dirname(normalized) orelse return error.Missing;
    if (!validName(name)) return error.Missing;
    if (!pathsEqual(parent, root)) return error.Missing;
    const short = if (std.mem.startsWith(u8, ref, "refs/heads/")) ref["refs/heads/".len..] else ref;
    const name_copy = try alloc.dupe(u8, name);
    errdefer alloc.free(name_copy);
    const branch_copy = try alloc.dupe(u8, short);
    errdefer alloc.free(branch_copy);
    try out.append(alloc, .{ .name = name_copy, .path = normalized, .branch = branch_copy });
}

/// The worktrees pz owns, by name. The `Missing` of `pushEntry` is not an error
/// here: it is how a block that names some other path is skipped.
fn listInto(host: *Host, repo: *const Repo, out: *std.ArrayList(Entry)) Error!void {
    const root_owned = try repo.root(host.alloc);
    defer host.alloc.free(root_owned);
    const text = try gitText(host, repo.top, &.{ "worktree", "list", "--porcelain" });
    defer host.alloc.free(text);

    var path: ?[]const u8 = null;
    var ref: []const u8 = "";
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (line.len == 0) {
            if (path) |p| pushEntry(host.alloc, out, root_owned, p, ref) catch |err| switch (err) {
                error.Missing => {},
                else => return err,
            };
            path = null;
            ref = "";
            continue;
        }
        if (std.mem.startsWith(u8, line, "worktree ")) {
            path = line["worktree ".len..];
        } else if (std.mem.startsWith(u8, line, "branch ")) {
            ref = line["branch ".len..];
        }
    }
    if (path) |p| pushEntry(host.alloc, out, root_owned, p, ref) catch |err| switch (err) {
        error.Missing => {},
        else => return err,
    };
}

pub fn list(host: *Host, repo: *const Repo) Error![]Entry {
    var out: std.ArrayList(Entry) = .empty;
    errdefer {
        freeEntries(host.alloc, out.items);
        out = .empty;
    }
    try listInto(host, repo, &out);
    std.mem.sort(Entry, out.items, {}, entryLessThan);
    return out.toOwnedSlice(host.alloc);
}

/// The pz worktree the run is in, or null.
pub fn current(host: *Host, repo: *const Repo) Error!?[]u8 {
    const root = try repo.root(host.alloc);
    defer host.alloc.free(root);
    const parent = std.fs.path.dirname(repo.top) orelse return null;
    if (!pathsEqual(parent, root)) return null;
    const name = std.fs.path.basename(repo.top);
    if (!validName(name)) return null;
    return try host.alloc.dupe(u8, name);
}

fn findEntry(entries: []const Entry, name: []const u8) ?Entry {
    for (entries) |entry| if (std.mem.eql(u8, entry.name, name)) return entry;
    return null;
}

/// The entry `name` names, and only when git reports it at the path the name
/// derives. Every caller that acts on a worktree goes through this. The two
/// strings are owned, so a caller can act on them after the listing is gone.
const OwnedEntry = struct {
    path: []u8,
    branch: []u8,

    fn deinit(self: OwnedEntry, alloc: Allocator) void {
        alloc.free(self.path);
        alloc.free(self.branch);
    }
};

fn ownedEntry(host: *Host, repo: *const Repo, name: []const u8) Error!OwnedEntry {
    if (!validName(name)) return error.InvalidName;
    const expected = try repo.path(host.alloc, name);
    defer host.alloc.free(expected);
    const entries = try list(host, repo);
    defer freeEntries(host.alloc, entries);
    const entry = findEntry(entries, name) orelse return error.Missing;
    if (!pathsEqual(expected, entry.path)) return error.NotOwned;
    const path = try host.alloc.dupe(u8, entry.path);
    errdefer host.alloc.free(path);
    return .{ .path = path, .branch = try host.alloc.dupe(u8, entry.branch) };
}

pub fn create(host: *Host, repo: *const Repo, name: []const u8) Error![]u8 {
    if (!validName(name)) return error.InvalidName;
    host.forget();
    const path = try repo.path(host.alloc, name);
    defer host.alloc.free(path);
    const entries = try list(host, repo);
    defer freeEntries(host.alloc, entries);
    if (findEntry(entries, name) != null) return error.Exists;
    if (iog.pathExistsAbsolute(path)) return error.Exists;

    const branch = try repo.branch(host.alloc, name);
    defer host.alloc.free(branch);
    if (try branchExists(host, repo, branch)) {
        // A branch a destroy left behind is reused, so a destroyed worktree's
        // commits are never lost to a name collision.
        try gitExpected(host, repo.top, &.{ "worktree", "add", path, branch });
    } else {
        try gitExpected(host, repo.top, &.{ "worktree", "add", "-b", branch, path, "HEAD" });
    }

    // The list is the record: answer with git's own path, not with the one pz
    // hoped for.
    const after = try list(host, repo);
    defer freeEntries(host.alloc, after);
    const entry = findEntry(after, name) orelse {
        try host.remember("the new worktree is not in `git worktree list`");
        return error.GitFailed;
    };
    return host.alloc.dupe(u8, entry.path);
}

pub const Removed = struct {
    path: []u8,
    branch: []u8,

    pub fn deinit(self: Removed, alloc: Allocator) void {
        alloc.free(self.path);
        alloc.free(self.branch);
    }
};

pub fn destroy(host: *Host, repo: *const Repo, name: []const u8) Error!Removed {
    host.forget();
    const entry = try ownedEntry(host, repo, name);
    defer entry.deinit(host.alloc);
    // The run is standing in it: removing it would pull the working directory
    // out from under every tool of this run.
    if (pathsEqual(entry.path, repo.top)) return error.InPlace;
    const changed = try changedPaths(host, entry.path);
    if (changed != 0) {
        host.count = changed;
        return error.Dirty;
    }
    const pending = try unpushedCount(host, repo, entry.path);
    if (pending != 0) {
        host.count = pending;
        return error.Unpushed;
    }
    // No `--force`: the two checks above are the whole safety story, and git's
    // own refusal (a locked worktree, a path that vanished) is reported as is.
    try gitExpected(host, repo.top, &.{ "worktree", "remove", entry.path });
    // `git branch -D "${branch}" 2>/dev/null || true` (`:567-575`): the checks
    // above proved no commit is lost, so the branch goes the way the package
    // deletes it. A failure to delete is not the command's failure.
    const branch = try repo.branch(host.alloc, name);
    defer host.alloc.free(branch);
    const deleted = try git(host, repo.top, &.{ "branch", "-D", branch });
    deleted.deinit(host.alloc);
    const path_copy = try host.alloc.dupe(u8, entry.path);
    errdefer host.alloc.free(path_copy);
    return .{ .path = path_copy, .branch = try host.alloc.dupe(u8, branch) };
}

fn branchExists(host: *Host, repo: *const Repo, branch: []const u8) Error!bool {
    const ref = std.fmt.allocPrint(host.alloc, "refs/heads/{s}", .{branch}) catch return error.OutOfMemory;
    defer host.alloc.free(ref);
    const ran = try git(host, repo.top, &.{ "rev-parse", "--verify", "--quiet", ref });
    defer ran.deinit(host.alloc);
    return ran.ok();
}

/// How many paths the worktree's `git status --porcelain` reports. Untracked
/// files count: they are work the user would lose.
fn changedPaths(host: *Host, path: []const u8) Error!usize {
    const ran = try git(host, path, &.{ "status", "--porcelain" });
    defer ran.deinit(host.alloc);
    if (!ran.ok()) {
        try host.remember(ran.stderr);
        return error.GitFailed;
    }
    var count: usize = 0;
    var it = std.mem.splitScalar(u8, ran.stdout, '\n');
    while (it.next()) |line| {
        if (std.mem.trim(u8, line, " \t\r").len != 0) count += 1;
    }
    return count;
}

/// How many commits the worktree has that are neither on a remote nor on the
/// run's HEAD. Without a remote that is `HEAD --not <base>`; a pushed branch is
/// `--remotes`, so the commit is safe even before it is merged.
fn unpushedCount(host: *Host, repo: *const Repo, path: []const u8) Error!usize {
    var args: [6][]const u8 = undefined;
    var n: usize = 0;
    args[n] = "rev-list";
    n += 1;
    args[n] = "--count";
    n += 1;
    args[n] = "HEAD";
    n += 1;
    args[n] = "--not";
    n += 1;
    args[n] = "--remotes";
    n += 1;
    var base_owned: ?[]u8 = null;
    defer if (base_owned) |base| host.alloc.free(base);
    if (try headOf(host, repo.top)) |base| {
        base_owned = base;
        args[n] = base;
        n += 1;
    }
    const ran = try git(host, path, args[0..n]);
    defer ran.deinit(host.alloc);
    if (!ran.ok()) {
        try host.remember(ran.stderr);
        return error.GitFailed;
    }
    const text = std.mem.trim(u8, ran.stdout, " \t\r\n");
    return std.fmt.parseInt(usize, text, 10) catch {
        try host.remember(ran.stdout);
        return error.GitFailed;
    };
}

/// `HEAD` of `dir`, or null when the branch has no commit yet.
fn headOf(host: *Host, dir: []const u8) Error!?[]u8 {
    const ran = try git(host, dir, &.{ "rev-parse", "--verify", "--quiet", "HEAD" });
    defer ran.deinit(host.alloc);
    if (!ran.ok()) return null;
    return try trimDup(host.alloc, ran.stdout);
}

/// Make the worktree the run's working directory. The caller owns the path.
pub fn select(host: *Host, repo: *const Repo, name: []const u8) Error![]u8 {
    host.forget();
    const entry = try ownedEntry(host, repo, name);
    defer entry.deinit(host.alloc);
    const dir = std.Io.Dir.openDirAbsolute(iog.get(), entry.path, .{}) catch |err| switch (err) {
        error.FileNotFound => return error.Missing,
        else => return error.GitFailed,
    };
    defer dir.close(iog.get());
    std.process.setCurrentDir(iog.get(), dir) catch return error.GitFailed;
    return host.alloc.dupe(u8, entry.path);
}

// ---------------------------------------------------------------------------
// Subagent worktrees (`worktree: true` on the `subagent` tool).
// ---------------------------------------------------------------------------

/// One worktree made for a child agent: a new branch from the parent's HEAD.
pub const Child = struct {
    name: []u8,
    path: []u8,
    branch: []u8,
    /// The parent's HEAD commit when the worktree was made.
    base: []u8,
    /// How many paths the parent's working tree had uncommitted when the
    /// worktree was made. Those changes are not copied into the worktree.
    parent_dirty: usize = 0,

    pub fn deinit(self: *Child, alloc: Allocator) void {
        alloc.free(self.name);
        alloc.free(self.path);
        alloc.free(self.branch);
        alloc.free(self.base);
        self.* = undefined;
    }
};

/// How many paths of the parent are not committed, untracked files included
/// whatever `status.showUntrackedFiles` says, skipping the worktree root pz
/// owns: creating a worktree under the repository would otherwise count as an
/// uncommitted change of the parent every time.
fn parentChangedPaths(host: *Host, repo: *const Repo) Error!usize {
    const ran = try git(host, repo.top, &.{ "status", "--porcelain", "--untracked-files=normal" });
    defer ran.deinit(host.alloc);
    if (!ran.ok()) {
        try host.remember(ran.stderr);
        return error.GitFailed;
    }
    const root = try repo.root(host.alloc);
    defer host.alloc.free(root);
    var rel: ?[]const u8 = null;
    if (root.len > repo.top.len + 1 and pathsEqual(root[0..repo.top.len], repo.top) and
        (root[repo.top.len] == '/' or root[repo.top.len] == '\\'))
    {
        rel = root[repo.top.len + 1 ..];
    }
    var count: usize = 0;
    var it = std.mem.splitScalar(u8, ran.stdout, '\n');
    while (it.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (std.mem.trim(u8, line, " \t").len == 0) continue;
        // `XY path`: the status is two columns and a space.
        if (line.len < 4) continue;
        var path = line[3..];
        if (std.mem.indexOf(u8, path, " -> ")) |arrow| path = path[arrow + 4 ..];
        if (path.len > 1 and path[path.len - 1] == '/') path = path[0 .. path.len - 1];
        if (rel) |skip| {
            if (std.mem.eql(u8, path, skip)) continue;
            if (path.len > skip.len and std.mem.startsWith(u8, path, skip) and
                (path[skip.len] == '/' or path[skip.len] == '\\')) continue;
        }
        count += 1;
    }
    return count;
}

/// Keeps the child worktrees whose names start with `start` out of
/// the repository they lie in: they would show as untracked there, `git add
/// -A` would commit each one as a submodule, and a search would find every
/// file again in every copy. The rule goes into `.git/info/exclude`, which is
/// never committed. A repository that ignores them already stays as it is.
pub fn hide(host: *Host, repo: *const Repo, start: []const u8) Error!void {
    const probe = std.fmt.allocPrint(host.alloc, "{s}/{s}/{s}1/", .{ stripTrailing(repo.root_dir), stripTrailing(repo.dir), start }) catch return error.OutOfMemory;
    defer host.alloc.free(probe);
    const ran = try git(host, repo.root_dir, &.{ "check-ignore", "-q", "--", probe });
    defer ran.deinit(host.alloc);
    // 0 is ignored, 1 is not, and 128 is a path in no working tree.
    if (ran.code != 1) return;

    var rule: std.ArrayListUnmanaged(u8) = .empty;
    defer rule.deinit(host.alloc);
    try rule.append(host.alloc, '/');
    for (stripTrailing(repo.dir)) |c| switch (c) {
        '*', '?', '[' => try rule.appendSlice(host.alloc, &.{ '\\', c }),
        '\\' => try rule.append(host.alloc, '/'),
        else => try rule.append(host.alloc, c),
    };
    try rule.print(host.alloc, "/{s}*/", .{start});
    addRule(host.alloc, repo.common_dir, rule.items) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        try host.remember("cannot write .git/info/exclude");
        return error.GitFailed;
    };
}

/// Adds one line to `info/exclude`, once. What is in the file is not touched.
fn addRule(alloc: Allocator, common_dir: []const u8, rule: []const u8) !void {
    const dir = try std.fmt.allocPrint(alloc, "{s}/info", .{stripTrailing(common_dir)});
    defer alloc.free(dir);
    // A repository made without git's template has no `info`.
    try iog.makePath(iog.cwd(), dir);
    const path = try std.fmt.allocPrint(alloc, "{s}/exclude", .{dir});
    defer alloc.free(path);
    const file = try iog.createFileAbsolute(path, .{ .truncate = false, .read = true });
    defer iog.close(file);
    const old = try iog.readFileAllocHandle(alloc, file, 1024 * 1024);
    defer alloc.free(old);
    var lines = std.mem.tokenizeAny(u8, old, "\r\n");
    while (lines.next()) |line| if (std.mem.eql(u8, line, rule)) return;
    const gap: []const u8 = if (old.len == 0 or old[old.len - 1] == '\n') "" else "\n";
    const text = try std.mem.concat(alloc, u8, &.{ gap, rule, "\n" });
    defer alloc.free(text);
    try file.writePositionalAll(iog.get(), text, old.len);
}

/// Make a worktree for a child agent: a new branch from the parent's HEAD.
/// The name must not be taken by a worktree or a branch; the caller picks
/// another name when `Exists` answers.
pub fn fork(host: *Host, repo: *const Repo, name: []const u8) Error!Child {
    if (!validName(name)) return error.InvalidName;
    host.forget();
    const base = (try headOf(host, repo.top)) orelse return error.NoHead;
    errdefer host.alloc.free(base);
    const path = try repo.path(host.alloc, name);
    defer host.alloc.free(path);
    const entries = try list(host, repo);
    defer freeEntries(host.alloc, entries);
    if (findEntry(entries, name) != null) return error.Exists;
    if (iog.pathExistsAbsolute(path)) return error.Exists;
    const branch = try repo.branch(host.alloc, name);
    defer host.alloc.free(branch);
    if (try branchExists(host, repo, branch)) return error.Exists;
    const parent_dirty = try parentChangedPaths(host, repo);
    // From the commit that is reported, also when HEAD moves meanwhile.
    try gitExpected(host, repo.top, &.{ "worktree", "add", "-b", branch, path, base });
    const after = try list(host, repo);
    defer freeEntries(host.alloc, after);
    const entry = findEntry(after, name) orelse {
        try host.remember("the new worktree is not in `git worktree list`");
        return error.GitFailed;
    };
    const name_copy = try host.alloc.dupe(u8, entry.name);
    errdefer host.alloc.free(name_copy);
    const path_copy = try host.alloc.dupe(u8, entry.path);
    errdefer host.alloc.free(path_copy);
    const branch_copy = try host.alloc.dupe(u8, entry.branch);
    return .{
        .name = name_copy,
        .path = path_copy,
        .branch = branch_copy,
        .base = base,
        .parent_dirty = parent_dirty,
    };
}

/// One commit of a child worktree, for the result.
pub const Commit = struct {
    short: []u8,
    subject: []u8,
};

/// What a child worktree changed since the parent's HEAD.
pub const Status = struct {
    commits: []Commit = &.{},
    files: [][]u8 = &.{},

    pub fn changed(self: Status) bool {
        return self.commits.len != 0 or self.files.len != 0;
    }

    pub fn deinit(self: *Status, alloc: Allocator) void {
        for (self.commits) |commit| {
            alloc.free(commit.short);
            alloc.free(commit.subject);
        }
        if (self.commits.len != 0) alloc.free(self.commits);
        for (self.files) |file| alloc.free(file);
        if (self.files.len != 0) alloc.free(self.files);
        self.* = undefined;
    }
};

fn lessThanString(_: void, a: []u8, b: []u8) bool {
    return std.mem.order(u8, a, b) == .lt;
}

/// The commits the child made since `base`, on its branch or wherever its HEAD
/// is, and the files it changed in its worktree: committed and uncommitted
/// tracked paths, plus untracked files. The caller frees the lists with
/// `Status.deinit`.
pub fn childStatus(host: *Host, repo: *const Repo, child: *const Child) Error!Status {
    host.forget();
    var out: Status = .{};
    errdefer out.deinit(host.alloc);

    // The child can have deleted or renamed its branch.
    const tip = if (try branchExists(host, repo, child.branch))
        std.fmt.allocPrint(host.alloc, "refs/heads/{s}", .{child.branch}) catch return error.OutOfMemory
    else
        try host.alloc.dupe(u8, "HEAD");
    defer host.alloc.free(tip);
    const log = try gitText(host, child.path, &.{ "log", "--format=%h%x09%s", "HEAD", tip, "--not", child.base });
    defer host.alloc.free(log);
    var commits: std.ArrayList(Commit) = .empty;
    errdefer {
        for (commits.items) |commit| {
            host.alloc.free(commit.short);
            host.alloc.free(commit.subject);
        }
        commits.deinit(host.alloc);
    }
    var lines = std.mem.splitScalar(u8, log, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (line.len == 0) continue;
        const tab = std.mem.indexOfScalar(u8, line, '\t') orelse {
            const short = try host.alloc.dupe(u8, line);
            errdefer host.alloc.free(short);
            try commits.append(host.alloc, .{ .short = short, .subject = try host.alloc.dupe(u8, "") });
            continue;
        };
        const short = try host.alloc.dupe(u8, line[0..tab]);
        errdefer host.alloc.free(short);
        const subject = try host.alloc.dupe(u8, line[tab + 1 ..]);
        errdefer host.alloc.free(subject);
        try commits.append(host.alloc, .{ .short = short, .subject = subject });
    }
    out.commits = try commits.toOwnedSlice(host.alloc);

    var files: std.ArrayList([]u8) = .empty;
    errdefer {
        for (files.items) |file| host.alloc.free(file);
        files.deinit(host.alloc);
    }
    const diff = try gitText(host, child.path, &.{ "diff", "--name-only", "-z", child.base });
    defer host.alloc.free(diff);
    try appendPaths(host.alloc, &files, diff);
    const untracked = try gitText(host, child.path, &.{ "ls-files", "--others", "--exclude-standard", "-z" });
    defer host.alloc.free(untracked);
    try appendPaths(host.alloc, &files, untracked);
    std.mem.sort([]u8, files.items, {}, lessThanString);
    // The same path can appear in both lists (an uncommitted tracked change):
    // drop the later copy.
    var keep: usize = 0;
    for (files.items) |file| {
        if (keep != 0 and std.mem.eql(u8, files.items[keep - 1], file)) {
            host.alloc.free(file);
            continue;
        }
        files.items[keep] = file;
        keep += 1;
    }
    files.shrinkRetainingCapacity(keep);
    out.files = try files.toOwnedSlice(host.alloc);
    return out;
}

/// The paths of a `-z` list. Without `-z` git quotes a name that is not ASCII.
fn appendPaths(alloc: Allocator, out: *std.ArrayList([]u8), text: []const u8) Error!void {
    var paths = std.mem.splitScalar(u8, text, 0);
    while (paths.next()) |path| {
        if (path.len == 0) continue;
        const copy = alloc.dupe(u8, path) catch return error.OutOfMemory;
        errdefer alloc.free(copy);
        try out.append(alloc, copy);
    }
}

/// What happened to a child worktree when the child ended.
pub const Settled = struct {
    /// True when the worktree has changes and stays; false when it was clean
    /// and removed.
    kept: bool,
    commits: []Commit = &.{},
    files: [][]u8 = &.{},

    pub fn deinit(self: *Settled, alloc: Allocator) void {
        var status: Status = .{ .commits = self.commits, .files = self.files };
        status.deinit(alloc);
        self.* = undefined;
    }
};

/// Inspect a child worktree when its child has ended: work is kept (nothing is
/// merged), a worktree with no changes is removed and its branch deleted.
pub fn settle(host: *Host, repo: *const Repo, child: *const Child) Error!Settled {
    host.forget();
    var status = try childStatus(host, repo, child);
    if (status.changed()) {
        return .{ .kept = true, .commits = status.commits, .files = status.files };
    }
    status.deinit(host.alloc);
    try gitExpected(host, repo.top, &.{ "worktree", "remove", child.path });
    // `git branch -D "${branch}" 2>/dev/null || true`
    // (`extensions/worktree.ts:567-575`): the worktree held no work, so the
    // branch holds none either and its deletion is not the cleanup's failure.
    const deleted = try git(host, repo.top, &.{ "branch", "-D", child.branch });
    deleted.deinit(host.alloc);
    return .{ .kept = false };
}

// ---------------------------------------------------------------------------
// `--worktree <name>`: the flag, from a fresh host.
// ---------------------------------------------------------------------------

/// Select `name` for the run that is starting. The caller owns the path.
pub fn enter(alloc: Allocator, name: []const u8) Error![]u8 {
    var host: Host = Host.init(alloc, system_runner);
    defer host.deinit();
    var repo = try open(&host);
    defer repo.deinit();
    return select(&host, &repo, name);
}

// ---------------------------------------------------------------------------
// Publication: which runs have the package's commands at all.
// ---------------------------------------------------------------------------

/// The answer for one run, set once at startup (`app/runtime.zig`), the same
/// way the run's palette is set: a Pi-profile run must not leak its answer into
/// the next run of the same process.
pub const Availability = enum {
    /// A native pz run: pz's own commands, always on.
    native,
    /// A Pi-profile run whose profile installs `pi-worktree`: Pi would load the
    /// extension, so pz publishes the four commands.
    package,
    /// A Pi-profile run without the package: Pi has no such command, and a line
    /// that names one goes to the model instead.
    absent,

    pub fn published(self: Availability) bool {
        return self != .absent;
    }
};

var availability_state: Availability = .native;

pub fn availabilityFor(pi_run: bool, installed: bool) Availability {
    if (!pi_run) return .native;
    return if (installed) .package else .absent;
}

pub fn setAvailability(state: Availability) void {
    availability_state = state;
}

pub fn availability() Availability {
    return availability_state;
}

/// True when this run publishes the four commands (the native picker and the
/// slash dispatcher both ask this).
pub fn published() bool {
    return availability_state.published();
}

// ---------------------------------------------------------------------------
// The four commands.
// ---------------------------------------------------------------------------

/// The four commands the package registers, by their captured names.
pub const Command = enum { worktree, worktree_create, worktree_destroy, worktree_list };

pub fn commandNamed(name: []const u8) ?Command {
    if (std.mem.eql(u8, name, "worktree")) return .worktree;
    if (std.mem.eql(u8, name, "worktree-create")) return .worktree_create;
    if (std.mem.eql(u8, name, "worktree-destroy")) return .worktree_destroy;
    if (std.mem.eql(u8, name, "worktree-list")) return .worktree_list;
    return null;
}

/// One command's answer. Every refusal is text, because the user reads it; only
/// a failure pz cannot put into words (out of memory) is an error.
pub const Reply = struct {
    text: []u8,
    ok: bool,
};

pub fn run(alloc: Allocator, kind: Command, arg: []const u8) Error!Reply {
    var host: Host = Host.init(alloc, system_runner);
    defer host.deinit();
    var repo = open(&host) catch |err| return .{
        .text = try failureText(alloc, verbOf(kind), &host, "", err),
        .ok = false,
    };
    defer repo.deinit();
    return runIn(alloc, &host, &repo, kind, arg);
}

fn verbOf(kind: Command) []const u8 {
    return switch (kind) {
        .worktree, .worktree_create => "create",
        .worktree_destroy => "destroy",
        .worktree_list => "list",
    };
}

/// The command against an already opened repository, so a test can drive it
/// without a second `rev-parse`.
///
/// `/worktree <args>` is the package's dispatcher (`extensions/worktree.ts:436-464`):
/// `create`/`new`, `destroy`/`remove`/`rm`, `list`/`ls`, `help`, and anything
/// else — including nothing — is a name for `create`.
pub fn runIn(alloc: Allocator, host: *Host, repo: *const Repo, kind: Command, arg: []const u8) Error!Reply {
    switch (kind) {
        .worktree_list => return listing(alloc, host, repo),
        .worktree_create => return createReply(alloc, host, repo, std.mem.trim(u8, arg, " \t")),
        .worktree_destroy => return destroyReply(alloc, host, repo, std.mem.trim(u8, arg, " \t")),
        .worktree => {
            const trimmed = std.mem.trim(u8, arg, " \t");
            const split = std.mem.indexOfAny(u8, trimmed, " \t") orelse trimmed.len;
            const sub = trimmed[0..split];
            const rest = std.mem.trim(u8, trimmed[split..], " \t");
            if (std.mem.eql(u8, sub, "create") or std.mem.eql(u8, sub, "new")) return createReply(alloc, host, repo, rest);
            if (std.mem.eql(u8, sub, "destroy") or std.mem.eql(u8, sub, "remove") or std.mem.eql(u8, sub, "rm")) return destroyReply(alloc, host, repo, rest);
            if (std.mem.eql(u8, sub, "list") or std.mem.eql(u8, sub, "ls")) return listing(alloc, host, repo);
            if (std.mem.eql(u8, sub, "help")) return .{ .text = try alloc.dupe(u8, help_text), .ok = true };
            return createReply(alloc, host, repo, trimmed);
        },
    }
}

/// `handleCreate` (`extensions/worktree.ts:485-520`).
fn createReply(alloc: Allocator, host: *Host, repo: *const Repo, name_arg: []const u8) Error!Reply {
    var owned: ?[]u8 = null;
    defer if (owned) |name| alloc.free(name);
    const name = if (name_arg.len == 0) blk: {
        owned = try randomName(alloc);
        break :blk owned.?;
    } else name_arg;
    if (!validName(name)) return .{ .text = try alloc.dupe(u8, invalid_name_text), .ok = false };
    const expected = repo.path(host.alloc, name) catch return error.OutOfMemory;
    defer host.alloc.free(expected);
    const path = create(host, repo, name) catch |err| return .{ .text = try failureText(alloc, "create", host, expected, err), .ok = false };
    defer host.alloc.free(path);
    const branch = try repo.branch(alloc, name);
    defer alloc.free(branch);
    // `✅ Worktree "<name>" ready\n   Path:   <path>\n   Branch: <branch>\n   Start PI: ...`
    return .{
        .text = std.fmt.allocPrint(
            alloc,
            "✅ Worktree \"{s}\" ready\n   Path:   {s}\n   Branch: {s}\n   Start PI: cd {s} && pi",
            .{ name, path, branch, path },
        ) catch return error.OutOfMemory,
        .ok = true,
    };
}

/// `handleDestroy` (`extensions/worktree.ts:522-597`).
fn destroyReply(alloc: Allocator, host: *Host, repo: *const Repo, name: []const u8) Error!Reply {
    if (name.len == 0) return .{ .text = try alloc.dupe(u8, "Usage: /worktree destroy <name>"), .ok = false };
    const path = repo.path(host.alloc, name) catch return error.OutOfMemory;
    defer host.alloc.free(path);
    if (!iog.pathExistsAbsolute(path)) {
        return .{
            .text = std.fmt.allocPrint(alloc, "Worktree \"{s}\" does not exist at {s}", .{ name, path }) catch return error.OutOfMemory,
            .ok = false,
        };
    }
    const removed = destroy(host, repo, name) catch |err| return .{ .text = try failureText(alloc, "destroy", host, path, err), .ok = false };
    defer removed.deinit(alloc);
    // `✅ Worktree "<name>" destroyed\n   Path:   <path> (removed)\n   Branch: <branch> (deleted)`
    return .{
        .text = std.fmt.allocPrint(
            alloc,
            "✅ Worktree \"{s}\" destroyed\n   Path:   {s} (removed)\n   Branch: {s} (deleted)",
            .{ name, removed.path, if (removed.branch.len == 0) repo.prefix else removed.branch },
        ) catch return error.OutOfMemory,
        .ok = true,
    };
}

/// `handleList` (`extensions/worktree.ts:527-531`): `git worktree list`, or
/// `Failed to list worktrees` when git refuses, or `No worktrees` when the
/// answer is empty.
fn listing(alloc: Allocator, host: *Host, repo: *const Repo) Error!Reply {
    const ran = git(host, repo.top, &.{ "worktree", "list" }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .text = try alloc.dupe(u8, "Failed to list worktrees"), .ok = false },
    };
    defer ran.deinit(host.alloc);
    if (!ran.ok()) return .{ .text = try alloc.dupe(u8, "Failed to list worktrees"), .ok = false };
    const trimmed = std.mem.trim(u8, ran.stdout, " \t\r\n");
    return .{ .text = alloc.dupe(u8, if (trimmed.len == 0) "No worktrees" else trimmed) catch return error.OutOfMemory, .ok = true };
}

/// The `/worktree help` text (`extensions/worktree.ts:451-462`).
const help_text =
    \\Usage:
    \\  /worktree [name]         — Create a new worktree (auto-generates name if omitted)
    \\  /worktree create [name]  — Same as above
    \\  /worktree destroy <name> — Destroy a worktree
    \\  /worktree list           — List all worktrees
    \\  /worktree help           — Show this help
    \\
    \\Shortcuts: /worktree-create, /worktree-destroy, /worktree-list
;

/// The package's failure notices: `Failed to create worktree: <message>`
/// (`extensions/worktree.ts:518`) and `Failed to destroy worktree: <message>`
/// (`:594`). pz's extra checks supply the `<message>`.
fn failureText(alloc: Allocator, verb: []const u8, host: *Host, name_or_path: []const u8, err: Error) Error![]u8 {
    const why = reasonText(alloc, host, name_or_path, err) catch return error.OutOfMemory;
    defer alloc.free(why);
    return std.fmt.allocPrint(alloc, "Failed to {s} worktree: {s}", .{ verb, why }) catch error.OutOfMemory;
}

fn reasonText(alloc: Allocator, host: *Host, name_or_path: []const u8, err: Error) Error![]u8 {
    const text = switch (err) {
        error.InvalidName => alloc.dupe(u8, invalid_name_text),
        error.Exists => std.fmt.allocPrint(alloc, "a worktree already exists at {s}", .{name_or_path}),
        error.Missing => std.fmt.allocPrint(alloc, "no worktree is named \"{s}\"", .{name_or_path}),
        error.NotOwned => std.fmt.allocPrint(alloc, "\"{s}\" is not a worktree pz owns", .{name_or_path}),
        error.InPlace => std.fmt.allocPrint(alloc, "worktree \"{s}\" is this run's working directory", .{name_or_path}),
        error.Dirty => std.fmt.allocPrint(alloc, "worktree \"{s}\" has {d} uncommitted change(s)", .{ name_or_path, host.count }),
        error.Unpushed => std.fmt.allocPrint(alloc, "worktree \"{s}\" has {d} commit(s) that are neither pushed nor merged", .{ name_or_path, host.count }),
        error.NoHead => alloc.dupe(u8, "the repository has no commits yet"),
        error.NotAGitRepo => alloc.dupe(u8, "Not inside a git repository"),
        error.GitMissing => alloc.dupe(u8, "git is not on PATH"),
        error.GitFailed => if (host.last.len == 0)
            alloc.dupe(u8, "git failed")
        else
            std.fmt.allocPrint(alloc, "{s}", .{host.last}),
        error.OutOfMemory => return error.OutOfMemory,
    };
    return text catch error.OutOfMemory;
}

// ---------------------------------------------------------------------------
// Tests: the real `git` in temporary repositories.
// ---------------------------------------------------------------------------

const path_guard = @import("tools/path_guard.zig");

/// `\` to `/`: what `Repo` keeps, and what `git` prints on Windows.
fn slashed(alloc: Allocator, path: []const u8) ![]u8 {
    const copy = try alloc.dupe(u8, path);
    for (copy) |*c| if (c.* == '\\') {
        c.* = '/';
    };
    return copy;
}

/// One `git` answer, for the fixture's own setup and checks. The module never
/// uses this: everything it runs goes through its `Runner`.
fn gitIn(alloc: Allocator, dir: []const u8, argv: []const []const u8) !void {
    const ran = try std.process.run(alloc, iog.get(), .{
        .argv = argv,
        .cwd = .{ .path = dir },
        .create_no_window = true,
        .stdout_limit = .limited(4 * 1024 * 1024),
        .stderr_limit = .limited(4 * 1024 * 1024),
    });
    defer alloc.free(ran.stdout);
    defer alloc.free(ran.stderr);
    const code: i32 = switch (ran.term) {
        .exited => |c| c,
        else => -1,
    };
    if (code == 0) return;
    std.debug.print("git {s} in {s} failed ({d}):\n{s}\n", .{ argv[1], dir, code, ran.stderr });
    return error.TestGitFailed;
}

fn gitOutIn(alloc: Allocator, dir: []const u8, argv: []const []const u8) ![]u8 {
    const ran = try std.process.run(alloc, iog.get(), .{
        .argv = argv,
        .cwd = .{ .path = dir },
        .create_no_window = true,
        .stdout_limit = .limited(4 * 1024 * 1024),
        .stderr_limit = .limited(4 * 1024 * 1024),
    });
    defer alloc.free(ran.stdout);
    defer alloc.free(ran.stderr);
    return alloc.dupe(u8, std.mem.trim(u8, ran.stdout, " \t\r\n"));
}

/// A repository with one commit on `main`. `root` is the temp directory's own
/// path, which is where the repository lives.
fn initRepo(alloc: Allocator, tmp: *std.testing.TmpDir, root: []const u8) !void {
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "base.txt", .data = "fixture\n" });
    try gitIn(alloc, root, &.{ "git", "init", "-q", "-b", "main" });
    try gitIn(alloc, root, &.{ "git", "config", "user.email", "pz@example.invalid" });
    try gitIn(alloc, root, &.{ "git", "config", "user.name", "pz test" });
    try gitIn(alloc, root, &.{ "git", "config", "commit.gpgsign", "false" });
    try gitIn(alloc, root, &.{ "git", "add", "-A" });
    try gitIn(alloc, root, &.{ "git", "commit", "-q", "-m", "init" });
}

/// A runner that answers every call the same way, for the states a temp
/// directory inside pz's own repository cannot produce.
const FakeRunner = struct {
    code: ?i32 = 1,
    stdout: []const u8 = "",
    stderr: []const u8 = "fatal: not a git repository (or any of the parent directories): .git\n",

    fn answer(context: ?*anyopaque, alloc: Allocator, _: []const []const u8) Error!Ran {
        const self: *FakeRunner = @ptrCast(@alignCast(context.?));
        return .{
            .stdout = try alloc.dupe(u8, self.stdout),
            .stderr = try alloc.dupe(u8, self.stderr),
            .code = self.code,
        };
    }

    fn runner(self: *FakeRunner) Runner {
        return .{ .context = self, .run_fn = answer };
    }
};

test "P27 create, list and select a package worktree with the real git" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try iog.realpathAlloc(a, tmp.dir, ".");
    defer a.free(root);
    try initRepo(a, &tmp, root);

    var cwd = try path_guard.CwdGuard.enter(tmp.dir);
    defer cwd.deinit();

    var host: Host = Host.init(a, system_runner);
    defer host.deinit();
    var repo = try open(&host);
    defer repo.deinit();
    // `getWorktreeDir` (`extensions/worktree.ts:184-190`): the repository root
    // and `.worktrees`; `getBranchPrefix` (`:192-194`): `worktree/`.
    // `Repo` keeps paths with `/` separators so a path git prints and a path pz
    // builds compare equal.
    const slash_root = try slashed(a, root);
    defer a.free(slash_root);
    try std.testing.expect(pathsEqual(slash_root, repo.root_dir));
    try std.testing.expectEqualStrings(".worktrees", repo.dir);
    try std.testing.expectEqualStrings("worktree/", repo.prefix);
    const expected = try std.fmt.allocPrint(a, "{s}/.worktrees/w1", .{root});
    defer a.free(expected);
    const derived = try repo.path(a, "w1");
    defer a.free(derived);
    try std.testing.expect(pathsEqual(expected, derived));
    const wanted_branch = try repo.branch(a, "w1");
    defer a.free(wanted_branch);
    try std.testing.expectEqualStrings("worktree/w1", wanted_branch);

    const path = try create(&host, &repo, "w1");
    defer a.free(path);
    try std.testing.expect(pathsEqual(expected, path));
    try std.testing.expect(iog.pathExistsAbsolute(path));
    const branch = try gitOutIn(a, root, &.{ "git", "branch", "--show-current" });
    defer a.free(branch);
    // The run itself stayed on `main`; only the worktree has the new branch.
    try std.testing.expectEqualStrings("main", branch);
    const inside = try gitOutIn(a, path, &.{ "git", "branch", "--show-current" });
    defer a.free(inside);
    try std.testing.expectEqualStrings("worktree/w1", inside);

    const entries = try list(&host, &repo);
    defer freeEntries(a, entries);
    try std.testing.expectEqual(@as(usize, 1), entries.len);
    try std.testing.expectEqualStrings("w1", entries[0].name);
    try std.testing.expectEqualStrings("worktree/w1", entries[0].branch);
    try std.testing.expect(pathsEqual(path, entries[0].path));

    // The run is in the repository, not in a worktree.
    try std.testing.expect((try current(&host, &repo)) == null);

    // A second worktree of the same name is refused.
    try std.testing.expectError(error.Exists, create(&host, &repo, "w1"));

    // Selecting one makes it the run's working directory.
    const selected = try select(&host, &repo, "w1");
    defer a.free(selected);
    try std.testing.expect(pathsEqual(path, selected));
    const now = try iog.realpathAlloc(a, iog.cwd(), ".");
    defer a.free(now);
    try std.testing.expect(pathsEqual(path, now));

    // Inside it, the same repository answers, and `current` names the worktree.
    var from_inside = try open(&host);
    defer from_inside.deinit();
    try std.testing.expect(pathsEqual(repo.common_dir, from_inside.common_dir));
    try std.testing.expect(pathsEqual(repo.root_dir, from_inside.root_dir));
    const here = try current(&host, &from_inside);
    defer if (here) |name| a.free(name);
    try std.testing.expect(here != null);
    try std.testing.expectEqualStrings("w1", here.?);
}

test "P27 `.pi/worktree.json` sets dir and branchPrefix the way the package reads them" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try iog.realpathAlloc(a, tmp.dir, ".");
    defer a.free(root);
    try initRepo(a, &tmp, root);
    // `loadConfig` (`extensions/worktree.ts:167-177`) reads the project file;
    // `getWorktreeDir` and `getBranchPrefix` take `dir` and `branchPrefix`.
    try iog.makePath(tmp.dir, ".pi");
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = ".pi/worktree.json", .data =
        \\{"dir":"trees","branchPrefix":"wt/"}
    });

    var cwd = try path_guard.CwdGuard.enter(tmp.dir);
    defer cwd.deinit();

    var host: Host = Host.init(a, system_runner);
    defer host.deinit();
    var repo = try open(&host);
    defer repo.deinit();
    try std.testing.expectEqualStrings("trees", repo.dir);
    try std.testing.expectEqualStrings("wt/", repo.prefix);
    const path = try create(&host, &repo, "w1");
    defer a.free(path);
    const expected = try std.fmt.allocPrint(a, "{s}/trees/w1", .{root});
    defer a.free(expected);
    try std.testing.expect(pathsEqual(expected, path));
    const inside = try gitOutIn(a, path, &.{ "git", "branch", "--show-current" });
    defer a.free(inside);
    try std.testing.expectEqualStrings("wt/w1", inside);
}

test "P27 destroy removes a clean, pushed worktree and deletes its branch" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try iog.realpathAlloc(a, tmp.dir, ".");
    defer a.free(root);
    try initRepo(a, &tmp, root);

    var cwd = try path_guard.CwdGuard.enter(tmp.dir);
    defer cwd.deinit();

    var host: Host = Host.init(a, system_runner);
    defer host.deinit();
    var repo = try open(&host);
    defer repo.deinit();

    const path = try create(&host, &repo, "w1");
    defer a.free(path);

    const reply = try runIn(a, &host, &repo, .worktree_destroy, "w1");
    defer a.free(reply.text);
    try std.testing.expect(reply.ok);
    // `✅ Worktree "<name>" destroyed\n   Path:   <path> (removed)\n   Branch: <branch> (deleted)`
    // (`extensions/worktree.ts:577-584`).
    const wanted = try std.fmt.allocPrint(a, "\u{2705} Worktree \"w1\" destroyed\n   Path:   {s} (removed)\n   Branch: worktree/w1 (deleted)", .{path});
    defer a.free(wanted);
    try std.testing.expectEqualStrings(wanted, reply.text);
    try std.testing.expect(!iog.pathExistsAbsolute(path));

    // `git branch -D "${branch}" 2>/dev/null || true` (`:567-575`).
    const kept = try gitOutIn(a, root, &.{ "git", "branch", "--list", "worktree/w1" });
    defer a.free(kept);
    try std.testing.expectEqualStrings("", kept);

    // A name pz no longer owns is not a worktree pz can remove twice.
    try std.testing.expectError(error.Missing, destroy(&host, &repo, "w1"));
}

test "P27 destroy refuses a dirty worktree and retains the data" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try iog.realpathAlloc(a, tmp.dir, ".");
    defer a.free(root);
    try initRepo(a, &tmp, root);

    var cwd = try path_guard.CwdGuard.enter(tmp.dir);
    defer cwd.deinit();

    var host: Host = Host.init(a, system_runner);
    defer host.deinit();
    var repo = try open(&host);
    defer repo.deinit();

    const path = try create(&host, &repo, "w1");
    defer a.free(path);
    // Untracked work counts: it is work the user would lose.
    try iog.writeFile(iog.cwd(), ".worktrees/w1/work.txt", "unfinished\n");

    try std.testing.expectError(error.Dirty, destroy(&host, &repo, "w1"));
    try std.testing.expectEqual(@as(usize, 1), host.count);
    try std.testing.expect(iog.pathExistsAbsolute(path));
    const still = try gitOutIn(a, root, &.{ "git", "worktree", "list", "--porcelain" });
    defer a.free(still);
    try std.testing.expect(std.mem.indexOf(u8, still, ".worktrees/w1") != null);

    const reply = try runIn(a, &host, &repo, .worktree_destroy, "w1");
    defer a.free(reply.text);
    try std.testing.expect(!reply.ok);
    // `Failed to destroy worktree: <message>` (`extensions/worktree.ts:594`).
    try std.testing.expect(std.mem.startsWith(u8, reply.text, "Failed to destroy worktree: "));
    try std.testing.expect(std.mem.indexOf(u8, reply.text, "1 uncommitted change(s)") != null);

    // Committing the file does not make it pushed: the commit is refused next.
    try gitIn(a, path, &.{ "git", "add", "-A" });
    try gitIn(a, path, &.{ "git", "commit", "-q", "-m", "work" });
    try std.testing.expectError(error.Unpushed, destroy(&host, &repo, "w1"));
    try std.testing.expectEqual(@as(usize, 1), host.count);
    try std.testing.expect(iog.pathExistsAbsolute(path));
}

test "P27 destroy answers the package's missing-name and usage texts" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try iog.realpathAlloc(a, tmp.dir, ".");
    defer a.free(root);
    try initRepo(a, &tmp, root);

    var cwd = try path_guard.CwdGuard.enter(tmp.dir);
    defer cwd.deinit();

    var host: Host = Host.init(a, system_runner);
    defer host.deinit();
    var repo = try open(&host);
    defer repo.deinit();

    // `Usage: /worktree destroy <name>` (`extensions/worktree.ts:522-525`).
    const usage = try runIn(a, &host, &repo, .worktree_destroy, "");
    defer a.free(usage.text);
    try std.testing.expect(!usage.ok);
    try std.testing.expectEqualStrings("Usage: /worktree destroy <name>", usage.text);

    // `Worktree "<name>" does not exist at <path>` (`:536-541`).
    const missing = try runIn(a, &host, &repo, .worktree_destroy, "nope");
    defer a.free(missing.text);
    try std.testing.expect(!missing.ok);
    const slash_root = try slashed(a, root);
    defer a.free(slash_root);
    const wanted = try std.fmt.allocPrint(a, "Worktree \"nope\" does not exist at {s}/.worktrees/nope", .{slash_root});
    defer a.free(wanted);
    try std.testing.expectEqualStrings(wanted, missing.text);
}

test "P27 destroy refuses the worktree the run is standing in" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try iog.realpathAlloc(a, tmp.dir, ".");
    defer a.free(root);
    try initRepo(a, &tmp, root);

    var cwd = try path_guard.CwdGuard.enter(tmp.dir);
    defer cwd.deinit();

    var host: Host = Host.init(a, system_runner);
    defer host.deinit();
    var repo = try open(&host);
    defer repo.deinit();

    const path = try create(&host, &repo, "w1");
    defer a.free(path);
    const selected = try select(&host, &repo, "w1");
    defer a.free(selected);

    var inside = try open(&host);
    defer inside.deinit();
    try std.testing.expectError(error.InPlace, destroy(&host, &inside, "w1"));
    const reply = try runIn(a, &host, &inside, .worktree_destroy, "w1");
    defer a.free(reply.text);
    try std.testing.expect(!reply.ok);
    try std.testing.expect(std.mem.indexOf(u8, reply.text, "is this run's working directory") != null);
    try std.testing.expect(iog.pathExistsAbsolute(path));
}

test "P27 the four commands answer with the package's texts" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try iog.realpathAlloc(a, tmp.dir, ".");
    defer a.free(root);
    try initRepo(a, &tmp, root);

    var cwd = try path_guard.CwdGuard.enter(tmp.dir);
    defer cwd.deinit();

    // `/worktree list` prints `git worktree list`, or `No worktrees` when empty
    // (`handleList`, `extensions/worktree.ts:527-531`). The run itself is a
    // worktree of the repository, so the listing is never empty here.
    const listed = try run(a, .worktree_list, "");
    defer a.free(listed.text);
    try std.testing.expect(listed.ok);
    const slash_root = try slashed(a, root);
    defer a.free(slash_root);
    try std.testing.expect(std.mem.indexOf(u8, listed.text, slash_root) != null);

    // `/worktree help` is the package's help block (`:451-462`).
    const help = try run(a, .worktree, "help");
    defer a.free(help.text);
    try std.testing.expect(help.ok);
    try std.testing.expect(std.mem.startsWith(u8, help.text, "Usage:\n  /worktree [name]         \u{2014} Create a new worktree (auto-generates name if omitted)\n"));
    try std.testing.expect(std.mem.endsWith(u8, help.text, "Shortcuts: /worktree-create, /worktree-destroy, /worktree-list"));

    // `/worktree-create <name>` reports the package's ready block (`:508-516`).
    const made = try run(a, .worktree_create, "w1");
    defer a.free(made.text);
    try std.testing.expect(made.ok);
    const path = try std.fmt.allocPrint(a, "{s}/.worktrees/w1", .{slash_root});
    defer a.free(path);
    const ready = try std.fmt.allocPrint(
        a,
        "\u{2705} Worktree \"w1\" ready\n   Path:   {s}\n   Branch: worktree/w1\n   Start PI: cd {s} && pi",
        .{ path, path },
    );
    defer a.free(ready);
    try std.testing.expectEqualStrings(ready, made.text);

    // `/worktree w1` is `create`, so a name that already exists is refused.
    const again = try run(a, .worktree, "w1");
    defer a.free(again.text);
    try std.testing.expect(!again.ok);
    try std.testing.expect(std.mem.startsWith(u8, again.text, "Failed to create worktree: "));

    // `/worktree create w2` and `/worktree new w3` are the same handler.
    for ([_][]const u8{ "create w2", "new w3" }) |line| {
        const sub = try run(a, .worktree, line);
        defer a.free(sub.text);
        try std.testing.expect(sub.ok);
        try std.testing.expect(std.mem.indexOf(u8, sub.text, " ready\n   Path:   ") != null);
    }
    // `/worktree ls` lists, `/worktree w2` would create and is refused instead.
    const ls = try run(a, .worktree, "ls");
    defer a.free(ls.text);
    try std.testing.expect(ls.ok);
    try std.testing.expect(std.mem.indexOf(u8, ls.text, ".worktrees/w2") != null);

    // The command table maps the captured names and nothing else.
    try std.testing.expectEqual(Command.worktree, commandNamed("worktree").?);
    try std.testing.expectEqual(Command.worktree_create, commandNamed("worktree-create").?);
    try std.testing.expectEqual(Command.worktree_destroy, commandNamed("worktree-destroy").?);
    try std.testing.expectEqual(Command.worktree_list, commandNamed("worktree-list").?);
    try std.testing.expectEqual(@as(?Command, null), commandNamed("worktrees"));
}

test "P27 a name that is not the package's is refused in the package's words" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try iog.realpathAlloc(a, tmp.dir, ".");
    defer a.free(root);
    try initRepo(a, &tmp, root);

    var cwd = try path_guard.CwdGuard.enter(tmp.dir);
    defer cwd.deinit();

    var host: Host = Host.init(a, system_runner);
    defer host.deinit();
    var repo = try open(&host);
    defer repo.deinit();

    for ([_][]const u8{ "../foreign", "a/b", "a\\b", "a:b", "a b", "/abs", "a.b" }) |bad| {
        try std.testing.expect(!validName(bad));
        const reply = try runIn(a, &host, &repo, .worktree_create, bad);
        defer a.free(reply.text);
        try std.testing.expect(!reply.ok);
        // `Name must be alphanumeric with hyphens/underscores only` (`:488-493`).
        try std.testing.expectEqualStrings("Name must be alphanumeric with hyphens/underscores only", reply.text);
    }
}

test "P27 a name is `/^[a-zA-Z0-9_-]+$/` and the branch carries it" {
    // `handleCreate` (`extensions/worktree.ts:487`). A leading `.` or `-` is a
    // name the package accepts, so pz accepts it too.
    for ([_][]const u8{ "w1", "feature-2", "a_b-c", "0", "A", "-x", "_x" }) |good| try std.testing.expect(validName(good));
    for ([_][]const u8{ "", ".", "..", "a.b_c", ".hidden", "a/b", "a\\b", "a:b", "a b", "../x", "/abs", "~" }) |bad| {
        try std.testing.expect(!validName(bad));
    }
    var long: [max_name + 1]u8 = @splat('x');
    try std.testing.expect(!validName(&long));
    try std.testing.expect(validName(long[0..max_name]));
}

test "P27 generateName picks one adjective and one noun from the package's lists" {
    const a = std.testing.allocator;
    const first = struct {
        fn pick(_: usize) usize {
            return 0;
        }
    }.pick;
    const last = struct {
        fn pick(n: usize) usize {
            return n - 1;
        }
    }.pick;
    const head = try generateName(a, first);
    defer a.free(head);
    // `ADJECTIVES[0]` is "bright" and `NOUNS[0]` is "ant" (`:16`, `:70`).
    try std.testing.expectEqualStrings("bright-ant", head);
    const tail = try generateName(a, last);
    defer a.free(tail);
    // `ADJECTIVES[49]` is "glad" and `NOUNS[49]` is "crab".
    try std.testing.expectEqualStrings("glad-crab", tail);
    const ran = try randomName(a);
    defer a.free(ran);
    try std.testing.expect(validName(ran));
    try std.testing.expect(std.mem.indexOfScalar(u8, ran, '-') != null);
}

test "P27 --worktree enters the named worktree, and outside a repository says so" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try iog.realpathAlloc(a, tmp.dir, ".");
    defer a.free(root);
    try initRepo(a, &tmp, root);

    var cwd = try path_guard.CwdGuard.enter(tmp.dir);
    defer cwd.deinit();

    var host: Host = Host.init(a, system_runner);
    defer host.deinit();
    var repo = try open(&host);
    defer repo.deinit();
    const path = try create(&host, &repo, "w1");
    defer a.free(path);

    // `--worktree w1` is the flag's whole effect: the run starts inside it.
    const entered = try enter(a, "w1");
    defer a.free(entered);
    const now = try iog.realpathAlloc(a, iog.cwd(), ".");
    defer a.free(now);
    try std.testing.expect(pathsEqual(path, now));
    try std.testing.expectError(error.Missing, enter(a, "nope"));

    // A test directory inside pz's own repository would still be a repository,
    // so the not-a-repository answers come from a runner that says so.
    var fake: FakeRunner = .{};
    var fake_host: Host = Host.init(a, fake.runner());
    defer fake_host.deinit();
    try std.testing.expectError(error.NotAGitRepo, open(&fake_host));
}

test "P27 a git that is not on PATH is a refusal, not a crash" {
    const a = std.testing.allocator;
    const missing: Runner = .{ .context = null, .run_fn = struct {
        fn run(_: ?*anyopaque, _: Allocator, _: []const []const u8) Error!Ran {
            return error.GitMissing;
        }
    }.run };
    var host: Host = Host.init(a, missing);
    defer host.deinit();
    try std.testing.expectError(error.GitMissing, open(&host));
    var repo = Repo{
        .alloc = a,
        .common_dir = try a.dupe(u8, "/r/.git"),
        .top = try a.dupe(u8, "/r"),
        .root_dir = try a.dupe(u8, "/r"),
        .dir = try a.dupe(u8, dir_name),
        .prefix = try a.dupe(u8, branch_prefix),
    };
    defer repo.deinit();
    const reply = try runIn(a, &host, &repo, .worktree_create, "w1");
    defer a.free(reply.text);
    try std.testing.expect(!reply.ok);
    // `Failed to create worktree: <message>` (`extensions/worktree.ts:518`).
    try std.testing.expectEqualStrings("Failed to create worktree: git is not on PATH", reply.text);

    // A git refusal carries git's own first line.
    var failing: FakeRunner = .{ .code = 128, .stderr = "fatal: 'w1' is already checked out\nsecond line\n" };
    var failing_host: Host = Host.init(a, failing.runner());
    defer failing_host.deinit();
    try std.testing.expectError(error.GitFailed, gitExpected(&failing_host, "/r", &.{"worktree"}));
    try std.testing.expectEqualStrings("fatal: 'w1' is already checked out", failing_host.last);
}

test "PZZ fork branches from the parent HEAD, childStatus names commits and files, settle keeps work and removes a clean worktree" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try iog.realpathAlloc(a, tmp.dir, ".");
    defer a.free(root);
    try initRepo(a, &tmp, root);
    var cwd = try path_guard.CwdGuard.enter(tmp.dir);
    defer cwd.deinit();

    var host: Host = Host.init(a, system_runner);
    defer host.deinit();
    var repo = try open(&host);
    defer repo.deinit();
    const head = try gitOutIn(a, root, &.{ "git", "rev-parse", "HEAD" });
    defer a.free(head);

    // The parent's uncommitted file is counted and stays out of the worktree.
    try iog.writeFile(iog.cwd(), "dirty.txt", "parent only\n");

    var clean = try fork(&host, &repo, "kid-clean");
    defer clean.deinit(a);
    try std.testing.expectEqualStrings("worktree/kid-clean", clean.branch);
    try std.testing.expectEqualStrings(head, clean.base);
    try std.testing.expectEqual(@as(usize, 1), clean.parent_dirty);
    const clean_expected = try std.fmt.allocPrint(a, "{s}/.worktrees/kid-clean", .{root});
    defer a.free(clean_expected);
    try std.testing.expect(pathsEqual(clean_expected, clean.path));
    const dirty_in_child = try std.fmt.allocPrint(a, "{s}/dirty.txt", .{clean.path});
    defer a.free(dirty_in_child);
    try std.testing.expect(!iog.pathExistsAbsolute(dirty_in_child));

    var empty = try childStatus(&host, &repo, &clean);
    defer empty.deinit(a);
    try std.testing.expect(!empty.changed());

    var gone = try settle(&host, &repo, &clean);
    defer gone.deinit(a);
    try std.testing.expect(!gone.kept);
    try std.testing.expect(!iog.pathExistsAbsolute(clean.path));
    // `for-each-ref` names branches without `git branch`'s `*`/`+` checkout
    // markers, so the deleted branch is compared as the empty list.
    const clean_branch = try gitOutIn(a, root, &.{ "git", "for-each-ref", "--format=%(refname:short)", "refs/heads/worktree/kid-clean" });
    defer a.free(clean_branch);
    try std.testing.expectEqualStrings("", clean_branch);

    var kid = try fork(&host, &repo, "kid-work");
    defer kid.deinit(a);
    try iog.writeFile(iog.cwd(), ".worktrees/kid-work/shared.txt", "kid\n");
    var dirty = try childStatus(&host, &repo, &kid);
    defer dirty.deinit(a);
    try std.testing.expect(dirty.changed());
    try std.testing.expectEqual(@as(usize, 0), dirty.commits.len);
    try std.testing.expectEqual(@as(usize, 1), dirty.files.len);
    try std.testing.expectEqualStrings("shared.txt", dirty.files[0]);

    var kept = try settle(&host, &repo, &kid);
    defer kept.deinit(a);
    try std.testing.expect(kept.kept);
    try std.testing.expect(iog.pathExistsAbsolute(kid.path));
    const kept_branch = try gitOutIn(a, root, &.{ "git", "for-each-ref", "--format=%(refname:short)", "refs/heads/worktree/kid-work" });
    defer a.free(kept_branch);
    try std.testing.expectEqualStrings("worktree/kid-work", kept_branch);
    // The kept branch is off the parent's HEAD and nothing was merged back:
    // the parent's HEAD is still the commit the worktree forked from.
    const parent_head = try gitOutIn(a, root, &.{ "git", "rev-parse", "HEAD" });
    defer a.free(parent_head);
    try std.testing.expectEqualStrings(head, parent_head);
    const unmerged = try gitOutIn(a, root, &.{ "git", "log", "--format=%s", "HEAD..worktree/kid-work" });
    defer a.free(unmerged);
    try std.testing.expectEqualStrings("", unmerged);

    try gitIn(a, kid.path, &.{ "git", "add", "-A" });
    try gitIn(a, kid.path, &.{ "git", "commit", "-q", "-m", "kid work" });
    var committed = try childStatus(&host, &repo, &kid);
    defer committed.deinit(a);
    try std.testing.expect(committed.changed());
    try std.testing.expectEqual(@as(usize, 1), committed.commits.len);
    try std.testing.expectEqualStrings("kid work", committed.commits[0].subject);
    try std.testing.expectEqual(@as(usize, 7), committed.commits[0].short.len);
    try std.testing.expectEqual(@as(usize, 1), committed.files.len);
    try std.testing.expectEqualStrings("shared.txt", committed.files[0]);

    // The parent still carries its own dirty file and none of the child's.
    const parent_shared = try std.fmt.allocPrint(a, "{s}/shared.txt", .{root});
    defer a.free(parent_shared);
    try std.testing.expect(!iog.pathExistsAbsolute(parent_shared));
    const kid_dirty = try std.fmt.allocPrint(a, "{s}/dirty.txt", .{kid.path});
    defer a.free(kid_dirty);
    try std.testing.expect(!iog.pathExistsAbsolute(kid_dirty));
    const root_dirty = try std.fmt.allocPrint(a, "{s}/dirty.txt", .{root});
    defer a.free(root_dirty);
    try std.testing.expect(iog.pathExistsAbsolute(root_dirty));
}

test "PZZ-24 settle keeps a commit the child's branch has and its HEAD does not" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try iog.realpathAlloc(a, tmp.dir, ".");
    defer a.free(root);
    try initRepo(a, &tmp, root);
    var host: Host = Host.init(a, system_runner);
    defer host.deinit();
    var repo = try openAt(&host, root);
    defer repo.deinit();
    var kid = try fork(&host, &repo, "kid");
    defer kid.deinit(a);
    try gitIn(a, kid.path, &.{ "git", "commit", "-q", "--allow-empty", "-m", "work" });
    // The child looks at where it came from, and ends there.
    try gitIn(a, kid.path, &.{ "git", "checkout", "-q", "--detach", kid.base });

    var settled = try settle(&host, &repo, &kid);
    defer settled.deinit(a);
    try std.testing.expect(settled.kept);
    try std.testing.expectEqual(@as(usize, 1), settled.commits.len);
    try std.testing.expectEqualStrings("work", settled.commits[0].subject);
    const subject = try gitOutIn(a, root, &.{ "git", "log", "-1", "--format=%s", "worktree/kid" });
    defer a.free(subject);
    try std.testing.expectEqualStrings("work", subject);
}

test "PZZ-24 childStatus names files the way they are written" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try iog.realpathAlloc(a, tmp.dir, ".");
    defer a.free(root);
    try initRepo(a, &tmp, root);
    var host: Host = Host.init(a, system_runner);
    defer host.deinit();
    var repo = try openAt(&host, root);
    defer repo.deinit();
    var kid = try fork(&host, &repo, "kid");
    defer kid.deinit(a);
    for ([_][]const u8{ "gr\u{f6}\u{df}e \u{6f22}.txt", "new \u{e9}.txt" }, 0..) |name, i| {
        const path = try std.fmt.allocPrint(a, "{s}/{s}", .{ kid.path, name });
        defer a.free(path);
        try iog.writeFile(iog.cwd(), path, "x\n");
        if (i == 0) try gitIn(a, kid.path, &.{ "git", "add", "-A" });
    }
    var status = try childStatus(&host, &repo, &kid);
    defer status.deinit(a);
    try std.testing.expectEqual(@as(usize, 2), status.files.len);
    try std.testing.expectEqualStrings("gr\u{f6}\u{df}e \u{6f22}.txt", status.files[0]);
    try std.testing.expectEqualStrings("new \u{e9}.txt", status.files[1]);
}
