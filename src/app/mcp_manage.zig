//! Local MCP commands and the corresponding TUI picker actions.
const std = @import("std");
const hubnames = @import("../core/names.zig");
const iog = @import("iog");
const core = @import("../core.zig");
const mcp = core.mcp.manager;
const cli = @import("mcp_cmd.zig");
const status = @import("mcp_status.zig");
const clean = @import("../modes/tui/files_widget.zig").sanitizeTerminalLabel;
const proc = @import("../core/tools/pi_proc.zig");
const Alloc = std.mem.Allocator;
const Writer = std.Io.Writer;
pub const removeLocal = cli.removeLocal;

pub const Selection = union(enum) { server: []const u8, add, help };
pub const Action = enum { tools, retry, login, remove, help };

fn serverCount(mgr: ?*mcp.Manager, disabled: []const []const u8) usize {
    const active = if (mgr) |m| m.servers.len + m.failures.len else 0;
    return active + disabled.len;
}

pub fn selection(mgr: ?*mcp.Manager, disabled: []const []const u8, profile: bool, index: usize) ?Selection {
    var n = index;
    if (mgr) |m| {
        if (n < m.servers.len) return .{ .server = m.servers[n].name };
        n -= m.servers.len;
        if (n < m.failures.len) return .{ .server = m.failures[n].name };
        n -= m.failures.len;
    }
    if (n < disabled.len) return .{ .server = disabled[n] };
    n -= disabled.len;
    if (profile and n == 0) return .add;
    if (n == @as(usize, @intFromBool(profile))) return .help;
    return null;
}

pub fn rows(a: Alloc, mgr: ?*mcp.Manager, disabled: []const []const u8, profile: bool) ![][]u8 {
    var list: std.ArrayList([]u8) = .empty;
    errdefer {
        for (list.items) |row| a.free(row);
        list.deinit(a);
    }
    try list.ensureTotalCapacity(a, serverCount(mgr, disabled) + 1 + @as(usize, @intFromBool(profile)));
    if (mgr) |m| {
        // A server that starts on first use replaces its tool list under this lock.
        m.lockPublication();
        defer m.unlockPublication();
        for (m.servers) |*srv| {
            const name = try clean(a, srv.name);
            defer a.free(name);
            const state: mcp.State = @fromBackingInt(@intCast(srv.state.load(.acquire)));
            const row = switch (state) {
                .ready => try std.fmt.allocPrint(a, "{s}  connected ({d} tool{s})", .{ name, srv.tools.len, if (srv.tools.len == 1) "" else "s" }),
                .failed => try std.fmt.allocPrint(a, "{s}  failed ({s})", .{ name, @errorName(srv.failure()) }),
                // Lazy start: declared from the tool cache, not running yet.
                .idle => try std.fmt.allocPrint(a, "{s}  not started ({d} tool{s})", .{ name, srv.tools.len, if (srv.tools.len == 1) "" else "s" }),
                .pending, .connecting => try std.fmt.allocPrint(a, "{s}  {s}", .{ name, @tagName(state) }),
            };
            list.appendAssumeCapacity(row);
        }
        for (m.failures) |failure| {
            const name = try clean(a, failure.name);
            defer a.free(name);
            list.appendAssumeCapacity(try std.fmt.allocPrint(a, "{s}  failed ({s})", .{ name, @errorName(failure.err) }));
        }
    }
    for (disabled) |raw| {
        const name = try clean(a, raw);
        defer a.free(name);
        list.appendAssumeCapacity(try std.fmt.allocPrint(a, "{s}  disabled", .{name}));
    }
    if (profile) list.appendAssumeCapacity(try a.dupe(u8, "Add server…"));
    list.appendAssumeCapacity(try a.dupe(u8, "MCP command help"));
    return try list.toOwnedSlice(a);
}

fn actions(mgr: ?*mcp.Manager, name: []const u8, profile: bool) []const Action {
    if (mgr) |m| if (m.findServer(name)) |srv| {
        const retry = m.startup != null;
        const signin = profile and cli.oauthEligible(srv.cfg) and !srv.cfg.preapproved and
            !(hubnames.isHub(name) and m.startup != null and m.startup.?.opts.hub != null);
        if (!profile) return if (retry) &.{ .tools, .retry } else &.{.tools};
        if (retry) return if (signin) &.{ .tools, .retry, .login, .remove } else &.{ .tools, .retry, .remove };
        return if (signin) &.{ .tools, .login, .remove } else &.{ .tools, .remove };
    };
    return if (profile) &.{ .tools, .remove } else &.{.tools};
}

pub fn action(mgr: ?*mcp.Manager, name: []const u8, profile: bool, index: usize) ?Action {
    const entries = actions(mgr, name, profile);
    return if (index < entries.len) entries[index] else null;
}

pub fn actionRows(a: Alloc, mgr: ?*mcp.Manager, name: []const u8, profile: bool) ![][]u8 {
    var list: std.ArrayList([]u8) = .empty;
    errdefer {
        for (list.items) |row| a.free(row);
        list.deinit(a);
    }
    const entries = actions(mgr, name, profile);
    try list.ensureTotalCapacity(a, entries.len);
    for (entries) |entry| list.appendAssumeCapacity(try a.dupe(u8, switch (entry) {
        .tools => "Show status and tools",
        .retry => "Reconnect failed server",
        .login => "Sign in via browser",
        .remove => "Remove server…",
        .help => "Command help",
    }));
    return try list.toOwnedSlice(a);
}

pub const LoginJob = struct {
    thread: ?std.Thread = null,
    arena: ?std.heap.ArenaAllocator = null,
    cancelled: std.atomic.Value(bool) = .init(false),
    done: std.atomic.Value(bool) = .init(false),
    cancel_src: core.tools.CancelSrc = .{ .vt = &core.tools.CancelSrc.Bind(LoginJob, isCancelled).vt },
    success: bool = false,

    fn isCancelled(self: *LoginJob) bool {
        return self.cancelled.load(.acquire);
    }

    pub fn deinit(self: *LoginJob) void {
        self.cancelled.store(true, .release);
        if (self.thread) |thread| thread.join();
        if (self.arena) |*arena| arena.deinit();
        self.* = .{};
    }

    fn start(self: *LoginJob, options: cli.Options, argv: []const []const u8, srv: *const mcp.Server) !void {
        if (self.thread != null) return error.SignInInProgress;
        const profile = options.agent_dir orelse return error.ProfileRequired;
        self.arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
        errdefer self.deinit();
        const a = self.arena.?.allocator();
        var args: std.ArrayList([]const u8) = .empty;
        try args.appendSlice(a, &.{ try iog.selfExePathAlloc(a), "--pi-profile", try a.dupe(u8, profile) });
        for (options.extensions) |path| try args.appendSlice(a, &.{ "-e", try a.dupe(u8, path) });
        try args.append(a, "mcp");
        for (argv) |arg| try args.append(a, try a.dupe(u8, arg));
        try args.append(a, try std.fmt.allocPrint(a, "--expected-endpoint-hash={s}", .{std.fmt.bytesToHex(srv.rec.identity_hash, .lower)}));
        const cwd = if (options.cwd) |dir| try a.dupe(u8, dir) else null;
        self.thread = try std.Thread.spawn(.{}, worker, .{ self, args.items, cwd });
    }

    fn worker(self: *LoginJob, args: []const []const u8, cwd: ?[]const u8) void {
        defer self.done.store(true, .release);
        // The CLI owns the browser and callback. Suppress its URL, OAuth state
        // and provider diagnostics entirely on the transcript side.
        const a = std.heap.smp_allocator;
        const result = proc.std_runner.request(a, .{
            .argv = args,
            .cancel = &self.cancel_src,
            .discard_output = true,
            .cwd = if (cwd) |path| .{ .path = path } else .inherit,
        }) catch return;
        defer result.deinit(a);
        self.success = result.code == 0;
    }

    pub fn poll(self: *LoginJob, out: *Writer) !bool {
        if (!self.done.load(.acquire)) return false;
        const ok = self.success;
        self.deinit();
        try out.writeAll(if (ok) "MCP sign-in complete. Reconnect the failed server to use its credentials.\n" else "MCP sign-in failed. Check the server's OAuth settings or run pz mcp login in PowerShell for details.\n");
        return true;
    }
};

const help_text =
    \\MCP commands
    \\/mcp                         Choose a server
    \\/mcp status                  Show connection status
    \\/mcp tools <server>          Show published tools
    \\/mcp retry <server>          Reconnect a failed server now
    \\/mcp add <server> --url <url>   Save an HTTP server
    \\/mcp add <server> -- <command> [args...]   Save a stdio server
    \\/mcp remove <server> [-l]    Remove global or project configuration
    \\/mcp login <server> [--timeout <seconds>]   Sign in via browser
    \\/mcp logout <server>         Clear its saved credentials
    \\Add, remove and sign-in use the selected Pi profile. Add and remove affect the next launch.
    \\Use -l on add or remove for this project. Quote paths or arguments containing spaces.
    \\Use --bearer-token-env-var NAME for bearer tokens. Full add options: pz mcp help.
    \\
;

fn words(a: Alloc, line: []const u8) ![]const []const u8 {
    var argv: std.ArrayList([]const u8) = .empty;
    var field: std.ArrayList(u8) = .empty;
    var quote: u8 = 0;
    var started = false;
    for (line) |ch| {
        if (quote != 0) {
            if (ch == quote) quote = 0 else try field.append(a, ch);
        } else if (ch == '\'' or ch == '"') {
            quote = ch;
            started = true;
        } else if (std.ascii.isWhitespace(ch)) {
            if (started) try argv.append(a, try field.toOwnedSlice(a));
            started = false;
        } else {
            try field.append(a, ch);
            started = true;
        }
    }
    if (quote != 0) return error.UnclosedQuote;
    if (started) try argv.append(a, try field.toOwnedSlice(a));
    return try argv.toOwnedSlice(a);
}

pub const Output = enum { notice, servers, tools, help };

pub fn run(a: Alloc, out: *Writer, mgr: ?*mcp.Manager, disabled: []const []const u8, options: cli.Options, login: ?*LoginJob, arg: []const u8, busy: bool) !Output {
    if (arg.len == 0 or std.mem.eql(u8, arg, "status")) {
        try status.write(a, out, mgr, disabled, "");
        return .servers;
    }
    if (std.mem.eql(u8, arg, "help")) {
        try out.writeAll(help_text);
        return .help;
    }
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const argv = words(arena.allocator(), arg) catch |err| switch (err) {
        error.UnclosedQuote => {
            try out.writeAll("Close the quoted argument before submitting.\n");
            return .notice;
        },
        else => return err,
    };
    if (argv.len == 0) {
        try status.write(a, out, mgr, disabled, "");
        return .servers;
    }
    if (std.mem.eql(u8, argv[0], "tools")) {
        if (argv.len != 2) {
            try out.writeAll("Use /mcp tools <server>.\n");
            return .notice;
        }
        try status.write(a, out, mgr, disabled, argv[1]);
        return .tools;
    }
    for ([_][]const u8{ "add", "remove", "login", "logout", "retry" }) |verb| if (std.mem.eql(u8, argv[0], verb)) {
        // Preserve '/mcp <server>' even for configured servers named after verbs.
        if (argv.len == 1 and hasServer(mgr, disabled, verb)) break;
        try runArgv(a, out, mgr, options, login, argv, busy);
        return .notice;
    };
    try status.write(a, out, mgr, disabled, if (argv.len == 1) argv[0] else arg);
    return .tools;
}

fn hasServer(mgr: ?*mcp.Manager, disabled: []const []const u8, name: []const u8) bool {
    if (mgr) |m| {
        if (m.findServer(name) != null) return true;
        for (m.failures) |f| if (std.mem.eql(u8, name, f.name)) return true;
    }
    for (disabled) |s| if (std.mem.eql(u8, name, s)) return true;
    return false;
}

pub fn runArgv(a: Alloc, out: *Writer, mgr: ?*mcp.Manager, options: cli.Options, login: ?*LoginJob, argv: []const []const u8, busy: bool) !void {
    if (argv.len == 0) return out.writeAll(help_text);
    const verb = argv[0];
    if (busy) return out.writeAll("Wait for the turn to finish or press Esc before changing MCP connections.\n");
    if (std.mem.eql(u8, verb, "retry")) {
        if (argv.len != 2) return out.writeAll("Use /mcp retry <server>.\n");
        const m = mgr orelse return out.writeAll("No live MCP manager in this session.\n");
        m.retry(argv[1]) catch |err| return out.print("Could not reconnect ({s}).\n", .{@errorName(err)});
        return out.writeAll("Reconnecting in the background. Use /mcp status to see the result.\n");
    }
    if (options.agent_dir == null) return out.writeAll("This command needs a Pi profile. Launch pz --pi-profile <dir> to manage its MCP configuration.\n");
    if (login) |job| if (job.thread != null) return out.writeAll("A sign-in is running. Wait for it to finish before changing the profile.\n");
    const signing_in = std.mem.eql(u8, verb, "login");
    const signing_out = std.mem.eql(u8, verb, "logout");
    var opts = options;
    var hash: [64]u8 = undefined;
    if (signing_in or signing_out) {
        if (argv.len < 2) return out.print("Use /mcp {s} <server>.\n", .{verb});
        const m = mgr orelse return out.writeAll("Select an enabled HTTP server in this session.\n");
        const srv = m.findServer(argv[1]) orelse return out.writeAll("Select an enabled HTTP server in this session.\n");
        const available = actions(m, srv.name, true);
        if (std.mem.indexOfScalar(Action, available, .login) == null) return out.writeAll("This connection does not use profile OAuth.\n");
        if (signing_in) {
            const job = login orelse return out.writeAll("Use pz mcp login <server> in your terminal to sign in.\n");
            job.start(options, argv, srv) catch |err| return out.print("Could not start sign-in ({s}).\n", .{@errorName(err)});
            return out.writeAll("Starting MCP sign-in. Complete authorization in the browser.\n");
        }
        hash = std.fmt.bytesToHex(srv.rec.identity_hash, .lower);
        opts.expected_endpoint_hash = &hash;
    }
    const edit = std.mem.eql(u8, verb, "add") or std.mem.eql(u8, verb, "remove");
    if (!edit and !std.mem.eql(u8, verb, "logout")) return out.writeAll(help_text);
    // CLI diagnostics may quote malformed --header and --env arguments.
    // Echo command categories only; none of the submitted values are needed.
    const report = cli.run(a, opts, argv) catch |err| return out.print("MCP {s} failed ({s}). Use /mcp help for command syntax.\n", .{ verb, @errorName(err) });
    defer a.free(report);
    if (signing_out and std.mem.startsWith(u8, report, "No stored credentials")) return out.writeAll("No saved credentials for this connection.\n");
    return out.writeAll(if (edit) "MCP configuration saved. Restart PZ to load the changed server list.\n" else "Saved credentials cleared. Restart PZ to close existing authenticated connections.\n");
}

test "MCP management picker maps raw names and keeps terminal labels safe" {
    const a = std.testing.allocator;
    const disabled = &.{"demo\x1b[2J"};
    const list = try rows(a, null, disabled, true);
    defer {
        for (list) |row| a.free(row);
        a.free(list);
    }
    try std.testing.expectEqualStrings("demo\u{fffd}[2J  disabled", list[0]);
    try std.testing.expectEqualStrings(disabled[0], selection(null, disabled, true, 0).?.server);
    try std.testing.expect(selection(null, disabled, true, 1).? == .add);
    try std.testing.expect(selection(null, disabled, true, 2).? == .help);
    try std.testing.expect(action(null, disabled[0], false, 0).? == .tools);
    const act = try actionRows(a, null, disabled[0], true);
    defer {
        for (act) |row| a.free(row);
        a.free(act);
    }
    try std.testing.expectEqualStrings("Remove server…", act[1]);
}

test "MCP management sign-in uses the launched extension endpoint and rejects a changed definition" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try iog.realpathAlloc(a, tmp.dir, ".");
    defer a.free(dir);
    const url = "https://ext.invalid/mcp";
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "mcp.json", .data = "{\"mcpServers\":{\"demo\":{\"url\":\"https://profile.invalid/mcp\"}}}" });
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "extension.json", .data = "{\"mcpServers\":{\"demo\":{\"url\":\"https://ext.invalid/mcp\"}}}" });
    const extension = try iog.realpathAlloc(a, tmp.dir, "extension.json");
    defer a.free(extension);
    const store = try core.mcp.auth_store.pathAlloc(a, dir);
    defer a.free(store);
    try core.mcp.auth_store.put(a, store, "demo", url, .{ .tokens = .{ .access_token = "test-credential" } });
    const hash = core.mcp.config.trustRecord(.{ .name = "demo", .url = url, .command = "" }).identity_hash;
    const arg = try std.fmt.allocPrint(a, "--expected-endpoint-hash={s}", .{std.fmt.bytesToHex(hash, .lower)});
    defer a.free(arg);
    const argv = &.{ "login", "demo", arg };
    try std.testing.expectError(error.SignInFailed, cli.run(a, .{ .agent_dir = dir, .cwd = dir }, argv));
    const result = try cli.run(a, .{ .agent_dir = dir, .cwd = dir, .extensions = &.{extension} }, argv);
    defer a.free(result);
    try std.testing.expect(std.mem.indexOf(u8, result, "Already signed in") != null);
    const profile_url = "https://profile.invalid/mcp";
    try core.mcp.auth_store.put(a, store, "demo", profile_url, .{ .tokens = .{ .access_token = "profile-fixture" } });
    const mgr = try mcp.Manager.prepareBackground(a, &.{.{ .name = "demo", .url = url, .command = "" }}, .{});
    defer mgr.deinit();
    var out: Writer.Allocating = .init(a);
    defer out.deinit();
    _ = try run(a, &out.writer, mgr, &.{}, .{ .agent_dir = dir, .cwd = dir }, null, "logout demo", false);
    {
        var unchanged = try core.mcp.auth_store.load(a, store);
        defer unchanged.deinit();
        try std.testing.expect((try unchanged.scopedStateOf("demo", profile_url)) != null);
        try std.testing.expect((try unchanged.scopedStateOf("demo", url)) != null);
    }
    const opts: cli.Options = .{ .agent_dir = dir, .cwd = dir, .extensions = &.{extension} };
    _ = try run(a, &out.writer, mgr, &.{}, opts, null, "logout demo", false);
    var after = try core.mcp.auth_store.load(a, store);
    defer after.deinit();
    try std.testing.expect((try after.scopedStateOf("demo", url)) == null);
    try std.testing.expectEqualStrings("profile-fixture", (try after.scopedStateOf("demo", profile_url)).?.tokens.?.access_token);
    _ = try run(a, &out.writer, mgr, &.{}, opts, null, "logout demo", false);
    try std.testing.expect(std.mem.endsWith(u8, out.written(), "No saved credentials for this connection.\n"));
}

test "MCP management quoted add and remove use profile config without echoing submitted values" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try iog.realpathAlloc(a, tmp.dir, ".");
    defer a.free(dir);
    const opts: cli.Options = .{ .agent_dir = dir, .cwd = dir };
    var out: Writer.Allocating = .init(a);
    defer out.deinit();
    var job: LoginJob = .{};
    defer job.deinit();
    _ = try run(a, &out.writer, null, &.{}, opts, &job, "add demo --description 'two words' --env TEST=private-fixture -- \"C:\\Program Files\\demo.exe\"", false);
    _ = try run(a, &out.writer, null, &.{}, opts, &job, "add demo --env private-fixture -- demo", false);
    _ = try run(a, &out.writer, null, &.{}, opts, &job, "remove demo", true);
    const doc = try tmp.dir.readFileAlloc(iog.get(), "mcp.json", a, .limited(1 << 20));
    defer a.free(doc);
    try std.testing.expect(std.mem.indexOf(u8, doc, "private-fixture") != null);
    try std.testing.expect(std.mem.indexOf(u8, doc, "two words") != null);
    try std.testing.expect(std.mem.indexOf(u8, doc, "C:\\\\Program Files\\\\demo.exe") != null);
    try std.testing.expect(!try removeLocal(a, opts, "demo"));
    try std.testing.expectError(error.ExternalDefinition, removeLocal(a, .{ .agent_dir = dir, .cwd = dir, .extensions = &.{"fixture.json"} }, "demo"));
    _ = try run(a, &out.writer, null, &.{}, opts, &job, "remove demo", false);
    const after = try tmp.dir.readFileAlloc(iog.get(), "mcp.json", a, .limited(1 << 20));
    defer a.free(after);
    try std.testing.expect(std.mem.indexOf(u8, after, "demo") == null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "private-fixture") == null);
    try std.testing.expect(!try job.poll(&out.writer));
}
