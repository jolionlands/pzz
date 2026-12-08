//! `pz mcp`: Pi 1.4.0's five MCP commands, and pz's approval commands.
//!
//! Usage:
//!
//! ```text
//! pz mcp add <server> [options] (--url <url> | -- <command> [args...])
//! pz mcp remove <server> [-l]
//! pz mcp list [-e <path>]... [--json]
//! pz mcp login <server> [--timeout <seconds>]
//! pz mcp logout <server>
//! pz mcp approve <server> <tool> [-e <path>]...
//! pz mcp import-approvals <file> [-e <path>]...
//! ```
//!
//! ## The five Pi commands (P-47)
//!
//! `add`, `remove`, `list`, `login` and `logout` are Pi's
//! `extensions/mcp/cli.js`, in Pi's shape:
//!
//! * `add` and `remove` edit an `mcp.json` in the `mcpServers` shape every
//!   MCP client uses (`{"mcpServers": {"<name>": {...}}}`), with everything
//!   else in the file kept, two-space indentation and a trailing newline.
//!   `-l`/`--local` selects the project file (`<cwd>/.pi/mcp.json`) instead
//!   of the global one.
//! * `list` reports each server as Pi does, `--json` included.
//! * `login` runs the OAuth flow of `core/mcp/oauth.zig` — the browser
//!   authorization code flow with PKCE and a loopback callback — and stores
//!   the tokens in the profile's `mcp-auth.json` (`core/mcp/auth_store.zig`).
//! * `logout` deletes them.
//!
//! ## Which directory
//!
//! Pi's agent directory is `~/.pi/agent`. In pz it is the directory
//! `--pi-profile <dir>` names, and the five commands above refuse to run
//! without one: pz never resolves the real `~/.pi`, and the global `mcp.json`
//! and the token file are written there. The project file is
//! `<cwd>/.pi/mcp.json`, read only when the profile's `trust.json` trusts the
//! project, the way Pi gates project configuration.
//!
//! The token file is `<agent-dir>/mcp-auth.json`, owner-only (0600), and no
//! command ever prints, logs or records a token.
//!
//! ## What pz does not do, and says so
//!
//! * `list` does not start the servers. It reports what the configuration and
//!   the token file decide — `disabled`, `needs-auth` or `configured` — where
//!   Pi prints `connected, N tools` for a server it reached. So `list` exits
//!   0 where Pi exits 1 on a failed connection.
//! * `login` does not connect to the server first. Pi's CLI answers "already
//!   signed in" from a live connection and prints its tool count; pz answers
//!   it from a stored token that is not about to expire, and prints no tool
//!   count.
//! * A `disabled` server is listed by Pi and skipped by pz, whose loader
//!   leaves disabled servers out of the run (P-44 owns the exposure model).
//!
//! ## pz's own commands
//!
//! `-e` names the same server definitions the run does: a configuration
//! file, or a directory of them. In native mode `approve` and
//! `import-approvals` are pz's own tool-approval commands and keep their
//! behaviour untouched.
//!
//! With `--pi-profile <dir>` the two commands resolve servers exactly as
//! `pz mcp list` does: the profile's `<agent-dir>/mcp.json` and, when the
//! profile trusts the project, the project's `.pi/mcp.json` -- the documents
//! `add` writes and `list` reads. `-e` does not apply there, as it does not
//! apply to `list`, because the profile decides the servers a run starts.
//!
//! `approve` records the tool in `<home>/.pz/mcp-trust.json`. A tool that is
//! not in that file does not run: the MCP layer refuses it before the
//! server is asked anything. The record is bound to the server name and the
//! SHA-256 of its identity string, which is its command for a stdio server
//! and its URL for an HTTP server. A server whose identity changes has to be
//! approved again. The record is the one a Pi-profile run checks
//! (`core/mcp/manager.zig`, `isApproved`): after `approve` the run treats
//! the tool as approved without a prompt.

const std = @import("std");
const builtin = @import("builtin");
const core = @import("../core.zig");
const iog = @import("iog");

const config = core.mcp.config;
const loader = core.mcp.loader;
const trust = core.mcp.trust;
const auth_store = core.mcp.auth_store;
const mcp_oauth = core.mcp.oauth;

pub const usage_text =
    \\usage:
    \\  pz mcp add <server> [options] (--url <url> | -- <command> [args...])
    \\  pz mcp remove <server> [-l]
    \\  pz mcp list [-e <path>]... [--json]
    \\  pz mcp login <server> [--timeout <seconds>]
    \\  pz mcp logout <server>
    \\  pz mcp approve <server> <tool> [-e <path>]...
    \\  pz mcp import-approvals <file> [-e <path>]...
    \\
    \\add, remove, list, login and logout are pi's commands and work on the
    \\agent directory --pi-profile names: <agent-dir>/mcp.json, the project's
    \\.pi/mcp.json, and <agent-dir>/mcp-auth.json. approve and
    \\import-approvals are pz's own tool-approval commands; with --pi-profile
    \\they read the same servers list reports.
    \\
    \\options for add and remove:
    \\  -l, --local             use .pi/mcp.json in the current project instead
    \\                          of the global file
    \\
    \\options for add:
    \\  --url <url>             streamable HTTP server URL (instead of a command)
    \\  --env <KEY=VALUE>       environment variable for a stdio server (repeatable)
    \\  --cwd <dir>             working directory for a stdio server
    \\  --header <KEY=VALUE>    HTTP header (repeatable)
    \\  --bearer-token-env-var <NAME>
    \\                          send "Authorization: Bearer ${NAME}"
    \\  --oauth-client-id <id>  pre-registered OAuth client id
    \\  --oauth-client-secret <secret>
    \\                          OAuth client secret (may be ${NAME})
    \\  --oauth-callback-port <port>
    \\                          fixed OAuth callback port
    \\  --oauth-client-name <name>
    \\                          client name sent when registering
    \\  --exposure <mode>       codemode (default), deferred, direct, or hidden
    \\  --description <text>    what the server offers, shown in the system prompt
    \\
    \\other options:
    \\  --json                  print the list as JSON
    \\  --timeout <seconds>     time limit for the whole sign-in (default: 300)
    \\
;

pub const Error = error{
    /// The action word is not one this command knows.
    UnknownAction,
    /// `approve` needs a server name and a tool name.
    MissingArguments,
    /// An argument is not one this command knows.
    UnknownArgument,
    /// `-e` was given without a path.
    MissingExtensionPath,
    /// No configuration names that server.
    UnknownServer,
    /// There is no home directory, so the approval cannot be stored.
    NoHome,
    /// The report could not be built.
    WriteFailed,
    /// The foreign approval store is not there.
    ForeignStoreNotFound,
    /// The foreign approval store cannot be read.
    ForeignStoreUnreadable,
    /// A Pi command needs `--pi-profile <dir>`: it reads or writes the agent
    /// directory, and pz never resolves the real `~/.pi`.
    ProfileRequired,
    /// There is no working directory, so the project `.pi/mcp.json` has no
    /// location.
    NoCwd,
    /// The arguments of a Pi command are not one Pi accepts. `lastErrorText`
    /// carries Pi's wording.
    Usage,
    /// The server definition the arguments build is not one Pi accepts.
    /// `lastErrorText` carries Pi's wording.
    InvalidServer,
    /// An `mcp.json` could not be read or written. `lastErrorText` names the
    /// file and the problem.
    ConfigFile,
    /// The sign-in failed. `lastErrorText` carries the reason, never a token.
    SignInFailed,
    /// Two servers in one document share a name.
    DuplicateServerName,
} || loader.Error;

/// What the command needs to know about the run it was called from.
///
/// The Pi commands write and read the agent directory, so `agent_dir` is the
/// one field they cannot do without; it is `--pi-profile <dir>` and is never
/// defaulted, because defaulting it would resolve the real `~/.pi`.
pub const Options = struct {
    /// Bind an in-process UI action to the endpoint of its selected live slot.
    expected_endpoint_hash: ?[]const u8 = null,
    /// The home directory pz's own approval store lives under.
    home: ?[]const u8 = null,
    /// Pi's agent directory: `--pi-profile <dir>`.
    agent_dir: ?[]const u8 = null,
    /// The project directory the project `.pi/mcp.json` is under.
    cwd: ?[]const u8 = null,
    /// The `-e` paths that were parsed before the subcommand word.
    extensions: []const []const u8 = &.{},
    /// Called with the authorization URL before the callback is awaited. The
    /// CLI passes `openInBrowser`; a test passes the browser itself.
    show_url: ?*const fn (ctx: ?*anyopaque, url: []const u8) anyerror!void = null,
    /// Passed to `show_url` untouched.
    ctx: ?*anyopaque = null,
    /// The sign-in budget before `--timeout` is applied. A test shortens it.
    default_login_timeout_ms: i64 = mcp_oauth.default_timeout_ms,
};

/// Runs the command. `argv` is the subcommand's own arguments, which may
/// carry `-e` paths. The returned text belongs to the caller.
///
/// The command owns its argv grammar, the way `pz auth` does: the global
/// parser stops at the subcommand word, so `pz mcp list -e <path>` has to be
/// read here.
pub fn run(alloc: std.mem.Allocator, options: Options, argv: []const []const u8) Error![]u8 {
    error_len = 0;
    if (argv.len == 0) return alloc.dupe(u8, usage_text);

    const action = argv[0];
    if (std.mem.eql(u8, action, "help") or std.mem.eql(u8, action, "--help") or std.mem.eql(u8, action, "-h"))
        return alloc.dupe(u8, usage_text);

    // Pi's four commands own their argv grammar: `add` has `--url`,
    // `--header` and the server's own command line, which the pz-style
    // `-e`/`--extension` reader below must not see.
    if (std.mem.eql(u8, action, "add")) return add(alloc, options, argv[1..]);
    if (std.mem.eql(u8, action, "remove")) return remove(alloc, options, argv[1..]);
    if (std.mem.eql(u8, action, "login")) return login(alloc, options, argv[1..]);
    if (std.mem.eql(u8, action, "logout")) return logout(alloc, options, argv[1..]);

    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const aa = arena.allocator();

    var positionals = std.ArrayList([]const u8).empty;
    var paths = std.ArrayList([]const u8).empty;
    var json = false;
    for (options.extensions) |e| try paths.append(aa, e);

    var i: usize = 1; // argv[0] is the action
    while (i < argv.len) : (i += 1) {
        const tok = argv[i];
        if (std.mem.eql(u8, tok, "-e") or std.mem.eql(u8, tok, "--extension")) {
            i += 1;
            if (i >= argv.len) return error.MissingExtensionPath;
            try paths.append(aa, argv[i]);
        } else if (std.mem.startsWith(u8, tok, "--extension=")) {
            try paths.append(aa, tok["--extension=".len..]);
        } else if (std.mem.startsWith(u8, tok, "-e=")) {
            try paths.append(aa, tok["-e=".len..]);
        } else if (std.mem.eql(u8, tok, "--json")) {
            json = true;
        } else if (tok.len > 1 and tok[0] == '-') {
            return error.UnknownArgument;
        } else {
            try positionals.append(aa, tok);
        }
    }

    if (std.mem.eql(u8, action, "list")) {
        if (options.agent_dir != null) return listPi(alloc, options, json);
        if (json) return error.UnknownArgument;
        if (positionals.items.len != 0) return error.UnknownArgument;
        return list(alloc, options.home, paths.items);
    }
    if (std.mem.eql(u8, action, "approve")) {
        if (positionals.items.len != 2) return error.MissingArguments;
        // A Pi profile decides its own servers, exactly as `list` does; a
        // native command keeps pz's own locations and its `-e` reader.
        if (options.agent_dir != null)
            return approvePi(alloc, options, positionals.items[0], positionals.items[1]);
        return approve(alloc, options.home, paths.items, positionals.items[0], positionals.items[1]);
    }
    if (std.mem.eql(u8, action, "import-approvals")) {
        if (positionals.items.len != 1) return error.MissingArguments;
        if (options.agent_dir != null) return importApprovalsPi(alloc, options, positionals.items[0]);
        return importApprovals(alloc, options.home, paths.items, positionals.items[0]);
    }
    return alloc.dupe(u8, usage_text);
}

// ── The message an error stands for ─────────────────────────────────────

var error_buf: [1024]u8 = undefined;
var error_len: usize = 0;

/// The message the last failure stands for, in Pi's words, or an empty slice
/// when the failure has no text of its own. It never holds a token.
pub fn lastErrorText() []const u8 {
    return error_buf[0..error_len];
}

fn setError(comptime fmt: []const u8, args: anytype) void {
    const text = std.fmt.bufPrint(&error_buf, fmt, args) catch blk: {
        error_len = error_buf.len;
        break :blk error_buf[0..];
    };
    error_len = text.len;
}

// ── pz's own commands ───────────────────────────────────────────────────

fn list(alloc: std.mem.Allocator, home: ?[]const u8, extensions: []const []const u8) Error![]u8 {
    var servers = try collect(alloc, home, extensions);
    defer servers.deinit();

    if (servers.servers.len == 0) return alloc.dupe(u8, "no MCP server configured\n");
    var aw: std.Io.Writer.Allocating = .init(alloc);
    defer aw.deinit();
    for (servers.servers) |srv| {
        // A server is named by the command it runs, or by the URL it is
        // reached at.
        const target = srv.url orelse srv.command;
        try aw.writer.print("{s}\t{s}\n", .{ srv.name, target });
    }
    return aw.toOwnedSlice();
}

/// `approve` in native mode: the names come from the `-e` paths, or from
/// pz's own locations when no path was named.
fn approve(
    alloc: std.mem.Allocator,
    home: ?[]const u8,
    extensions: []const []const u8,
    server_name: []const u8,
    tool_name: []const u8,
) Error![]u8 {
    const h = home orelse return error.NoHome;
    var servers = try collect(alloc, home, extensions);
    defer servers.deinit();

    var found: ?config.ServerConfig = null;
    for (servers.servers) |srv| {
        if (!std.mem.eql(u8, srv.name, server_name)) continue;
        found = srv;
        break;
    }
    const srv = found orelse return error.UnknownServer;
    return recordApproval(alloc, h, srv, server_name, tool_name);
}

/// `approve` in Pi-profile mode: the names come from the same documents
/// `pz mcp list` reports -- the profile's `mcp.json` and, when the project
/// is trusted, the project's `.pi/mcp.json` -- so a server `add` wrote and
/// `list` shows can be approved.
///
/// The `-e` paths do not apply here, exactly as they do not apply to `list`:
/// `--pi-profile` names the agent directory that decides the servers, and
/// mixing the two would approve a server the run does not start.
fn approvePi(
    alloc: std.mem.Allocator,
    options: Options,
    server_name: []const u8,
    tool_name: []const u8,
) Error![]u8 {
    const h = options.home orelse return error.NoHome;
    var servers = try loadPiServers(alloc, options);
    defer servers.deinit(alloc);
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const srv = try findPiServer(arena.allocator(), servers, server_name);
    return recordApproval(alloc, h, srv, server_name, tool_name);
}

/// The record `core/mcp/manager.zig` reads for that server: `config.trustRecord`
/// of the definition the run would start, in `<home>/.pz/mcp-trust.json`.
fn recordApproval(
    alloc: std.mem.Allocator,
    home: []const u8,
    srv: config.ServerConfig,
    server_name: []const u8,
    tool_name: []const u8,
) Error![]u8 {
    const trust_path = try std.fs.path.join(alloc, &.{ home, trust.trust_rel_path });
    defer alloc.free(trust_path);
    var store = trust.Store.load(alloc, trust_path);
    defer store.deinit();
    store.approve(config.trustRecord(srv), tool_name) catch |err| switch (err) {
        error.EmptyToolName => return error.MissingArguments,
        error.OutOfMemory => return error.OutOfMemory,
    };
    store.save() catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.ReadFailed,
    };
    return std.fmt.allocPrint(alloc, "approved {s} {s}\n", .{ server_name, tool_name });
}

/// Import the MCP decisions of a foreign approval store, in native mode.
///
/// The foreign store is the wild one: its rules name an MCP tool as
/// `mcp:<server>/<tool>`. pz does not use that format, so the file is read
/// only to pick up the decisions the operator already made, and every
/// imported decision is re-bound to the identity the server has now: a
/// server whose command or endpoint changes loses the imported approval,
/// exactly as it loses a pz-made one.
///
/// A rule that names a server pz does not know is counted and dropped, and
/// a rule that is not an importable MCP rule is counted and skipped. The
/// store is written back when the import is done.
fn importApprovals(
    alloc: std.mem.Allocator,
    home: ?[]const u8,
    extensions: []const []const u8,
    path: []const u8,
) Error![]u8 {
    const h = home orelse return error.NoHome;
    var servers = try collect(alloc, home, extensions);
    defer servers.deinit();
    return importIntoStore(alloc, h, path, servers.servers);
}

/// `import-approvals` in Pi-profile mode: a rule is bound to a server the
/// profile names, the same servers `pz mcp list` reports.
fn importApprovalsPi(
    alloc: std.mem.Allocator,
    options: Options,
    path: []const u8,
) Error![]u8 {
    const h = options.home orelse return error.NoHome;
    var servers = try loadPiServers(alloc, options);
    defer servers.deinit(alloc);
    return importIntoStore(alloc, h, path, servers.discovery.servers);
}

/// Binds the importable rules of the foreign store at `path` to `servers`
/// and writes `<home>/.pz/mcp-trust.json`.
fn importIntoStore(
    alloc: std.mem.Allocator,
    home: []const u8,
    path: []const u8,
    servers: []const config.ServerConfig,
) Error![]u8 {
    // The importer reads an absolute path, so the path the operator gave is
    // resolved against the working directory first.
    const abs = try std.fs.path.resolveAlloc(alloc, &.{path});
    defer alloc.free(abs);

    const trust_path = try std.fs.path.join(alloc, &.{ home, trust.trust_rel_path });
    defer alloc.free(trust_path);
    var store = trust.Store.load(alloc, trust_path);
    defer store.deinit();
    const result = store.importForeignRules(alloc, abs, servers) catch |err| switch (err) {
        error.ForeignStoreNotFound => return error.ForeignStoreNotFound,
        error.ForeignStoreUnreadable => return error.ForeignStoreUnreadable,
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.ForeignStoreUnreadable,
    };
    store.save() catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.ReadFailed,
    };
    return std.fmt.allocPrint(
        alloc,
        "imported {d} rules, skipped {d}, unknown servers {d}\n",
        .{ result.imported, result.skipped, result.unknown },
    );
}

/// The server the profile commands know by that name, or `UnknownServer`
/// with a message naming the files that were read.
fn findPiServer(ar: std.mem.Allocator, servers: PiServers, name: []const u8) Error!config.ServerConfig {
    if (servers.find(name)) |srv| return srv;
    const global = try globalConfigPath(ar, servers.agent_dir);
    if (untrustedNote(ar, servers)) |note| {
        setError("no MCP server named \"{s}\" in {s} or {s}. {s}", .{ name, global, servers.project_path, note });
    } else {
        setError("no MCP server named \"{s}\" in {s} or {s}.", .{ name, global, servers.project_path });
    }
    return error.UnknownServer;
}

/// The servers named by the `-e` paths, or the ones pz finds on its own when
/// no path was named.
const Collected = struct {
    alloc: std.mem.Allocator,
    loaded: []loader.Loaded,
    servers: []config.ServerConfig,
    /// The servers pz found on its own. It owns the documents they borrow.
    found: ?loader.Discovery = null,

    fn deinit(self: *Collected) void {
        if (self.found) |*f| f.deinit();
        self.found = null;
        for (self.loaded) |*l| l.deinit();
        if (self.loaded.len != 0) self.alloc.free(self.loaded);
        if (self.servers.len != 0) self.alloc.free(self.servers);
        self.loaded = &.{};
        self.servers = &.{};
    }
};

fn collect(alloc: std.mem.Allocator, home: ?[]const u8, extensions: []const []const u8) Error!Collected {
    var loaded: std.ArrayList(loader.Loaded) = .empty;
    errdefer {
        for (loaded.items) |*l| l.deinit();
        loaded.deinit(alloc);
    }
    var servers: std.ArrayList(config.ServerConfig) = .empty;
    errdefer servers.deinit(alloc);

    if (extensions.len == 0) {
        // No path was named: pz looks where pi looks, the user's locations
        // and the project's ones.
        const cwd = iog.cwdAlloc(alloc) catch null;
        defer if (cwd) |c| alloc.free(c);
        const found = try loader.discover(alloc, home, cwd);
        try servers.appendSlice(alloc, found.servers);
        return .{
            .alloc = alloc,
            .loaded = &.{},
            .servers = try servers.toOwnedSlice(alloc),
            .found = found,
        };
    }

    for (extensions) |p| {
        const l = loader.loadPath(alloc, p) catch |err| {
            std.log.warn("mcp: cannot load {s}: {s}", .{ p, @errorName(err) });
            continue;
        };
        try loaded.append(alloc, l);
        try servers.appendSlice(alloc, l.servers);
    }
    return .{
        .alloc = alloc,
        .loaded = try loaded.toOwnedSlice(alloc),
        .servers = try servers.toOwnedSlice(alloc),
    };
}

// ── The Pi commands: where the files are ────────────────────────────────

fn requireAgentDir(options: Options) Error![]const u8 {
    return options.agent_dir orelse {
        setError("this command works on pi's agent directory; name it with --pi-profile <dir>", .{});
        return error.ProfileRequired;
    };
}

fn requireCwd(alloc: std.mem.Allocator, options: Options) Error![]const u8 {
    if (options.cwd) |cwd| return cwd;
    // The bytes are handed out as a plain slice, so the sentinel-terminated
    // buffer `cwdAlloc` returns is copied rather than freed later as a slice
    // of another length.
    const raw = iog.cwdAlloc(alloc) catch {
        setError("there is no working directory to name .pi/mcp.json in", .{});
        return error.NoCwd;
    };
    defer alloc.free(raw);
    return try alloc.dupe(u8, raw);
}

/// The global `mcp.json`: Pi's `<agent-dir>/mcp.json`.
fn globalConfigPath(alloc: std.mem.Allocator, agent_dir: []const u8) std.mem.Allocator.Error![]u8 {
    return std.fs.path.join(alloc, &.{ agent_dir, "mcp.json" });
}

/// The project `mcp.json`: Pi's `<cwd>/.pi/mcp.json`.
fn projectConfigPath(alloc: std.mem.Allocator, cwd: []const u8) std.mem.Allocator.Error![]u8 {
    return std.fs.path.join(alloc, &.{ cwd, ".pi", "mcp.json" });
}

/// The token file: Pi's `<agent-dir>/mcp-auth.json`.
fn authPath(alloc: std.mem.Allocator, agent_dir: []const u8) std.mem.Allocator.Error![]u8 {
    return auth_store.pathAlloc(alloc, agent_dir);
}

// ── Project trust ───────────────────────────────────────────────────────

/// Whether the profile trusts the project, Pi's
/// `ProjectTrustStore.get(cwd) == true`.
///
/// The store is `<agent-dir>/trust.json`, one entry per canonical directory,
/// and the nearest entry from `cwd` upwards decides — so a trusted parent
/// folder covers the projects under it. A missing store, an unreadable one
/// and an entry that says `false` all mean "not trusted", which is what
/// makes the project `mcp.json` unread.
pub fn projectTrusted(alloc: std.mem.Allocator, agent_dir: []const u8, cwd: []const u8) bool {
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const ar = arena.allocator();

    const trust_path = std.fs.path.join(ar, &.{ agent_dir, "trust.json" }) catch return false;
    const file = iog.openFileAbsolute(trust_path, .{}) catch return false;
    defer iog.close(file);
    const raw = iog.readFileAllocHandle(ar, file, 1024 * 1024) catch return false;
    const body = if (std.mem.startsWith(u8, raw, "\xef\xbb\xbf")) raw[3..] else raw;
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, ar, body, .{}) catch return false;
    if (parsed != .object) return false;

    var current: []const u8 = resolveTrustPath(ar, cwd) catch return false;
    while (true) {
        if (parsed.object.get(current)) |decision| {
            if (decision == .bool) return decision.bool;
            // A `null` entry means "ask", which is not trust.
            if (decision == .null) return false;
        }
        const parent = std.fs.path.dirname(current) orelse return false;
        if (std.mem.eql(u8, parent, current)) return false;
        current = parent;
    }
}

/// The cwd as Pi's trust store spells it.
///
/// Pi keys its trust store by `path.resolve(cwd)`, and Node keeps the drive
/// letter in the case it was given: a cwd of `c:\work` is keyed `c:\work`.
/// `std.fs.path.resolve` asks the OS instead, and the OS answers with the
/// drive letter in upper case, so the lookup would ask for `C:\work` and miss
/// the entry Pi wrote for `c:\work` -- a trusted project that pz then treats
/// as untrusted. The drive letter of the cwd is put back, so the store is
/// read with the same spelling Pi wrote it with.
///
/// Everything else agrees already: the separators become `\`, a trailing
/// separator is dropped and `..` is resolved, on both sides.
fn resolveTrustPath(ar: std.mem.Allocator, cwd: []const u8) ![]u8 {
    const resolved = try std.fs.path.resolve(ar, &.{cwd});
    if (builtin.os.tag != .windows) return resolved;
    // The drive letter of the cwd, in the case the cwd spells it.
    if (cwd.len < 2 or cwd[1] != ':' or !std.ascii.isAlphabetic(cwd[0])) return resolved;
    // A path the OS answered with another shape (a UNC path) has no drive
    // letter to restore.
    if (resolved.len < 2 or resolved[1] != ':') return resolved;
    const out = try ar.dupe(u8, resolved);
    out[0] = cwd[0];
    return out;
}

// ── The Pi commands: the server definitions ─────────────────────────────

/// The servers the Pi commands work on: the agent directory's `mcp.json`
/// and, when the project is trusted, the project's.
const PiServers = struct {
    discovery: loader.Discovery,
    agent_dir: []const u8,
    project_trusted: bool,
    project_path: []const u8,

    fn deinit(self: *PiServers, alloc: std.mem.Allocator) void {
        self.discovery.deinit();
        alloc.free(self.project_path);
        self.* = undefined;
    }

    fn find(self: PiServers, name: []const u8) ?config.ServerConfig {
        for (self.discovery.servers) |srv| {
            if (std.mem.eql(u8, srv.name, name)) return srv;
        }
        return null;
    }

    /// The file a server was defined in: Pi's `source`.
    fn sourceOf(self: PiServers, alloc: std.mem.Allocator, srv: config.ServerConfig) std.mem.Allocator.Error![]u8 {
        if (srv.project_scoped) return alloc.dupe(u8, self.project_path);
        return globalConfigPath(alloc, self.agent_dir);
    }

    fn scopeOf(_: PiServers, srv: config.ServerConfig) []const u8 {
        return if (srv.project_scoped) "project" else "global";
    }
};

fn loadPiServers(alloc: std.mem.Allocator, options: Options) Error!PiServers {
    return loadPiServersWithPaths(alloc, options, &.{});
}

fn loadPiServersWithPaths(alloc: std.mem.Allocator, options: Options, paths: []const []const u8) Error!PiServers {
    const agent_dir = try requireAgentDir(options);
    const cwd = try requireCwd(alloc, options);
    defer if (options.cwd == null) alloc.free(cwd);
    const trusted = projectTrusted(alloc, agent_dir, cwd);
    const project_path = try projectConfigPath(alloc, cwd);
    errdefer alloc.free(project_path);
    const discovery = try loader.discoverProfileWithPaths(alloc, agent_dir, cwd, trusted, paths);
    return .{
        .discovery = discovery,
        .agent_dir = agent_dir,
        .project_trusted = trusted,
        .project_path = project_path,
    };
}

fn untrustedNote(alloc: std.mem.Allocator, servers: PiServers) ?[]u8 {
    if (servers.project_trusted) return null;
    iog.accessAbsolute(servers.project_path, .{}) catch return null;
    return std.fmt.allocPrint(
        alloc,
        "{s} is ignored because the project is not trusted. Start pz in the project to trust it.",
        .{servers.project_path},
    ) catch null;
}

/// Only a single definition from an editable profile mcp.json is removable
/// through the picker. Overlays and extension files require an explicit edit.
pub fn removeLocal(alloc: std.mem.Allocator, options: Options, name: []const u8) !bool {
    if (options.extensions.len != 0) return error.ExternalDefinition;
    var found = try loadPiServers(alloc, options);
    defer found.deinit(alloc);
    var matches: usize = 0;
    for (found.discovery.loaded) |loaded| for (loaded.servers) |s| {
        if (std.mem.eql(u8, s.name, name)) matches += 1;
    };
    if (matches > 1) return error.AmbiguousSource;
    if (matches == 0) return error.UnknownServer;
    const global_path = try globalConfigPath(alloc, found.agent_dir);
    defer alloc.free(global_path);
    for ([_][]const u8{global_path, found.project_path}, 0..) |path, i| {
        if (i == 1 and !found.project_trusted) break;
        var doc = loader.loadPath(alloc, path) catch |err| switch (err) {
            error.NotFound => continue,
            else => return err,
        };
        defer doc.deinit();
        for (doc.servers) |s| if (!s.override and std.mem.eql(u8, s.name, name)) return i == 1;
    }
    return error.ExternalDefinition;
}

/// Whether a server may use OAuth: an HTTP server without an
/// `Authorization` header and without a `/login` provider credential. Pi's
/// `oauthUrl` rule.
pub fn oauthEligible(srv: config.ServerConfig) bool {
    if (srv.url == null) return false;
    if (srv.auth != null) return false;
    if (srv.token_file != null or srv.token_env != null) return false;
    for (srv.headers) |header| {
        if (std.ascii.eqlIgnoreCase(header.name, "authorization")) return false;
    }
    return true;
}

/// The transport as Pi's `describeTransport` prints it: the URL, or the
/// command line.
fn describeTransport(alloc: std.mem.Allocator, srv: config.ServerConfig) std.mem.Allocator.Error![]u8 {
    if (srv.url) |url| return alloc.dupe(u8, url);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    try out.appendSlice(alloc, srv.command);
    for (srv.args) |arg| {
        try out.append(alloc, ' ');
        try out.appendSlice(alloc, arg);
    }
    return out.toOwnedSlice(alloc);
}

// ── add ─────────────────────────────────────────────────────────────────

/// The options `pz mcp add` reads, in Pi's order.
const AddArgs = struct {
    name: []const u8,
    positionals: []const []const u8,
    local: bool = false,
    url: ?[]const u8 = null,
    env: [][2][]const u8 = &.{},
    cwd: ?[]const u8 = null,
    headers: [][2][]const u8 = &.{},
    bearer_token_env_var: ?[]const u8 = null,
    oauth_client_id: ?[]const u8 = null,
    oauth_client_secret: ?[]const u8 = null,
    oauth_callback_port: ?u16 = null,
    oauth_client_name: ?[]const u8 = null,
    exposure: ?[]const u8 = null,
    description: ?[]const u8 = null,
};

/// Parse `--name value` options the way Pi's `parseOptions` does: `--` ends
/// the options and the rest is positional, and so does a second positional
/// (the command), so a command's own `--flag` is passed through.
fn parseAdd(ar: std.mem.Allocator, argv: []const []const u8) Error!AddArgs {
    var positionals: std.ArrayList([]const u8) = .empty;
    var env: std.ArrayList([2][]const u8) = .empty;
    var headers: std.ArrayList([2][]const u8) = .empty;
    var out: AddArgs = .{ .name = "", .positionals = &.{} };

    var i: usize = 0;
    while (i < argv.len) : (i += 1) {
        // Pi's `OPTION_ALIASES`: `-l` is `--local`, the way `pi install`
        // spells it.
        const tok = if (std.mem.eql(u8, argv[i], "-l")) "--local" else argv[i];
        if (std.mem.eql(u8, tok, "--") or positionals.items.len >= 2) {
            const rest = if (std.mem.eql(u8, tok, "--")) argv[i + 1 ..] else argv[i..];
            try positionals.appendSlice(ar, rest);
            break;
        }
        if (!std.mem.startsWith(u8, tok, "--")) {
            try positionals.append(ar, tok);
            continue;
        }
        const name = tok[2..];
        const value = struct {
            fn next(args: []const []const u8, index: *usize, option: []const u8) Error![]const u8 {
                index.* += 1;
                if (index.* >= args.len) {
                    setError("{s} needs a value.", .{option});
                    return error.Usage;
                }
                return args[index.*];
            }
        };
        if (std.mem.eql(u8, name, "local")) {
            out.local = true;
            continue;
        }
        if (std.mem.eql(u8, name, "url")) {
            out.url = try value.next(argv, &i, tok);
            continue;
        }
        if (std.mem.eql(u8, name, "env")) {
            try env.append(ar, try parsePair(tok, try value.next(argv, &i, tok)));
            continue;
        }
        if (std.mem.eql(u8, name, "cwd")) {
            out.cwd = try value.next(argv, &i, tok);
            continue;
        }
        if (std.mem.eql(u8, name, "header")) {
            try headers.append(ar, try parsePair(tok, try value.next(argv, &i, tok)));
            continue;
        }
        if (std.mem.eql(u8, name, "bearer-token-env-var")) {
            out.bearer_token_env_var = try value.next(argv, &i, tok);
            continue;
        }
        if (std.mem.eql(u8, name, "oauth-client-id")) {
            out.oauth_client_id = try value.next(argv, &i, tok);
            continue;
        }
        if (std.mem.eql(u8, name, "oauth-client-secret")) {
            out.oauth_client_secret = try value.next(argv, &i, tok);
            continue;
        }
        if (std.mem.eql(u8, name, "oauth-callback-port")) {
            const raw = try value.next(argv, &i, tok);
            out.oauth_callback_port = std.fmt.parseInt(u16, raw, 10) catch {
                setError("--oauth-callback-port expects a port number, got \"{s}\".", .{raw});
                return error.Usage;
            };
            if (out.oauth_callback_port.? == 0) {
                setError("--oauth-callback-port expects a port number, got \"{s}\".", .{raw});
                return error.Usage;
            }
            continue;
        }
        if (std.mem.eql(u8, name, "oauth-client-name")) {
            out.oauth_client_name = try value.next(argv, &i, tok);
            continue;
        }
        if (std.mem.eql(u8, name, "exposure")) {
            out.exposure = try value.next(argv, &i, tok);
            continue;
        }
        if (std.mem.eql(u8, name, "description")) {
            out.description = try value.next(argv, &i, tok);
            continue;
        }
        setError("Unknown option {s}.", .{tok});
        return error.Usage;
    }

    if (positionals.items.len == 0) {
        setError("Usage: pz mcp add <server> [options] (--url <url> | -- <command> [args...])", .{});
        return error.Usage;
    }
    out.name = positionals.items[0];
    out.positionals = positionals.items[1..];
    out.env = env.items;
    out.headers = headers.items;
    return out;
}

fn parsePair(option: []const u8, pair: []const u8) Error![2][]const u8 {
    const separator = std.mem.indexOfScalar(u8, pair, '=') orelse {
        setError("{s} expects KEY=VALUE, got \"{s}\".", .{ option, pair });
        return error.Usage;
    };
    if (separator == 0) {
        setError("{s} expects KEY=VALUE, got \"{s}\".", .{ option, pair });
        return error.Usage;
    }
    return .{ pair[0..separator], pair[separator + 1 ..] };
}

/// Pi's `SERVER_NAME`, `/^[A-Za-z0-9_-]+$/`.
fn validServerName(name: []const u8) bool {
    if (name.len == 0) return false;
    for (name) |c| {
        switch (c) {
            'A'...'Z', 'a'...'z', '0'...'9', '_', '-' => {},
            else => return false,
        }
    }
    return true;
}

/// The exposures Pi accepts, in its order (`MCP_EXPOSURES`).
fn validExposure(value: []const u8) bool {
    for ([_][]const u8{ "codemode", "deferred", "direct", "hidden" }) |known| {
        if (std.mem.eql(u8, value, known)) return true;
    }
    return false;
}

/// One server entry of the `mcpServers` shape, from `add`'s arguments.
fn serverValue(ar: std.mem.Allocator, args: AddArgs) Error!std.json.Value {
    var obj: std.json.ObjectMap = .empty;
    if (args.url) |url| {
        const uri = std.Uri.parse(url) catch {
            setError("server \"{s}\": url must be an http or https URL", .{args.name});
            return error.InvalidServer;
        };
        if (!std.ascii.eqlIgnoreCase(uri.scheme, "http") and !std.ascii.eqlIgnoreCase(uri.scheme, "https")) {
            setError("server \"{s}\": url must be an http or https URL", .{args.name});
            return error.InvalidServer;
        }
        try obj.put(ar, "url", .{ .string = url });
        var headers: std.json.ObjectMap = .empty;
        for (args.headers) |pair| try headers.put(ar, pair[0], .{ .string = pair[1] });
        if (args.bearer_token_env_var) |name| {
            const value = try std.fmt.allocPrint(ar, "Bearer ${{{s}}}", .{name});
            try headers.put(ar, "Authorization", .{ .string = value });
        }
        if (headers.count() != 0) try obj.put(ar, "headers", .{ .object = headers });
        var oauth: std.json.ObjectMap = .empty;
        if (args.oauth_client_id) |id| try oauth.put(ar, "clientId", .{ .string = id });
        if (args.oauth_client_secret) |secret| try oauth.put(ar, "clientSecret", .{ .string = secret });
        if (args.oauth_callback_port) |port| try oauth.put(ar, "callbackPort", .{ .integer = port });
        if (args.oauth_client_name) |name| try oauth.put(ar, "clientName", .{ .string = name });
        if (oauth.count() != 0) try obj.put(ar, "oauth", .{ .object = oauth });
    } else {
        if (args.positionals.len == 0) {
            setError("Usage: pz mcp add <server> [options] (--url <url> | -- <command> [args...])", .{});
            return error.Usage;
        }
        try obj.put(ar, "command", .{ .string = args.positionals[0] });
        if (args.positionals.len > 1) {
            var command_args: std.json.Array = .init(ar);
            for (args.positionals[1..]) |arg| try command_args.append(.{ .string = arg });
            try obj.put(ar, "args", .{ .array = command_args });
        }
        var env: std.json.ObjectMap = .empty;
        for (args.env) |pair| try env.put(ar, pair[0], .{ .string = pair[1] });
        if (env.count() != 0) try obj.put(ar, "env", .{ .object = env });
        if (args.cwd) |cwd| try obj.put(ar, "cwd", .{ .string = cwd });
    }
    if (args.exposure) |exposure| try obj.put(ar, "exposure", .{ .string = exposure });
    if (args.description) |text| try obj.put(ar, "description", .{ .string = text });
    return .{ .object = obj };
}

fn add(alloc: std.mem.Allocator, options: Options, argv: []const []const u8) Error![]u8 {
    const agent_dir = try requireAgentDir(options);
    const cwd = try requireCwd(alloc, options);
    defer if (options.cwd == null) alloc.free(cwd);

    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const ar = arena.allocator();

    const args = try parseAdd(ar, argv);
    if (!validServerName(args.name)) {
        setError("invalid server name \"{s}\" (use letters, digits, \"_\" and \"-\")", .{args.name});
        return error.InvalidServer;
    }
    const has_url = args.url != null;
    const has_command = args.positionals.len != 0;
    if (has_url == has_command) {
        setError("Usage: pz mcp add <server> [options] (--url <url> | -- <command> [args...])", .{});
        return error.Usage;
    }
    // An option of the other transport is a mistake Pi names instead of
    // writing a server that would not work.
    if (has_url) {
        if (args.env.len != 0) return transportMismatch("--env", "stdio servers");
        if (args.cwd != null) return transportMismatch("--cwd", "stdio servers");
    } else {
        if (args.headers.len != 0) return transportMismatch("--header", "HTTP servers (--url)");
        if (args.bearer_token_env_var != null) return transportMismatch("--bearer-token-env-var", "HTTP servers (--url)");
        if (args.oauth_client_id != null) return transportMismatch("--oauth-client-id", "HTTP servers (--url)");
        if (args.oauth_client_secret != null) return transportMismatch("--oauth-client-secret", "HTTP servers (--url)");
        if (args.oauth_callback_port != null) return transportMismatch("--oauth-callback-port", "HTTP servers (--url)");
        if (args.oauth_client_name != null) return transportMismatch("--oauth-client-name", "HTTP servers (--url)");
    }
    if (args.exposure) |exposure| {
        if (!validExposure(exposure)) {
            setError("server \"{s}\": exposure must be one of \"codemode\", \"deferred\", \"direct\", \"hidden\"", .{args.name});
            return error.InvalidServer;
        }
    }

    const path = if (args.local) try projectConfigPath(ar, cwd) else try globalConfigPath(ar, agent_dir);
    const scope = if (args.local) "project" else "global";
    const value = try serverValue(ar, args);
    const replaced = try editMcpJson(ar, path, .{ .put = .{ .name = args.name, .value = value } });

    var aw: std.Io.Writer.Allocating = .init(alloc);
    defer aw.deinit();
    try aw.writer.print("{s} {s} MCP server \"{s}\" in {s}.\n", .{
        if (replaced) "Replaced" else "Added", scope, args.name, path,
    });
    if (args.local and !projectTrusted(alloc, agent_dir, cwd)) {
        try aw.writer.print("The project is not trusted, so {s} is ignored until you start pz in the project and trust it.\n", .{path});
    }
    // Pi says whether the server may need a sign-in: an HTTP server without
    // an Authorization header.
    const may_need_sign_in = has_url and args.bearer_token_env_var == null and !headersHaveAuthorization(args.headers);
    if (may_need_sign_in) {
        try aw.writer.print("Check it with: pz mcp list. If it requires sign-in: pz mcp login {s}\n", .{args.name});
    } else {
        try aw.writer.print("Check it with: pz mcp list\n", .{});
    }
    return aw.toOwnedSlice();
}

fn headersHaveAuthorization(headers: []const [2][]const u8) bool {
    for (headers) |pair| {
        if (std.ascii.eqlIgnoreCase(pair[0], "authorization")) return true;
    }
    return false;
}

fn transportMismatch(option: []const u8, expected: []const u8) Error {
    setError("{s} only applies to {s}.", .{ option, expected });
    return error.Usage;
}

// ── remove ──────────────────────────────────────────────────────────────

fn remove(alloc: std.mem.Allocator, options: Options, argv: []const []const u8) Error![]u8 {
    const agent_dir = try requireAgentDir(options);
    const cwd = try requireCwd(alloc, options);
    defer if (options.cwd == null) alloc.free(cwd);

    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const ar = arena.allocator();

    var name: ?[]const u8 = null;
    var local = false;
    var extra: usize = 0;
    var i: usize = 0;
    while (i < argv.len) : (i += 1) {
        const tok = argv[i];
        if (std.mem.eql(u8, tok, "-l") or std.mem.eql(u8, tok, "--local")) {
            local = true;
            continue;
        }
        if (tok.len > 1 and tok[0] == '-') {
            setError("Unknown option {s}.", .{tok});
            return error.Usage;
        }
        if (name == null) name = tok else extra += 1;
    }
    const server_name = name orelse {
        setError("Usage: pz mcp remove <server> [-l]", .{});
        return error.Usage;
    };
    if (extra != 0) {
        setError("Usage: pz mcp remove <server> [-l]", .{});
        return error.Usage;
    }

    const path = if (local) try projectConfigPath(ar, cwd) else try globalConfigPath(ar, agent_dir);
    const scope = if (local) "project" else "global";
    const removed = try editMcpJson(ar, path, .{ .remove = server_name });
    if (removed) return std.fmt.allocPrint(alloc, "Removed {s} MCP server \"{s}\" from {s}.\n", .{ scope, server_name, path });

    // Pi names where the server is defined instead, so the operator knows
    // which flag to use next.
    var servers = try loadPiServers(alloc, options);
    defer servers.deinit(alloc);
    const other = servers.find(server_name);
    if (other) |srv| {
        const source = try servers.sourceOf(ar, srv);
        const hint = if (srv.project_scoped) "; use --local" else "; omit --local";
        setError("No {s} MCP server named \"{s}\" in {s}. It is defined in {s}{s}.", .{ scope, server_name, path, source, hint });
    } else {
        setError("No {s} MCP server named \"{s}\" in {s}.", .{ scope, server_name, path });
    }
    return error.UnknownServer;
}

// ── list ────────────────────────────────────────────────────────────────

fn listPi(alloc: std.mem.Allocator, options: Options, json: bool) Error![]u8 {
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const ar = arena.allocator();

    var servers = try loadPiServers(alloc, options);
    defer servers.deinit(alloc);
    const note = untrustedNote(ar, servers);

    var aw: std.Io.Writer.Allocating = .init(alloc);
    defer aw.deinit();

    if (json) {
        // Pi's `--json`: `{servers: [...], errors: [...]}`.
        var root: std.json.ObjectMap = .empty;
        var rows: std.json.Array = .init(ar);
        for (servers.discovery.servers) |srv| {
            var row: std.json.ObjectMap = .empty;
            try row.put(ar, "name", .{ .string = srv.name });
            try row.put(ar, "scope", .{ .string = servers.scopeOf(srv) });
            try row.put(ar, "source", .{ .string = try servers.sourceOf(ar, srv) });
            try row.put(ar, "enabled", .{ .bool = srv.enabled });
            try row.put(ar, "exposure", .{ .string = srv.exposure.name() });
            try row.put(ar, "transport", .{ .string = try describeTransport(ar, srv) });
            try row.put(ar, "state", .{ .string = try stateOfPi(alloc, servers, srv) });
            const tools: std.json.Array = .init(ar);
            try row.put(ar, "tools", .{ .array = tools });
            try rows.append(.{ .object = row });
        }
        try root.put(ar, "servers", .{ .array = rows });
        var errors: std.json.Array = .init(ar);
        for (servers.discovery.diagnostics) |diag| {
            var buf: [512]u8 = undefined;
            try errors.append(.{ .string = try ar.dupe(u8, config.renderDiagnostic(diag, &buf)) });
        }
        try root.put(ar, "errors", .{ .array = errors });
        if (note) |text| try root.put(ar, "note", .{ .string = text });
        const text = try std.json.Stringify.valueAlloc(ar, std.json.Value{ .object = root }, .{ .whitespace = .indent_2 });
        try aw.writer.print("{s}\n", .{text});
        return aw.toOwnedSlice();
    }

    if (servers.discovery.servers.len == 0 and servers.discovery.diagnostics.len == 0) {
        try aw.writer.print("No MCP servers configured. Add them to {s} or .pi/mcp.json.\n", .{
            try globalConfigPath(ar, options.agent_dir.?),
        });
    }
    for (servers.discovery.servers) |srv| {
        const scope = servers.scopeOf(srv);
        const state = try stateOfPi(alloc, servers, srv);
        try aw.writer.print("{s}: {s} ({s}, {s})\n", .{ srv.name, state, srv.exposure.name(), scope });
        try aw.writer.print("  {s}\n", .{try describeTransport(ar, srv)});
        if (std.mem.eql(u8, state, "needs-auth"))
            try aw.writer.print("  sign in with: pz mcp login {s}\n", .{srv.name});
    }
    for (servers.discovery.diagnostics) |diag| {
        var buf: [512]u8 = undefined;
        try aw.writer.print("config error: {s}\n", .{config.renderDiagnostic(diag, &buf)});
    }
    if (note) |text| try aw.writer.print("{s}\n", .{text});
    return aw.toOwnedSlice();
}

/// The state pz can know without starting the server: `disabled`, `needs-auth`
/// (an OAuth server with no stored token) or `configured`. Pi prints
/// `connected, N tools` for a server it reached; `pz mcp list` does not start
/// any.
fn stateOfPi(alloc: std.mem.Allocator, servers: PiServers, srv: config.ServerConfig) Error![]const u8 {
    if (!srv.enabled) return "disabled";
    if (!oauthEligible(srv)) return "configured";
    const path = try authPath(alloc, servers.agent_dir);
    defer alloc.free(path);
    var store = auth_store.load(alloc, path) catch return "needs-auth";
    defer store.deinit();
    const tokens = store.tokensOf(srv.name, srv.url.?) catch null;
    return if (tokens == null) "needs-auth" else "configured";
}

// ── login / logout ──────────────────────────────────────────────────────

/// The production hook: ask the desktop to open the authorization URL. A
/// machine without a browser is not an error — the URL is in the report.
pub fn openInBrowser(ctx: ?*anyopaque, url: []const u8) anyerror!void {
    _ = ctx;
    mcp_oauth.openBrowserBestEffort(url);
}

fn login(alloc: std.mem.Allocator, options: Options, argv: []const []const u8) Error![]u8 {
    const agent_dir = try requireAgentDir(options);

    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const ar = arena.allocator();

    var name: ?[]const u8 = null;
    var timeout_ms = options.default_login_timeout_ms;
    var expected_endpoint: ?[]const u8 = null;
    var i: usize = 0;
    while (i < argv.len) : (i += 1) {
        const tok = argv[i];
        if (std.mem.startsWith(u8, tok, "--expected-endpoint-hash=")) {
            if (expected_endpoint != null) return error.Usage;
            expected_endpoint = tok["--expected-endpoint-hash=".len..];
            continue;
        }
        if (std.mem.eql(u8, tok, "--timeout")) {
            i += 1;
            if (i >= argv.len) {
                setError("--timeout needs a value.", .{});
                return error.Usage;
            }
            timeout_ms = try parseTimeout(argv[i]);
            continue;
        }
        if (std.mem.startsWith(u8, tok, "--timeout=")) {
            timeout_ms = try parseTimeout(tok["--timeout=".len..]);
            continue;
        }
        if (tok.len > 1 and tok[0] == '-') {
            setError("Unknown option {s}.", .{tok});
            return error.Usage;
        }
        if (name == null) {
            name = tok;
        } else {
            setError("Usage: pz mcp login <server> [--timeout <seconds>]", .{});
            return error.Usage;
        }
    }
    const server_name = name orelse {
        setError("Usage: pz mcp login <server> [--timeout <seconds>]", .{});
        return error.Usage;
    };

    var servers = try loadPiServersWithPaths(alloc, options, options.extensions);
    defer servers.deinit(alloc);
    const srv = servers.find(server_name) orelse {
        try noSuchServer(ar, servers, server_name);
        return error.UnknownServer;
    };
    try verifyEndpoint(srv, expected_endpoint);
    if (!oauthEligible(srv)) {
        setError("MCP server \"{s}\" does not use OAuth. Only HTTP servers without an Authorization header do.", .{server_name});
        return error.SignInFailed;
    }

    const store_path = try authPath(ar, agent_dir);
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    var hook_ctx: LoginHook = .{
        .alloc = alloc,
        .out = &out,
        .server_name = server_name,
        .user_show = if (expected_endpoint != null) openBrowserForTui else options.show_url,
        .user_ctx = options.ctx,
    };

    const outcome = mcp_oauth.signIn(alloc, .{
        .server_name = server_name,
        .server_url = srv.url.?,
        .store_path = store_path,
        .settings = oauthSettings(srv),
        .timeout_ms = timeout_ms,
        .ctx = &hook_ctx,
        .show_url = LoginHook.show,
    }) catch |err| {
        return signInFailure(alloc, server_name, err, timeout_ms);
    };

    switch (outcome) {
        .already_signed_in => try out.writer.print("Already signed in to MCP server \"{s}\".\n", .{server_name}),
        .refreshed => try out.writer.print("Refreshed the credentials of MCP server \"{s}\".\n", .{server_name}),
        .signed_in => try out.writer.print("Signed in to MCP server \"{s}\".\n", .{server_name}),
    }
    return out.toOwnedSlice();
}

fn openBrowserForTui(_: ?*anyopaque, url: []const u8) anyerror!void {
    return @import("../core/providers/oauth_flow.zig").openBrowser(std.heap.smp_allocator, url);
}

fn verifyEndpoint(srv: config.ServerConfig, expected: ?[]const u8) Error!void {
    const want = expected orelse return;
    const found = std.fmt.bytesToHex(config.trustRecord(srv).identity_hash, .lower);
    if (!std.mem.eql(u8, want, &found)) {
        setError("The MCP endpoint changed after the session started.", .{});
        return error.SignInFailed;
    }
}

/// The hook `login` installs: the report line goes into the command's own
/// text, and the caller's hook (the browser) gets the URL after it.
const LoginHook = struct {
    alloc: std.mem.Allocator,
    out: *std.Io.Writer.Allocating,
    server_name: []const u8,
    user_show: ?*const fn (ctx: ?*anyopaque, url: []const u8) anyerror!void,
    user_ctx: ?*anyopaque,

    fn show(ctx: ?*anyopaque, url: []const u8) anyerror!void {
        const self: *LoginHook = @ptrCast(@alignCast(ctx.?));
        try self.out.writer.print("Sign in to MCP server \"{s}\" in your browser:\n{s}\n", .{ self.server_name, url });
        if (self.user_show) |user| return user(self.user_ctx, url);
    }
};

fn parseTimeout(raw: []const u8) Error!i64 {
    const seconds = std.fmt.parseInt(i64, raw, 10) catch {
        setError("--timeout must be a positive number of seconds.", .{});
        return error.Usage;
    };
    if (seconds <= 0) {
        setError("--timeout must be a positive number of seconds.", .{});
        return error.Usage;
    }
    return seconds * 1000;
}

fn noSuchServer(ar: std.mem.Allocator, servers: PiServers, name: []const u8) Error!void {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(ar, "No MCP server named \"");
    try out.appendSlice(ar, name);
    try out.appendSlice(ar, "\".");
    if (untrustedNote(ar, servers)) |note| {
        try out.append(ar, ' ');
        try out.appendSlice(ar, note);
    }
    try out.appendSlice(ar, " Configured: ");
    if (servers.discovery.servers.len == 0) {
        try out.appendSlice(ar, "none");
    } else {
        for (servers.discovery.servers, 0..) |srv, index| {
            if (index != 0) try out.appendSlice(ar, ", ");
            try out.appendSlice(ar, srv.name);
        }
    }
    try out.append(ar, '.');
    setError("{s}", .{out.items});
}

fn signInFailure(alloc: std.mem.Allocator, server_name: []const u8, err: anyerror, timeout_ms: i64) Error {
    _ = alloc;
    switch (err) {
        error.SignInTimedOut => setError(
            "Sign-in to MCP server \"{s}\" was cancelled or not completed within {d} seconds.",
            .{ server_name, @divTrunc(timeout_ms, 1000) },
        ),
        else => {
            const detail = mcp_oauth.lastFailureText();
            if (detail.len != 0) {
                setError("Sign-in to MCP server \"{s}\" failed: {s}", .{ server_name, detail });
            } else {
                setError("Sign-in to MCP server \"{s}\" failed: {s}", .{ server_name, @errorName(err) });
            }
        },
    }
    return switch (err) {
        error.InvalidAuthFile, error.InvalidAuthState, error.AuthFileTooLarge, error.AuthStoreBusy => error.ConfigFile,
        else => error.SignInFailed,
    };
}

/// The `oauth` object of a server as the flow's settings.
fn oauthSettings(srv: config.ServerConfig) mcp_oauth.Settings {
    const oauth = srv.oauth orelse return .{};
    return .{
        .client_id = oauth.client_id,
        .client_secret = oauth.client_secret,
        .scope = oauth.scope,
        .client_name = oauth.client_name,
        .callback_port = oauth.callback_port,
        .callback_url = oauth.callback_url,
        .client_registration = oauth.client_registration,
        .auth_server_metadata_url = oauth.auth_server_metadata_url,
    };
}

fn logout(alloc: std.mem.Allocator, options: Options, argv: []const []const u8) Error![]u8 {
    const agent_dir = try requireAgentDir(options);

    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const ar = arena.allocator();

    var name: ?[]const u8 = null;
    for (argv) |tok| {
        if (tok.len > 1 and tok[0] == '-') {
            setError("Unknown option {s}.", .{tok});
            return error.Usage;
        }
        if (name == null) {
            name = tok;
        } else {
            setError("Usage: pz mcp logout <server>", .{});
            return error.Usage;
        }
    }
    const server_name = name orelse {
        setError("Usage: pz mcp logout <server>", .{});
        return error.Usage;
    };

    var servers = try loadPiServersWithPaths(alloc, options, options.extensions);
    defer servers.deinit(alloc);
    const srv = servers.find(server_name) orelse {
        try noSuchServer(ar, servers, server_name);
        return error.UnknownServer;
    };
    if (!oauthEligible(srv)) {
        setError("MCP server \"{s}\" does not use OAuth. Only HTTP servers without an Authorization header do.", .{server_name});
        return error.SignInFailed;
    }

    const store_path = try authPath(ar, agent_dir);
    try verifyEndpoint(srv, options.expected_endpoint_hash);
    const remove_fn = if (options.expected_endpoint_hash != null) &auth_store.removeScoped else &auth_store.remove;
    const removed = remove_fn(alloc, store_path, server_name, srv.url.?) catch |err| {
        setError("Could not update {s}: {s}", .{ store_path, @errorName(err) });
        return error.ConfigFile;
    };
    if (removed) return std.fmt.allocPrint(alloc, "Signed out of MCP server \"{s}\".\n", .{server_name});
    return std.fmt.allocPrint(alloc, "No stored credentials for MCP server \"{s}\".\n", .{server_name});
}

// ── The mcp.json editor ─────────────────────────────────────────────────

/// The largest `mcp.json` pz reads.
pub const max_config_bytes: usize = 1024 * 1024;

const Edit = union(enum) {
    put: struct { name: []const u8, value: std.json.Value },
    remove: []const u8,
};

/// Read an `mcp.json` (an empty document when it is missing), change its
/// `mcpServers` object, and write it back with two-space indentation and a
/// trailing newline. Everything else in the file is kept.
///
/// Pi detects the file's own indentation (`/^([ \t]+)\S/m`); pz writes two
/// spaces, which is what Pi writes for a file it creates.
///
/// The file can carry an `oauth.clientSecret`, so it is written owner-only
/// (0600) through an atomic rename, the same way the token file is.
fn editMcpJson(ar: std.mem.Allocator, path: []const u8, edit: Edit) Error!bool {
    var value: std.json.Value = blk: {
        const file = iog.openFileAbsolute(path, .{}) catch |err| switch (err) {
            error.FileNotFound, error.NotDir => break :blk .{ .object = .empty },
            else => {
                setError("Could not read {s}: {s}", .{ path, @errorName(err) });
                return error.ConfigFile;
            },
        };
        defer iog.close(file);
        const raw = iog.readFileAllocHandle(ar, file, max_config_bytes) catch |err| {
            setError("Could not read {s}: {s}", .{ path, @errorName(err) });
            return error.ConfigFile;
        };
        const body = if (std.mem.startsWith(u8, raw, "\xef\xbb\xbf")) raw[3..] else raw;
        break :blk std.json.parseFromSliceLeaky(std.json.Value, ar, body, .{}) catch {
            setError("{s} is not JSON pz can read; it was left as it is", .{path});
            return error.ConfigFile;
        };
    };
    if (value != .object) {
        setError("{s}: expected an object with an \"mcpServers\" object", .{path});
        return error.ConfigFile;
    }
    if (value.object.get("mcpServers")) |servers| {
        if (servers != .object) {
            setError("{s}: expected an object with an \"mcpServers\" object", .{path});
            return error.ConfigFile;
        }
    }

    var servers: std.json.ObjectMap = if (value.object.get("mcpServers")) |existing| existing.object else .empty;
    var changed = true;
    var answer = false;
    switch (edit) {
        .put => |put| {
            answer = servers.contains(put.name);
            try servers.put(ar, put.name, put.value);
        },
        .remove => |name| {
            if (!servers.contains(name)) {
                changed = false;
            } else {
                _ = servers.orderedRemove(name);
                answer = true;
            }
        },
    }
    if (!changed) return false;

    try value.object.put(ar, "mcpServers", .{ .object = servers });
    const text = try std.json.Stringify.valueAlloc(ar, value, .{ .whitespace = .indent_2 });
    const body = try std.fmt.allocPrint(ar, "{s}\n", .{text});
    writeConfigFile(path, body) catch |err| {
        setError("Could not update {s}: {s}", .{ path, @errorName(err) });
        return error.ConfigFile;
    };
    return answer;
}

fn writeConfigFile(path: []const u8, body: []const u8) !void {
    // `mkdir -p` of the file's directory, which Pi does before it writes.
    const dir_path = std.fs.path.dirname(path) orelse return error.ParentMissing;
    try std.Io.Dir.cwd().createDirPath(iog.get(), dir_path);
    var dir = if (std.fs.path.isAbsolute(dir_path))
        try std.Io.Dir.openDirAbsolute(iog.get(), dir_path, .{})
    else
        try iog.cwd().openDir(iog.get(), dir_path, .{});
    defer dir.close(iog.get());
    try @import("../core/fs_secure.zig").atomicWriteAt(dir, std.fs.path.basename(path), body);
}

// ── Tests ────────────────────────────────────────────────────────────────

const testing = std.testing;

test "mcp list with no configuration says so" {
    const text = try run(testing.allocator, .{}, &.{"list"});
    defer testing.allocator.free(text);
    try testing.expectEqualStrings("no MCP server configured\n", text);
}

test "mcp with no action prints the usage" {
    const text = try run(testing.allocator, .{}, &.{});
    defer testing.allocator.free(text);
    try testing.expect(std.mem.indexOf(u8, text, "pz mcp list") != null);
}

test "mcp usage names pi's five commands" {
    const text = try run(testing.allocator, .{}, &.{});
    defer testing.allocator.free(text);
    for ([_][]const u8{ "add", "remove", "list", "login", "logout" }) |command| {
        const needle = try std.fmt.allocPrint(testing.allocator, "pz mcp {s} ", .{command});
        defer testing.allocator.free(needle);
        try testing.expect(std.mem.indexOf(u8, text, needle) != null);
    }
}

test "mcp import-approvals needs a path" {
    try testing.expectError(error.MissingArguments, run(testing.allocator, .{}, &.{"import-approvals"}));
    try testing.expectError(error.MissingArguments, run(testing.allocator, .{}, &.{ "import-approvals", "a", "b" }));
}

test "mcp import-approvals refuses to run without a home" {
    try testing.expectError(error.NoHome, run(testing.allocator, .{}, &.{ "import-approvals", "approvals.json" }));
}

test "mcp import-approvals reports a store that is not there" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try iog.makePath(tmp.dir, "home");
    const home = try iog.realpathAlloc(testing.allocator, tmp.dir, "home");
    defer testing.allocator.free(home);
    const missing = try std.fmt.allocPrint(testing.allocator, "{s}/nope.json", .{home});
    defer testing.allocator.free(missing);
    try testing.expectError(error.ForeignStoreNotFound, run(testing.allocator, .{ .home = home }, &.{ "import-approvals", missing }));
}

test "mcp import-approvals re-binds the wild rules to the server pz knows" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try iog.makePath(tmp.dir, "home");

    // The server the rule names: the same one the other tests use.
    const servers = try writeServerDir(&tmp);
    defer testing.allocator.free(servers);
    // The wild store: a rule that names an MCP tool and allows it always.
    try iog.makePath(tmp.dir, "foreign");
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "foreign/approvals.json", .data = "{\"version\":1,\"rules\":[{\"tool\":\"mcp:fs/fs_glob\",\"target\":\"\",\"decision\":\"allow_always\"}]}" });

    const home = try iog.realpathAlloc(testing.allocator, tmp.dir, "home");
    defer testing.allocator.free(home);
    const foreign = try iog.realpathAlloc(testing.allocator, tmp.dir, "foreign/approvals.json");
    defer testing.allocator.free(foreign);

    const text = try run(testing.allocator, .{ .home = home, .extensions = &.{servers} }, &.{ "import-approvals", foreign });
    defer testing.allocator.free(text);
    try testing.expect(std.mem.indexOf(u8, text, "imported 1") != null);

    // The decision is now in pz's own trust file, bound to the server's
    // identity rather than to the foreign rule.
    const trust_path = try std.fs.path.join(testing.allocator, &.{ home, trust.trust_rel_path });
    defer testing.allocator.free(trust_path);
    const raw = try iog.readFileAllocHandle(testing.allocator, try iog.openFileAbsolute(trust_path, .{}), 64 * 1024);
    defer testing.allocator.free(raw);
    try testing.expect(std.mem.indexOf(u8, raw, "fs_glob") != null);
    try testing.expect(std.mem.indexOf(u8, raw, "fs") != null);
}

test "mcp approve needs a server and a tool" {
    try testing.expectError(error.MissingArguments, run(testing.allocator, .{}, &.{"approve"}));
    try testing.expectError(error.MissingArguments, run(testing.allocator, .{}, &.{ "approve", "fs" }));
}

test "mcp approve refuses a server no configuration names" {
    try testing.expectError(error.UnknownServer, run(testing.allocator, .{ .home = "/tmp" }, &.{ "approve", "fs", "fs_glob" }));
}

test "mcp approve refuses to run without a home" {
    try testing.expectError(error.NoHome, run(testing.allocator, .{}, &.{ "approve", "fs", "fs_glob" }));
}

/// Writes one server file into a fresh directory and returns the path.
fn writeServerDir(tmp: *testing.TmpDir) ![]u8 {
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "mcp.json", .data =
        \\{"name":"fs","command":"bmcp-fs.exe"}
    });
    return iog.realpathAlloc(testing.allocator, tmp.dir, ".");
}

test "mcp list reads the -e flag of its own argv" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try writeServerDir(&tmp);
    defer testing.allocator.free(dir);

    const text = try run(testing.allocator, .{}, &.{ "list", "-e", dir });
    defer testing.allocator.free(text);
    try testing.expect(std.mem.indexOf(u8, text, "fs") != null);
    try testing.expect(std.mem.indexOf(u8, text, "bmcp-fs.exe") != null);
}

test "mcp list reads the long flag and the joined form too" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try writeServerDir(&tmp);
    defer testing.allocator.free(dir);

    const long = try run(testing.allocator, .{}, &.{ "list", "--extension", dir });
    defer testing.allocator.free(long);
    try testing.expect(std.mem.indexOf(u8, long, "bmcp-fs.exe") != null);

    const joined = try std.fmt.allocPrint(testing.allocator, "--extension={s}", .{dir});
    defer testing.allocator.free(joined);
    const text = try run(testing.allocator, .{}, &.{ "list", joined });
    defer testing.allocator.free(text);
    try testing.expect(std.mem.indexOf(u8, text, "bmcp-fs.exe") != null);
}

test "mcp list merges the global -e flags with its own" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try writeServerDir(&tmp);
    defer testing.allocator.free(dir);

    const text = try run(testing.allocator, .{ .extensions = &.{dir} }, &.{ "list", "-e", dir });
    defer testing.allocator.free(text);
    // The same server twice: the paths are read, not deduplicated.
    var count: usize = 0;
    var at: usize = 0;
    while (std.mem.indexOfPos(u8, text, at, "bmcp-fs.exe")) |found| : (at = found + 1) count += 1;
    try testing.expectEqual(@as(usize, 2), count);
}

test "mcp unknown action prints the usage" {
    const text = try run(testing.allocator, .{}, &.{"nope"});
    defer testing.allocator.free(text);
    try testing.expectEqualStrings(usage_text, text);
}

// ── The Pi commands, offline ────────────────────────────────────────────

test "PI140-P47-mcp_cmd-add-needs-a-profile" {
    // pz never resolves the real ~/.pi: without --pi-profile there is no
    // agent directory to write into.
    try testing.expectError(
        error.ProfileRequired,
        run(testing.allocator, .{}, &.{ "add", "fs", "--url", "https://example.test/mcp" }),
    );
    try testing.expect(std.mem.indexOf(u8, lastErrorText(), "--pi-profile") != null);
    try testing.expectError(error.ProfileRequired, run(testing.allocator, .{}, &.{ "login", "fs" }));
    try testing.expectError(error.ProfileRequired, run(testing.allocator, .{}, &.{ "logout", "fs" }));
    try testing.expectError(error.ProfileRequired, run(testing.allocator, .{}, &.{ "remove", "fs" }));
}

test "PI140-P47-mcp_cmd-add-writes-pi-shape" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try iog.realpathAlloc(testing.allocator, tmp.dir, ".");
    defer testing.allocator.free(root);
    const agent = try std.fs.path.join(testing.allocator, &.{ root, "agent" });
    defer testing.allocator.free(agent);
    const project = try std.fs.path.join(testing.allocator, &.{ root, "project" });
    defer testing.allocator.free(project);
    try iog.makePath(std.Io.Dir.cwd(), project);

    const options: Options = .{ .agent_dir = agent, .cwd = project };

    // A stdio server into the global file.
    const first = try run(testing.allocator, options, &.{
        "add", "fs", "--", "npx", "-y", "@modelcontextprotocol/server-filesystem", ".",
    });
    defer testing.allocator.free(first);
    try testing.expect(std.mem.indexOf(u8, first, "Added global MCP server \"fs\"") != null);

    // An HTTP server, with a header, into the project file.
    const second = try run(testing.allocator, options, &.{
        "add",      "docs",          "--url",    "https://example.test/mcp",
        "--header", "X-Api=ok",      "-l",       "--exposure",
        "direct",   "--description", "the docs",
    });
    defer testing.allocator.free(second);
    try testing.expect(std.mem.indexOf(u8, second, "Added project MCP server \"docs\"") != null);
    // A project file is ignored until the project is trusted, and pz says so.
    try testing.expect(std.mem.indexOf(u8, second, "not trusted") != null);

    const global_path = try std.fs.path.join(testing.allocator, &.{ agent, "mcp.json" });
    defer testing.allocator.free(global_path);
    const raw = try iog.readFileAllocHandle(testing.allocator, try iog.openFileAbsolute(global_path, .{}), max_config_bytes);
    defer testing.allocator.free(raw);
    // Pi's shape: the `mcpServers` object, two-space indentation, the
    // trailing newline, and the server exactly as Pi writes it.
    try testing.expect(std.mem.indexOf(u8, raw, "\"mcpServers\": {") != null);
    try testing.expect(std.mem.indexOf(u8, raw, "\"fs\": {") != null);
    try testing.expect(std.mem.indexOf(u8, raw, "\"command\": \"npx\"") != null);
    try testing.expect(std.mem.indexOf(u8, raw, "\"@modelcontextprotocol/server-filesystem\"") != null);
    try testing.expect(std.mem.endsWith(u8, raw, "}\n"));
    const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, raw, .{});
    defer parsed.deinit();
    const entry = parsed.value.object.get("mcpServers").?.object.get("fs").?.object;
    try testing.expectEqualStrings("npx", entry.get("command").?.string);
    try testing.expectEqual(@as(usize, 3), entry.get("args").?.array.items.len);

    const project_path = try std.fs.path.join(testing.allocator, &.{ project, ".pi", "mcp.json" });
    defer testing.allocator.free(project_path);
    const project_raw = try iog.readFileAllocHandle(testing.allocator, try iog.openFileAbsolute(project_path, .{}), max_config_bytes);
    defer testing.allocator.free(project_raw);
    const project_parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, project_raw, .{});
    defer project_parsed.deinit();
    const docs = project_parsed.value.object.get("mcpServers").?.object.get("docs").?.object;
    try testing.expectEqualStrings("https://example.test/mcp", docs.get("url").?.string);
    try testing.expectEqualStrings("ok", docs.get("headers").?.object.get("X-Api").?.string);
    try testing.expectEqualStrings("direct", docs.get("exposure").?.string);
    try testing.expectEqualStrings("the docs", docs.get("description").?.string);

    // A second add of the same server replaces it and keeps the other one.
    const replaced = try run(testing.allocator, options, &.{ "add", "fs", "--url", "https://replaced.test/mcp" });
    defer testing.allocator.free(replaced);
    try testing.expect(std.mem.indexOf(u8, replaced, "Replaced global MCP server \"fs\"") != null);
    const raw2 = try iog.readFileAllocHandle(testing.allocator, try iog.openFileAbsolute(global_path, .{}), max_config_bytes);
    defer testing.allocator.free(raw2);
    try testing.expect(std.mem.indexOf(u8, raw2, "https://replaced.test/mcp") != null);
    try testing.expect(std.mem.indexOf(u8, raw2, "npx") == null);
}

test "PI140-P47-mcp_cmd-add-keeps-the-rest-of-the-file" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try iog.realpathAlloc(testing.allocator, tmp.dir, ".");
    defer testing.allocator.free(root);
    const agent = try std.fs.path.join(testing.allocator, &.{ root, "agent" });
    defer testing.allocator.free(agent);
    try iog.makePath(std.Io.Dir.cwd(), agent);
    const path = try std.fs.path.join(testing.allocator, &.{ agent, "mcp.json" });
    defer testing.allocator.free(path);
    try iog.writeFile(std.Io.Dir.cwd(), path,
        \\{"mcpServers":{"one":{"url":"https://one.test/mcp"}},"autoEnableCodemode":false}
    );

    const text = try run(testing.allocator, .{ .agent_dir = agent }, &.{ "add", "two", "--url", "https://two.test/mcp" });
    defer testing.allocator.free(text);

    const raw = try iog.readFileAllocHandle(testing.allocator, try iog.openFileAbsolute(path, .{}), max_config_bytes);
    defer testing.allocator.free(raw);
    const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, raw, .{});
    defer parsed.deinit();
    const servers = parsed.value.object.get("mcpServers").?.object;
    try testing.expectEqual(@as(usize, 2), servers.count());
    try testing.expect(servers.get("one") != null);
    try testing.expectEqual(false, parsed.value.object.get("autoEnableCodemode").?.bool);
}

test "PI140-P47-mcp_cmd-remove-and-list" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try iog.realpathAlloc(testing.allocator, tmp.dir, ".");
    defer testing.allocator.free(root);
    const agent = try std.fs.path.join(testing.allocator, &.{ root, "agent" });
    defer testing.allocator.free(agent);
    const options: Options = .{ .agent_dir = agent };

    const added = try run(testing.allocator, options, &.{ "add", "fs", "--url", "https://fs.test/mcp" });
    defer testing.allocator.free(added);
    const added_docs = try run(testing.allocator, options, &.{ "add", "docs", "--url", "https://docs.test/mcp" });
    defer testing.allocator.free(added_docs);

    // The list is Pi's: state, exposure and scope on the first line, the
    // transport under it. Neither server has a token, so both need a
    // sign-in.
    const listed = try run(testing.allocator, options, &.{"list"});
    defer testing.allocator.free(listed);
    try testing.expect(std.mem.indexOf(u8, listed, "fs: needs-auth (codemode, global)") != null);
    try testing.expect(std.mem.indexOf(u8, listed, "  https://fs.test/mcp") != null);
    try testing.expect(std.mem.indexOf(u8, listed, "  sign in with: pz mcp login fs") != null);

    const removed = try run(testing.allocator, options, &.{ "remove", "fs" });
    defer testing.allocator.free(removed);
    try testing.expect(std.mem.indexOf(u8, removed, "Removed global MCP server \"fs\"") != null);

    // Removing it again names the file it is not in.
    try testing.expectError(error.UnknownServer, run(testing.allocator, options, &.{ "remove", "fs" }));
    try testing.expect(std.mem.indexOf(u8, lastErrorText(), "No global MCP server named \"fs\"") != null);

    const after = try run(testing.allocator, options, &.{"list"});
    defer testing.allocator.free(after);
    try testing.expect(std.mem.indexOf(u8, after, "fs:") == null);
}

test "PI140-P47-mcp_cmd-list-json-shape" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try iog.realpathAlloc(testing.allocator, tmp.dir, ".");
    defer testing.allocator.free(root);
    const agent = try std.fs.path.join(testing.allocator, &.{ root, "agent" });
    defer testing.allocator.free(agent);
    const options: Options = .{ .agent_dir = agent };
    const added = try run(testing.allocator, options, &.{ "add", "fs", "--url", "https://fs.test/mcp", "--exposure", "hidden" });
    defer testing.allocator.free(added);

    const listed = try run(testing.allocator, options, &.{ "list", "--json" });
    defer testing.allocator.free(listed);
    const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, listed, .{});
    defer parsed.deinit();
    const first = parsed.value.object.get("servers").?.array.items[0].object;
    try testing.expectEqualStrings("fs", first.get("name").?.string);
    try testing.expectEqualStrings("global", first.get("scope").?.string);
    try testing.expectEqualStrings("hidden", first.get("exposure").?.string);
    try testing.expectEqualStrings("https://fs.test/mcp", first.get("transport").?.string);
    try testing.expectEqualStrings("needs-auth", first.get("state").?.string);
}

test "PI140-P47-mcp_cmd-add-rejects-bad-arguments" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try iog.realpathAlloc(testing.allocator, tmp.dir, ".");
    defer testing.allocator.free(root);
    const agent = try std.fs.path.join(testing.allocator, &.{ root, "agent" });
    defer testing.allocator.free(agent);
    const options: Options = .{ .agent_dir = agent };

    // Neither a URL nor a command, and both, are usage errors.
    try testing.expectError(error.Usage, run(testing.allocator, options, &.{ "add", "fs" }));
    try testing.expectError(error.Usage, run(testing.allocator, options, &.{ "add", "fs", "--url", "https://x.test/mcp", "--", "npx", "fs" }));
    // An option of the other transport is named.
    try testing.expectError(error.Usage, run(testing.allocator, options, &.{ "add", "fs", "--url", "https://x.test/mcp", "--env", "A=1" }));
    try testing.expect(std.mem.indexOf(u8, lastErrorText(), "--env only applies to stdio servers") != null);
    // A name with a character Pi does not allow.
    try testing.expectError(error.InvalidServer, run(testing.allocator, options, &.{ "add", "a/b", "--url", "https://x.test/mcp" }));
    // A URL that is not http.
    try testing.expectError(error.InvalidServer, run(testing.allocator, options, &.{ "add", "fs", "--url", "ftp://x.test/mcp" }));
    // An exposure Pi does not know.
    try testing.expectError(error.InvalidServer, run(testing.allocator, options, &.{ "add", "fs", "--url", "https://x.test/mcp", "--exposure", "loud" }));
    // A broken KEY=VALUE pair.
    try testing.expectError(error.Usage, run(testing.allocator, options, &.{ "add", "fs", "--url", "https://x.test/mcp", "--header", "novalue" }));
}

/// One entry of Pi's trust store.
pub const TrustStoreEntry = struct { dir: []const u8, decision: ?bool };

/// Pi's trust store body, written the way Pi writes it: `JSON.stringify` of one
/// entry per canonical directory. `std.json` writes it rather than a formatted
/// string because the key is a JSON string: a Windows path is full of `\`, which
/// must be escaped (`"C:\\work": true`) and is not valid JSON when written raw.
/// A store that does not parse is "not trusted", so a raw-separator store would
/// silently answer "no" to every question.
///
/// The tests that write a store use this, so the rule that a Windows path has
/// to be escaped lives in one place.
pub fn trustStoreJson(alloc: std.mem.Allocator, entries: []const TrustStoreEntry) ![]u8 {
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const ar = arena.allocator();
    var root: std.json.ObjectMap = .empty;
    for (entries) |e| {
        try root.put(ar, e.dir, if (e.decision) |d| std.json.Value{ .bool = d } else std.json.Value.null);
    }
    return std.json.Stringify.valueAlloc(alloc, std.json.Value{ .object = root }, .{});
}

test "PI140-P47-mcp_cmd-project-trust-gates-the-project-file" {
    // Pi's `ProjectTrustStore`: `<agent-dir>/trust.json`, one entry per
    // canonical directory, the nearest entry from cwd upwards decides.
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try iog.realpathAlloc(testing.allocator, tmp.dir, ".");
    defer testing.allocator.free(root);
    const agent = try std.fs.path.join(testing.allocator, &.{ root, "agent" });
    defer testing.allocator.free(agent);
    const project = try std.fs.path.join(testing.allocator, &.{ root, "work", "repo" });
    defer testing.allocator.free(project);
    try iog.makePath(std.Io.Dir.cwd(), project);
    const parent = try std.fs.path.join(testing.allocator, &.{ root, "work" });
    defer testing.allocator.free(parent);

    // No store at all: the project is not trusted.
    try testing.expect(!projectTrusted(testing.allocator, agent, project));

    const trust_path = try std.fs.path.join(testing.allocator, &.{ agent, "trust.json" });
    defer testing.allocator.free(trust_path);
    const entry = try trustStoreJson(testing.allocator, &.{.{ .dir = project, .decision = false }});
    defer testing.allocator.free(entry);
    try iog.makePath(std.Io.Dir.cwd(), agent);
    try iog.writeFile(std.Io.Dir.cwd(), trust_path, entry);
    try testing.expect(!projectTrusted(testing.allocator, agent, project));

    // A trusted parent folder covers the project under it...
    const parent_trusted = try trustStoreJson(testing.allocator, &.{.{ .dir = parent, .decision = true }});
    defer testing.allocator.free(parent_trusted);
    try iog.writeFile(std.Io.Dir.cwd(), trust_path, parent_trusted);
    try testing.expect(projectTrusted(testing.allocator, agent, project));

    // ...and the nearest entry wins over a farther one.
    const nearest = try trustStoreJson(testing.allocator, &.{
        .{ .dir = project, .decision = false },
        .{ .dir = parent, .decision = true },
    });
    defer testing.allocator.free(nearest);
    try iog.writeFile(std.Io.Dir.cwd(), trust_path, nearest);
    try testing.expect(!projectTrusted(testing.allocator, agent, project));

    // An entry that says `null` means "ask", which is not trust.
    const ask = try trustStoreJson(testing.allocator, &.{.{ .dir = project, .decision = null }});
    defer testing.allocator.free(ask);
    try iog.writeFile(std.Io.Dir.cwd(), trust_path, ask);
    try testing.expect(!projectTrusted(testing.allocator, agent, project));
}

test "PI140-P47-mcp_cmd-login-and-logout-need-a-known-oauth-server" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try iog.realpathAlloc(testing.allocator, tmp.dir, ".");
    defer testing.allocator.free(root);
    const agent = try std.fs.path.join(testing.allocator, &.{ root, "agent" });
    defer testing.allocator.free(agent);
    const options: Options = .{ .agent_dir = agent };
    const added = try run(testing.allocator, options, &.{ "add", "fs", "--", "npx", "fs" });
    defer testing.allocator.free(added);

    // A stdio server does not use OAuth.
    try testing.expectError(error.SignInFailed, run(testing.allocator, options, &.{ "login", "fs" }));
    try testing.expect(std.mem.indexOf(u8, lastErrorText(), "does not use OAuth") != null);

    // An unknown server is named, with the ones that are configured.
    try testing.expectError(error.UnknownServer, run(testing.allocator, options, &.{ "login", "nope" }));
    try testing.expect(std.mem.indexOf(u8, lastErrorText(), "No MCP server named \"nope\"") != null);
    try testing.expect(std.mem.indexOf(u8, lastErrorText(), "Configured: fs") != null);

    // `logout` of a server with no stored credentials says so.
    const remote = try run(testing.allocator, options, &.{ "add", "remote", "--url", "https://remote.test/mcp" });
    defer testing.allocator.free(remote);
    const text = try run(testing.allocator, options, &.{ "logout", "remote" });
    defer testing.allocator.free(text);
    try testing.expect(std.mem.indexOf(u8, text, "No stored credentials for MCP server \"remote\"") != null);
}
