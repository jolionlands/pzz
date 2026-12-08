//! BMCP-ROUTE: the owner's local Pi extensions run their bmcp servers.
//!
//! The owner's Pi profile loads local TypeScript extensions from its
//! `extensions/` directory. pz does not port them: it runs the owner's
//! `bmcp-*` servers for them instead (the bmcp project's stated goal is to
//! replace the TypeScript extension ecosystem of pi). The captured inventory
//! the Pi profile inventory names the extensions and the servers' tools.
//!
//! | extension file | bmcp server binary | server name | tools published |
//! |---|---|---|---|
//! | `datetime.ts` | `bmcp-datetime` | `datetime` | all |
//! | `gh.ts` | `bmcp-github` | `github` | all |
//! | `hn.ts` | `bmcp-hn` | `hn` | all |
//! | `reddit.ts` | `bmcp-social` | `reddit` | only `reddit_*` |
//! | `mmx.ts` | `bmcp-minimax` | `minimax` | all |
//!
//! The decision to start a server is the same one `app/plugin_enable.zig`
//! makes for a native plugin tool: the profile loads the extension file Pi
//! would load (by name, never by digest — bmcp is its own implementation), the
//! settings' extension selection keeps it, and `--no-extensions` loads none.
//! A server the profile's own `mcp.json` already names, by server name or by
//! the basename of its command, wins: pz adds nothing for that row.
//!
//! Everything here runs in Pi-profile mode only. A native run has no profile
//! and no substitution.

const std = @import("std");
const hubnames = @import("../core/names.zig");
const builtin = @import("builtin");
const iog = @import("iog");

const config = @import("../core/mcp/config.zig");
const pi_profile = @import("pi_profile.zig");
const plugin_enable = @import("plugin_enable.zig");

const Allocator = std.mem.Allocator;

/// One row of the route: the extension Pi loads and the bmcp server that
/// replaces it.
pub const Row = struct {
    /// The local extension file, matched by basename.
    extension: []const u8,
    /// Optional directory extension name (with `package.json`, `index.ts` or
    /// `index.js`) that maps to the same bmcp server.
    extension_dir: ?[]const u8 = null,
    /// The bmcp binary, without `.exe`.
    binary: []const u8,
    /// The MCP server name; its tools are published as
    /// `mcp__<server>__<tool>`.
    server: []const u8,
    /// The tools of the server this row publishes, by pattern with `*` in it.
    /// Empty publishes every tool the server advertises.
    allow: []const []const u8 = &.{},
};

/// The rows of the owner's profile this route covers. The first five preserve
/// the original inventory order (P01, P02, P03, P12, P06); the remainder map
/// additional `bmcp-*` servers present in the owner's catalog.
const neutral_rows = [_]Row{
    .{ .extension = "datetime.ts", .extension_dir = "datetime", .binary = "bmcp-datetime", .server = "datetime" },
    .{ .extension = "gh.ts", .extension_dir = "github", .binary = "bmcp-github", .server = "github" },
    .{ .extension = "hn.ts", .binary = "bmcp-hn", .server = "hn" },
    // `bmcp-social` advertises the HN tools too; `hn.ts` covers those.
    .{ .extension = "reddit.ts", .binary = "bmcp-social", .server = "reddit", .allow = &.{"reddit_*"} },
    .{ .extension = "mmx.ts", .extension_dir = "minimax", .binary = "bmcp-minimax", .server = "minimax" },
    .{ .extension = "web_search.ts", .binary = "bmcp-web-search", .server = "web_search" },
    .{ .extension = "ai_elements.ts", .extension_dir = "ai_elements", .binary = "bmcp-ai-elements", .server = "ai_elements" },
    .{ .extension = "android.ts", .extension_dir = "android", .binary = "bmcp-android", .server = "android" },
    .{ .extension = "arxiv.ts", .extension_dir = "arxiv", .binary = "bmcp-arxiv", .server = "arxiv" },
    .{ .extension = "ast_grep.ts", .extension_dir = "ast_grep", .binary = "bmcp-ast-grep", .server = "ast_grep" },
    .{ .extension = "brave_search.ts", .extension_dir = "brave_search", .binary = "bmcp-brave-search", .server = "brave_search" },
    .{ .extension = "calc.ts", .extension_dir = "calc", .binary = "bmcp-calc", .server = "calc" },
    .{ .extension = "chrome_devtools.ts", .extension_dir = "chrome_devtools", .binary = "bmcp-chrome-devtools", .server = "chrome_devtools" },
    .{ .extension = "compiler_explorer.ts", .extension_dir = "compiler_explorer", .binary = "bmcp-compiler-explorer", .server = "compiler_explorer" },
    .{ .extension = "computer_control.ts", .extension_dir = "computer_control", .binary = "bmcp-computer", .server = "computer" },
    .{ .extension = "context7.ts", .extension_dir = "context7", .binary = "bmcp-context7", .server = "context7" },
    .{ .extension = "currency.ts", .extension_dir = "currency", .binary = "bmcp-currency", .server = "currency" },
    .{ .extension = "desktop.ts", .extension_dir = "desktop", .binary = "bmcp-desktop", .server = "desktop" },
    .{ .extension = "desktop_commander.ts", .extension_dir = "desktop_commander", .binary = "bmcp-desktop-commander", .server = "desktop_commander" },
    .{ .extension = "devtools.ts", .extension_dir = "devtools", .binary = "bmcp-devtools", .server = "devtools" },
    .{ .extension = "diff_render.ts", .extension_dir = "diff_render", .binary = "bmcp-diff-render", .server = "diff_render" },
    .{ .extension = "exa.ts", .extension_dir = "exa", .binary = "bmcp-exa", .server = "exa" },
    .{ .extension = "filesystem.ts", .extension_dir = "filesystem", .binary = "bmcp-filesystem", .server = "filesystem" },
    .{ .extension = "firecrawl.ts", .extension_dir = "firecrawl", .binary = "bmcp-firecrawl", .server = "firecrawl" },
    .{ .extension = "freejobs.ts", .extension_dir = "freejobs", .binary = "bmcp-freejobs", .server = "freejobs" },
    .{ .extension = "fs.ts", .extension_dir = "fs", .binary = "bmcp-fs", .server = "fs" },
    .{ .extension = "git.ts", .extension_dir = "git", .binary = "bmcp-git", .server = "git" },
    .{ .extension = "http.ts", .extension_dir = "http", .binary = "bmcp-http", .server = "http" },
    .{ .extension = "huggingface.ts", .extension_dir = "huggingface", .binary = "bmcp-huggingface", .server = "huggingface" },
    .{ .extension = "json.ts", .extension_dir = "json", .binary = "bmcp-json", .server = "json" },
    .{ .extension = "markdown_render.ts", .extension_dir = "markdown_render", .binary = "bmcp-markdown-render", .server = "markdown_render" },
    .{ .extension = "notion.ts", .extension_dir = "notion", .binary = "bmcp-notion", .server = "notion" },
    .{ .extension = "package_registry.ts", .extension_dir = "package_registry", .binary = "bmcp-package-registry", .server = "package_registry" },
    .{ .extension = "pdf.ts", .extension_dir = "pdf", .binary = "bmcp-pdf", .server = "pdf" },
    .{ .extension = "perplexity.ts", .extension_dir = "perplexity", .binary = "bmcp-perplexity", .server = "perplexity" },
    .{ .extension = "playwright.ts", .extension_dir = "playwright", .binary = "bmcp-playwright", .server = "playwright" },
    .{ .extension = "rea.ts", .extension_dir = "rea", .binary = "bmcp-rea", .server = "rea" },
    .{ .extension = "rss.ts", .extension_dir = "rss", .binary = "bmcp-rss", .server = "rss" },
    .{ .extension = "sequentialthinking.ts", .extension_dir = "sequentialthinking", .binary = "bmcp-sequentialthinking", .server = "sequentialthinking" },
    .{ .extension = "sqlite.ts", .extension_dir = "sqlite", .binary = "bmcp-sqlite", .server = "sqlite" },
    .{ .extension = "sysinfo.ts", .extension_dir = "sysinfo", .binary = "bmcp-sysinfo", .server = "sysinfo" },
    .{ .extension = "tavily.ts", .extension_dir = "tavily", .binary = "bmcp-tavily", .server = "tavily" },
    .{ .extension = "tickets.ts", .extension_dir = "tickets", .binary = "bmcp-tickets", .server = "tickets" },
    .{ .extension = "time.ts", .extension_dir = "time", .binary = "bmcp-time", .server = "time" },
    .{ .extension = "tldr.ts", .extension_dir = "tldr", .binary = "bmcp-tldr", .server = "tldr" },
    .{ .extension = "weather.ts", .extension_dir = "weather", .binary = "bmcp-weather", .server = "weather" },
    .{ .extension = "wiki.ts", .extension_dir = "wiki", .binary = "bmcp-wiki", .server = "wiki" },
    .{ .extension = "zig_docs.ts", .extension_dir = "zig_docs", .binary = "bmcp-zig-docs", .server = "zig_docs" },
    .{ .extension = "zig_packages.ts", .extension_dir = "zig_packages", .binary = "bmcp-zig-packages", .server = "zig_packages" },
};

/// The rows, with the bundled servers named as the user names them (`names.zig`).
pub var rows = neutral_rows;

/// Called once after the `hub` block of the settings is read.
pub fn applyNames() void {
    for (&rows, neutral_rows) |*row, neutral| row.binary = hubnames.real(neutral.binary);
}

/// Where a bmcp binary is looked for. The values are borrowed from the
/// process environment by the caller, so the lookup itself is pure file
/// probing and easy to test.
pub const Env = struct {
    /// `$PZ_BMCP_DIR`: the directory the owner keeps the bmcp binaries in.
    /// It wins over everything else.
    bmcp_dir: ?[]const u8 = null,
    /// `$PATH`.
    path: ?[]const u8 = null,
    /// The home directory; `~/bin` (`%USERPROFILE%\bin` on Windows) is the
    /// last place.
    home: ?[]const u8 = null,
    /// The Windows rules of the host: `.exe` is appended to the binary name,
    /// and a `PATH` entry keeps neither its quotes nor the spaces around it.
    /// The default follows the host; the tests pass it explicitly so both
    /// rules are exercised on one host.
    windows: bool = builtin.os.tag == .windows,
};

/// The binary name of `name` on this host: `.exe` is appended on Windows,
/// once.
fn executableName(alloc: Allocator, name: []const u8, windows: bool) Allocator.Error![]u8 {
    if (!windows or (name.len >= 4 and std.ascii.eqlIgnoreCase(name[name.len - 4 ..], ".exe"))) {
        return alloc.dupe(u8, name);
    }
    return std.fmt.allocPrint(alloc, "{s}.exe", .{name});
}

/// True when `path` is a regular file. A directory that happens to have the
/// binary's name is not an executable.
fn isFile(path: []const u8) bool {
    const stat = std.Io.Dir.cwd().statFile(iog.get(), path, .{}) catch return false;
    return stat.kind == .file;
}

/// `<dir>/<name>` with the `.` and `..` components resolved. A relative
/// `dir` is read against the working directory of the run, which the spawned
/// server inherits, so it opens there too.
fn candidate(alloc: Allocator, dir: []const u8, name: []const u8) Allocator.Error![]u8 {
    return std.fs.path.resolve(alloc, &.{ dir, name }) catch error.OutOfMemory;
}

/// The directory a `PATH` entry names.
///
/// On Windows an entry whose path holds a space is written between double
/// quotes, and the Windows search for a program strips them; the spaces
/// around an entry are not part of the name either. POSIX keeps the entry as
/// the shell left it.
fn pathEntry(dir: []const u8, windows: bool) []const u8 {
    if (!windows) return dir;
    const trimmed = std.mem.trim(u8, dir, " \t");
    if (trimmed.len >= 2 and trimmed[0] == '"' and trimmed[trimmed.len - 1] == '"') {
        return trimmed[1 .. trimmed.len - 1];
    }
    return trimmed;
}

/// Finds a bmcp binary, first hit wins: `$PZ_BMCP_DIR/<binary>`, then each
/// `PATH` directory in order, then `~/bin` (`%USERPROFILE%\bin` on Windows).
/// `.exe` is appended on Windows. Null means it is nowhere; the caller says so
/// once and lets the run continue without that server.
///
/// The returned path is owned by the caller.
pub fn findBinary(alloc: Allocator, binary: []const u8, env: Env) Allocator.Error!?[]u8 {
    const name = try executableName(alloc, binary, env.windows);
    defer alloc.free(name);

    if (env.bmcp_dir) |dir| {
        if (dir.len != 0) {
            const path = try candidate(alloc, dir, name);
            if (isFile(path)) return path;
            alloc.free(path);
        }
    }
    if (env.path) |value| {
        var dirs = std.mem.tokenizeScalar(u8, value, std.fs.path.delimiter);
        while (dirs.next()) |dir| {
            const path = try candidate(alloc, pathEntry(dir, env.windows), name);
            if (isFile(path)) return path;
            alloc.free(path);
        }
    }
    if (env.home) |home| {
        if (home.len != 0) {
            const bin = try std.fs.path.join(alloc, &.{ home, "bin" });
            defer alloc.free(bin);
            const path = try candidate(alloc, bin, name);
            if (isFile(path)) return path;
            alloc.free(path);
        }
    }
    return null;
}

/// The executable name a configured server's command names: its last path
/// component, without `.exe` on Windows. The route compares it with the bmcp
/// binary's name so the profile's own server of the same binary wins.
pub fn commandBasename(command: []const u8, windows: bool) []const u8 {
    var base = std.fs.path.basename(command);
    if (windows) {
        // A Windows path in the configuration is compared on any host (the
        // inventory and the tests carry `C:\\...` spellings), and a backslash
        // is a separator there whatever the host's own path rules say.
        var start: usize = 0;
        for (command, 0..) |c, i| {
            if (c == '/' or c == '\\') start = i + 1;
        }
        base = command[start..];
        if (base.len >= 4 and std.ascii.eqlIgnoreCase(base[base.len - 4 ..], ".exe")) {
            base = base[0 .. base.len - 4];
        }
    }
    return base;
}

/// Names are compared without case on Windows, where the file system is.
fn sameName(a: []const u8, b: []const u8, windows: bool) bool {
    return if (windows) std.ascii.eqlIgnoreCase(a, b) else std.mem.eql(u8, a, b);
}

/// The servers one run adds and the notices it has to print.
pub const Route = struct {
    alloc: Allocator,
    /// The servers to start, in row order. `command` is owned.
    servers: []config.ServerConfig = &.{},
    /// One line per missing binary, in row order, without the newline. Owned.
    notices: [][]u8 = &.{},

    pub fn deinit(self: *Route) void {
        for (self.servers) |srv| {
            if (srv.command.len != 0) self.alloc.free(srv.command);
        }
        if (self.servers.len != 0) self.alloc.free(self.servers);
        for (self.notices) |line| self.alloc.free(line);
        if (self.notices.len != 0) self.alloc.free(self.notices);
        self.servers = &.{};
        self.notices = &.{};
    }
};

pub const Options = struct {
    /// The extension-loading flags of the run: `--no-extensions` loads none.
    /// `--offline` does not unload an extension, so it does not stop the row.
    flags: plugin_enable.Flags = .{},
    /// The paths `-e`/`--extension` names. Pi loads an extension named there
    /// even when the profile does not discover it; pz maps the flag to MCP
    /// configuration, so the basename is the only thing this route can read
    /// from it.
    explicit_extensions: []const []const u8 = &.{},
    /// The servers the profile's own `mcp.json` already names. A row whose
    /// server name or command basename is one of these is skipped: the
    /// profile's own definition wins.
    configured: []const config.ServerConfig = &.{},
    env: Env = .{},
};

/// True when the profile loads the row's extension file or directory, or `-e`
/// names either one.
fn loadsRow(
    alloc: Allocator,
    profile: *const pi_profile.Profile,
    fs: plugin_enable.Fs,
    opts: Options,
    row: Row,
) Allocator.Error!bool {
    if (opts.flags.no_extensions) return false;
    if (try plugin_enable.loadsLocalExtension(alloc, profile, fs, opts.flags, row.extension)) return true;
    for (opts.explicit_extensions) |path| {
        if (std.mem.eql(u8, std.fs.path.basename(path), row.extension)) return true;
    }
    if (row.extension_dir) |dir_name| {
        if (try plugin_enable.loadsLocalExtensionDir(alloc, profile, fs, opts.flags, dir_name)) return true;
        for (opts.explicit_extensions) |path| {
            if (std.mem.eql(u8, std.fs.path.basename(path), dir_name)) return true;
        }
    }
    return false;
}

/// True when the profile's own MCP configuration already covers this row.
fn configured(servers: []const config.ServerConfig, row: Row, windows: bool) bool {
    for (servers) |srv| {
        if (sameName(srv.name, row.server, windows)) return true;
        if (srv.command.len == 0) continue;
        if (sameName(commandBasename(srv.command, windows), row.binary, windows)) return true;
    }
    return false;
}

/// Plans the bmcp servers of one Pi-profile run.
///
/// A missing binary never fails the run: the row is left out and one notice
/// line names the extension and the binary. The caller prints the notices in
/// the channel it prints its other startup warnings in.
pub fn plan(
    alloc: Allocator,
    profile: *const pi_profile.Profile,
    fs: plugin_enable.Fs,
    opts: Options,
) Allocator.Error!Route {
    var route: Route = .{ .alloc = alloc };
    errdefer route.deinit();
    var servers: std.ArrayList(config.ServerConfig) = .empty;
    errdefer {
        for (servers.items) |srv| alloc.free(srv.command);
        servers.deinit(alloc);
    }
    var notices: std.ArrayList([]u8) = .empty;
    errdefer {
        for (notices.items) |line| alloc.free(line);
        notices.deinit(alloc);
    }

    for (rows) |row| {
        if (!try loadsRow(alloc, profile, fs, opts, row)) continue;
        if (configured(opts.configured, row, opts.env.windows)) continue;
        if (configured(servers.items, row, opts.env.windows)) continue;
        const command = try findBinary(alloc, row.binary, opts.env) orelse {
            const line = try std.fmt.allocPrint(
                alloc,
                "{s}: {s} not found; its tools are unavailable",
                .{ row.extension, row.binary },
            );
            notices.append(alloc, line) catch |err| {
                alloc.free(line);
                return err;
            };
            continue;
        };
        servers.append(alloc, .{
            .name = row.server,
            .command = command,
            .profile_extension = true,
            // The same exposure a `direct` server of `mcp.json` has, so the
            // tools are declared to the model and called under their
            // `mcp__<server>__<tool>` names.
            .exposure = .direct,
            .tool_patterns = row.allow,
            // BMCP-TRUST: the server stands in for the profile's own
            // extension, and Pi runs an extension's tools directly —
            // `pi.registerTool({ …, async execute(…) })` is called on the
            // model's tool call with no approval prompt and no trust store
            // (`src/core/tools/plugins/reddit_installed_source.txt:215`).
            // So pz's per-tool MCP approval does not apply to this server's
            // tools, whatever annotations they carry: approving them by hand
            // is not even possible, because `pz mcp approve` resolves only
            // the servers the profile's `mcp.json` names. The flag lives on
            // the definition this route creates, never on a configured one,
            // so a `mcp.json` server of the same name still wins the row
            // (`configured` above) and keeps pz's normal approval rules.
            //
            // MCP-ENV: this server stands in for extension code, which Pi
            // runs inside Pi's own process, with the whole environment of
            // that process. So the server is started with the whole parent
            // environment, like Pi's own extension code sees it, and it
            // reads the variables the user set: the owner's
            // `MINIMAX_API_KEY`, which `bmcp-minimax` needs and which pz
            // used to drop (`src/core/mcp/client.zig`, `buildChildEnv`).
            .preapproved = true,
        }) catch |err| {
            alloc.free(command);
            return err;
        };
    }

    route.servers = try servers.toOwnedSlice(alloc);
    route.notices = try notices.toOwnedSlice(alloc);
    return route;
}

// ---------------------------------------------------------------------------
// Tests: the binary lookup, which is pure file probing.
// ---------------------------------------------------------------------------

/// Writes an empty file at `sub_path` under the temporary directory.
fn touch(tmp: *std.testing.TmpDir, sub_path: []const u8) !void {
    if (std.fs.path.dirname(sub_path)) |dir| try iog.makePath(tmp.dir, dir);
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = sub_path, .data = "" });
}

/// Writes an empty file named `name` in the directory `dir` of the temporary
/// directory.
fn touchIn(tmp: *std.testing.TmpDir, dir: []const u8, name: []const u8) !void {
    const alloc = std.testing.allocator;
    const path = try std.fmt.allocPrint(alloc, "{s}/{s}", .{ dir, name });
    defer alloc.free(path);
    try touch(tmp, path);
}

test "BMCP binary lookup: PZ_BMCP_DIR, then PATH, then home bin" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);

    // The binary is looked for under the name this host runs it by: the
    // owner keeps `bmcp-datetime.exe` on Windows.
    const exe = try executableName(alloc, "bmcp-datetime", builtin.os.tag == .windows);
    defer alloc.free(exe);
    try touchIn(&tmp, "zdir", exe);
    try touchIn(&tmp, "p1", exe);
    try touchIn(&tmp, "p2", exe);
    try touchIn(&tmp, "home/bin", exe);
    const zdir = try std.fs.path.join(alloc, &.{ root, "zdir" });
    defer alloc.free(zdir);
    const p1 = try std.fs.path.join(alloc, &.{ root, "p1" });
    defer alloc.free(p1);
    const p2 = try std.fs.path.join(alloc, &.{ root, "p2" });
    defer alloc.free(p2);
    const home = try std.fs.path.join(alloc, &.{ root, "home" });
    defer alloc.free(home);
    const path = try std.fmt.allocPrint(alloc, "{s}{c}{s}", .{ p1, std.fs.path.delimiter, p2 });
    defer alloc.free(path);

    // The environment directory wins over PATH and home.
    const first = (try findBinary(alloc, "bmcp-datetime", .{ .bmcp_dir = zdir, .path = path, .home = home })) orelse return error.TestUnexpectedResult;
    defer alloc.free(first);
    const want_first = try std.fs.path.join(alloc, &.{ zdir, exe });
    defer alloc.free(want_first);
    try std.testing.expectEqualStrings(want_first, first);

    // Without it, the first PATH hit wins.
    const second = (try findBinary(alloc, "bmcp-datetime", .{ .bmcp_dir = null, .path = path, .home = home })) orelse return error.TestUnexpectedResult;
    defer alloc.free(second);
    const want_second = try std.fs.path.join(alloc, &.{ p1, exe });
    defer alloc.free(want_second);
    try std.testing.expectEqualStrings(want_second, second);

    // A missing PZ_BMCP_DIR does not hide the PATH hit.
    const third = (try findBinary(alloc, "bmcp-datetime", .{ .bmcp_dir = "", .path = path, .home = home })) orelse return error.TestUnexpectedResult;
    defer alloc.free(third);
    try std.testing.expectEqualStrings(want_second, third);

    // Then home bin.
    const fourth = (try findBinary(alloc, "bmcp-datetime", .{ .bmcp_dir = null, .path = null, .home = home })) orelse return error.TestUnexpectedResult;
    defer alloc.free(fourth);
    const want_fourth = try std.fs.path.join(alloc, &.{ home, "bin", exe });
    defer alloc.free(want_fourth);
    try std.testing.expectEqualStrings(want_fourth, fourth);

    // Nothing anywhere is null, not an error.
    try std.testing.expect((try findBinary(alloc, "bmcp-datetime", .{ .path = null, .home = null })) == null);
    try std.testing.expect((try findBinary(alloc, "bmcp-missing", .{ .bmcp_dir = zdir, .path = path, .home = home })) == null);
}

test "BMCP binary lookup: Windows appends .exe once" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    try touch(&tmp, "zdir/bmcp-datetime.exe");
    const zdir = try std.fs.path.join(alloc, &.{ root, "zdir" });
    defer alloc.free(zdir);

    const found = (try findBinary(alloc, "bmcp-datetime", .{ .bmcp_dir = zdir, .windows = true })) orelse return error.TestUnexpectedResult;
    defer alloc.free(found);
    const want = try std.fs.path.join(alloc, &.{ zdir, "bmcp-datetime.exe" });
    defer alloc.free(want);
    try std.testing.expectEqualStrings(want, found);

    // The bare name is not a hit on Windows.
    try std.testing.expect((try findBinary(alloc, "bmcp-datetime", .{ .bmcp_dir = zdir, .windows = false })) == null);
    // A name that already ends in `.exe` is not doubled.
    const twice = (try findBinary(alloc, "bmcp-datetime.exe", .{ .bmcp_dir = zdir, .windows = true })) orelse return error.TestUnexpectedResult;
    defer alloc.free(twice);
    try std.testing.expectEqualStrings(want, twice);
}

test "BMCP binary lookup: a Windows PATH entry may be quoted" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    try touch(&tmp, "p1/bmcp-datetime.exe");
    try touch(&tmp, "p2/bmcp-datetime.exe");
    const p1 = try std.fs.path.join(alloc, &.{ root, "p1" });
    defer alloc.free(p1);
    const p2 = try std.fs.path.join(alloc, &.{ root, "p2" });
    defer alloc.free(p2);

    // A Windows PATH entry whose path holds a space is written between
    // quotes, and the Windows search for a program strips them.
    const quoted = try std.fmt.allocPrint(alloc, "\"{s}\"", .{p1});
    defer alloc.free(quoted);
    const found = (try findBinary(alloc, "bmcp-datetime", .{ .path = quoted, .windows = true })) orelse return error.TestUnexpectedResult;
    defer alloc.free(found);
    const want = try std.fs.path.join(alloc, &.{ p1, "bmcp-datetime.exe" });
    defer alloc.free(want);
    try std.testing.expectEqualStrings(want, found);

    // An entry with spaces around it names the same directory.
    const spaced = try std.fmt.allocPrint(alloc, " {s} ", .{p2});
    defer alloc.free(spaced);
    const found_spaced = (try findBinary(alloc, "bmcp-datetime", .{ .path = spaced, .windows = true })) orelse return error.TestUnexpectedResult;
    defer alloc.free(found_spaced);
    const want_spaced = try std.fs.path.join(alloc, &.{ p2, "bmcp-datetime.exe" });
    defer alloc.free(want_spaced);
    try std.testing.expectEqualStrings(want_spaced, found_spaced);

    // Without the Windows rule the quotes are part of the directory name,
    // so the entry names nothing.
    try std.testing.expect((try findBinary(alloc, "bmcp-datetime", .{ .path = quoted, .windows = false })) == null);
}

test "BMCP command basename: the profile's own command is compared without .exe" {
    try std.testing.expectEqualStrings("bmcp-datetime", commandBasename("/opt/bmcp/bin/bmcp-datetime", false));
    try std.testing.expectEqualStrings("bmcp-datetime", commandBasename("C:\\bmcp\\bmcp-datetime.exe", true));
    // Without the Windows rule, `.exe` is part of the name.
    try std.testing.expectEqualStrings("bmcp-datetime.exe", commandBasename("/opt/bmcp/bin/bmcp-datetime.exe", false));
}

test "BMCP plan: loaded rows, explicit -e paths, precedence, no-extensions and notices" {
    const alloc = std.testing.allocator;
    const profile_startup = @import("profile_startup.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    try iog.makePath(tmp.dir, "agent/extensions");
    try tmp.dir.writeFile(iog.get(), .{
        .sub_path = "agent/extensions/datetime.ts",
        .data = "// the owner's file, any bytes\n",
    });
    try iog.makePath(tmp.dir, "bmcp");
    // The binaries are the ones this host runs them as.
    const datetime_exe = try executableName(alloc, "bmcp-datetime", builtin.os.tag == .windows);
    defer alloc.free(datetime_exe);
    const github_exe = try executableName(alloc, "bmcp-github", builtin.os.tag == .windows);
    defer alloc.free(github_exe);
    const datetime_sub = try std.fmt.allocPrint(alloc, "bmcp/{s}", .{datetime_exe});
    defer alloc.free(datetime_sub);
    const github_sub = try std.fmt.allocPrint(alloc, "bmcp/{s}", .{github_exe});
    defer alloc.free(github_sub);
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = datetime_sub, .data = "" });
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = github_sub, .data = "" });
    try iog.makePath(tmp.dir, "empty-bmcp");
    const agent = try std.fs.path.join(alloc, &.{ root, "agent" });
    defer alloc.free(agent);
    const home = try std.fs.path.join(alloc, &.{ root, "home" });
    defer alloc.free(home);
    const bmcp_dir = try std.fs.path.join(alloc, &.{ root, "bmcp" });
    defer alloc.free(bmcp_dir);
    const empty_dir = try std.fs.path.join(alloc, &.{ root, "empty-bmcp" });
    defer alloc.free(empty_dir);

    var profile = try profile_startup.load(alloc, tmp.dir, agent, home);
    defer profile.deinit();
    const fs = plugin_enable.SysFs.fs();

    {
        // `datetime.ts` is loaded by the profile's own extensions directory.
        var route = try plan(alloc, &profile, fs, .{ .env = .{ .bmcp_dir = bmcp_dir } });
        defer route.deinit();
        try std.testing.expectEqual(@as(usize, 1), route.servers.len);
        try std.testing.expectEqualStrings("datetime", route.servers[0].name);
        try std.testing.expect(std.mem.endsWith(u8, route.servers[0].command, datetime_exe));
        try std.testing.expectEqual(config.Exposure.direct, route.servers[0].exposure);
        try std.testing.expectEqual(@as(usize, 0), route.servers[0].tool_patterns.len);
        // BMCP-TRUST: the server stands in for the extension's own code, so
        // its tools need no approval (`manager.callTool`).
        try std.testing.expect(route.servers[0].preapproved);
        try std.testing.expectEqual(@as(usize, 0), route.notices.len);
    }
    {
        // `-e gh.ts` loads a row the profile does not discover.
        var route = try plan(alloc, &profile, fs, .{
            .explicit_extensions = &.{"/somewhere/gh.ts"},
            .env = .{ .bmcp_dir = bmcp_dir },
        });
        defer route.deinit();
        try std.testing.expectEqual(@as(usize, 2), route.servers.len);
        try std.testing.expectEqualStrings("datetime", route.servers[0].name);
        try std.testing.expectEqualStrings("github", route.servers[1].name);
    }
    {
        // `--no-extensions` loads no extension, so it plans no server.
        var route = try plan(alloc, &profile, fs, .{
            .flags = .{ .no_extensions = true },
            .explicit_extensions = &.{"/somewhere/gh.ts"},
            .env = .{ .bmcp_dir = bmcp_dir },
        });
        defer route.deinit();
        try std.testing.expectEqual(@as(usize, 0), route.servers.len);
        try std.testing.expectEqual(@as(usize, 0), route.notices.len);
    }
    {
        // The profile's own `mcp.json` server of the same name wins.
        var route = try plan(alloc, &profile, fs, .{
            .configured = &.{.{ .name = "datetime", .command = "somewhere-else" }},
            .env = .{ .bmcp_dir = bmcp_dir },
        });
        defer route.deinit();
        try std.testing.expectEqual(@as(usize, 0), route.servers.len);
        try std.testing.expectEqual(@as(usize, 0), route.notices.len);
    }
    {
        // The same command basename under another server name wins too.
        var route = try plan(alloc, &profile, fs, .{
            .configured = &.{.{ .name = "clock", .command = "/opt/bmcp/bmcp-datetime" }},
            .env = .{ .bmcp_dir = bmcp_dir },
        });
        defer route.deinit();
        try std.testing.expectEqual(@as(usize, 0), route.servers.len);
    }
    {
        // A missing binary is one notice, not a failed run.
        var route = try plan(alloc, &profile, fs, .{ .env = .{ .bmcp_dir = empty_dir } });
        defer route.deinit();
        try std.testing.expectEqual(@as(usize, 0), route.servers.len);
        try std.testing.expectEqual(@as(usize, 1), route.notices.len);
        try std.testing.expectEqualStrings(
            "datetime.ts: bmcp-datetime not found; its tools are unavailable",
            route.notices[0],
        );
    }
}

test "BMCP plan: web_search.ts and directory extensions route to bmcp binaries without duplicates" {
    const alloc = std.testing.allocator;
    const profile_startup = @import("profile_startup.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    try iog.makePath(tmp.dir, "agent/extensions/currency");
    try iog.makePath(tmp.dir, "agent/extensions/weather");
    try iog.makePath(tmp.dir, "agent/extensions/datetime");
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "agent/extensions/datetime.ts", .data = "// file\n" });
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "agent/extensions/datetime/index.ts", .data = "// dir\n" });
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "agent/extensions/web_search.ts", .data = "// web_search\n" });
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "agent/extensions/currency/index.ts", .data = "// currency\n" });
    // `weather/` has no entry point, so it must not trigger a bmcp route.
    try iog.makePath(tmp.dir, "bmcp");
    for ([_][]const u8{ "bmcp-datetime", "bmcp-web-search", "bmcp-currency", "bmcp-weather" }) |bin| {
        const exe = try executableName(alloc, bin, builtin.os.tag == .windows);
        defer alloc.free(exe);
        try touchIn(&tmp, "bmcp", exe);
    }
    const agent = try std.fs.path.join(alloc, &.{ root, "agent" });
    defer alloc.free(agent);
    const home = try std.fs.path.join(alloc, &.{ root, "home" });
    defer alloc.free(home);
    const bmcp_dir = try std.fs.path.join(alloc, &.{ root, "bmcp" });
    defer alloc.free(bmcp_dir);

    var profile = try profile_startup.load(alloc, tmp.dir, agent, home);
    defer profile.deinit();
    var route = try plan(alloc, &profile, plugin_enable.SysFs.fs(), .{ .env = .{ .bmcp_dir = bmcp_dir } });
    defer route.deinit();
    try std.testing.expectEqual(@as(usize, 3), route.servers.len);
    try std.testing.expectEqualStrings("datetime", route.servers[0].name);
    try std.testing.expectEqualStrings("web_search", route.servers[1].name);
    try std.testing.expectEqualStrings("currency", route.servers[2].name);
    try std.testing.expectEqual(@as(usize, 0), route.notices.len);
}
