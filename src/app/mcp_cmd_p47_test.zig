//! P-47: `pz mcp add | remove | list | login | logout`, and MCP OAuth.
//!
//! The acceptance test is `PI140-P47-mcp-cli`; the credential rules are the
//! tests whose names carry `no-token-leak` and `token-file`. Everything runs
//! against a local stub OAuth server and a temp directory: no real `~/.pi`,
//! no real authorization server, no browser.

const std = @import("std");
const builtin = @import("builtin");
const iog = @import("iog");
const http_mock = @import("../test/http_mock.zig");
const mcp_cmd = @import("mcp_cmd.zig");
const url_codec = @import("../core/url.zig");

const testing = std.testing;
const alloc = testing.allocator;

/// The token the stub token endpoint answers with. Nothing but
/// `<agent-dir>/mcp-auth.json` may ever contain it.
const access_token = "tok-P47-access-4f1c9d";
const refresh_token = "ref-P47-refresh-77ab21";

/// The fixture: a temp directory with a home, a Pi profile and a project.
const Fixture = struct {
    tmp: testing.TmpDir,
    root: []u8,
    home: []u8,
    agent: []u8,
    project: []u8,

    fn init() !Fixture {
        var tmp = testing.tmpDir(.{});
        errdefer tmp.cleanup();
        try iog.makePath(tmp.dir, "home");
        try iog.makePath(tmp.dir, "agent");
        try iog.makePath(tmp.dir, "project");
        const root = try iog.realpathAlloc(alloc, tmp.dir, ".");
        errdefer alloc.free(root);
        const home = try std.fs.path.join(alloc, &.{ root, "home" });
        errdefer alloc.free(home);
        const agent = try std.fs.path.join(alloc, &.{ root, "agent" });
        errdefer alloc.free(agent);
        const project = try std.fs.path.join(alloc, &.{ root, "project" });
        return .{ .tmp = tmp, .root = root, .home = home, .agent = agent, .project = project };
    }

    fn deinit(self: *Fixture) void {
        alloc.free(self.project);
        alloc.free(self.agent);
        alloc.free(self.home);
        alloc.free(self.root);
        self.tmp.cleanup();
    }

    fn options(self: *const Fixture) mcp_cmd.Options {
        return .{ .home = self.home, .agent_dir = self.agent, .cwd = self.project };
    }

    fn path(self: *const Fixture, parts: []const []const u8) ![]u8 {
        var list: std.ArrayList([]const u8) = .empty;
        defer list.deinit(alloc);
        try list.append(alloc, self.root);
        try list.appendSlice(alloc, parts);
        return std.fs.path.join(alloc, list.items);
    }
};

/// The JSON body the stub serves for each step, built for the stub's port.
const StubBodies = struct {
    protected_resource: []u8,
    authorization_server: []u8,
    registration: []u8,
    token: []u8,

    fn init(port: u16, token_body: []const u8) !StubBodies {
        const origin = try std.fmt.allocPrint(alloc, "http://127.0.0.1:{d}", .{port});
        defer alloc.free(origin);
        const protected_resource = try std.fmt.allocPrint(alloc,
            \\{{"resource":"{s}/mcp","authorization_servers":["{s}"],"scopes_supported":["mcp:tools"]}}
        , .{ origin, origin });
        errdefer alloc.free(protected_resource);
        const authorization_server = try std.fmt.allocPrint(alloc,
            \\{{"issuer":"{s}","authorization_endpoint":"{s}/authorize","token_endpoint":"{s}/token","registration_endpoint":"{s}/register","response_types_supported":["code"],"code_challenge_methods_supported":["S256"],"token_endpoint_auth_methods_supported":["none"]}}
        , .{ origin, origin, origin, origin });
        errdefer alloc.free(authorization_server);
        const registration = try std.fmt.allocPrint(alloc,
            \\{{"client_id":"client-P47","redirect_uris":["http://127.0.0.1/callback"]}}
        , .{});
        errdefer alloc.free(registration);
        return .{
            .protected_resource = protected_resource,
            .authorization_server = authorization_server,
            .registration = registration,
            .token = try alloc.dupe(u8, token_body),
        };
    }

    fn deinit(self: *StubBodies) void {
        alloc.free(self.token);
        alloc.free(self.registration);
        alloc.free(self.authorization_server);
        alloc.free(self.protected_resource);
        self.* = undefined;
    }
};

fn jsonResponse(body: []const u8) http_mock.Response {
    return .{ .status = "200 OK", .headers = &.{"Content-Type: application/json"}, .body = body };
}

/// The token endpoint's answer for the browser flow.
const token_answer =
    \\{"access_token":"tok-P47-access-4f1c9d","token_type":"Bearer","expires_in":3600,"refresh_token":"ref-P47-refresh-77ab21","scope":"mcp:tools"}
;

/// The token endpoint's answer for a refresh: a new access token, and no new
/// refresh token, so the stored one is kept.
const refreshed_answer =
    \\{"access_token":"tok-P47-refreshed-8d3b","token_type":"Bearer","expires_in":3600}
;

/// The state the "browser" hook needs: the redirect the flow listens on.
const Browser = struct {
    alloc: std.mem.Allocator,
    /// Set by the hook: the authorization URL the flow printed.
    authorization_url: ?[]u8 = null,
    /// Whether the callback was delivered.
    delivered: bool = false,

    fn showUrl(ctx: ?*anyopaque, url: []const u8) anyerror!void {
        const self: *Browser = @ptrCast(@alignCast(ctx.?));
        if (self.authorization_url) |old| self.alloc.free(old);
        self.authorization_url = try self.alloc.dupe(u8, url);

        // The browser would follow the authorization endpoint's redirect;
        // this one answers the flow's own redirect URI directly, with the
        // code and the state the flow sent.
        const query = std.mem.indexOfScalar(u8, url, '?') orelse return error.NoQuery;
        const redirect = (try queryValue(self.alloc, url[query + 1 ..], "redirect_uri")) orelse return error.NoRedirect;
        defer self.alloc.free(redirect);
        const state = (try queryValue(self.alloc, url[query + 1 ..], "state")) orelse return error.NoState;
        defer self.alloc.free(state);

        // `http://127.0.0.1:<port>/callback`
        const scheme_end = std.mem.indexOf(u8, redirect, "://") orelse return error.BadRedirect;
        const rest = redirect[scheme_end + 3 ..];
        const slash = std.mem.indexOfScalar(u8, rest, '/') orelse return error.BadRedirect;
        const authority = rest[0..slash];
        const path = rest[slash..];
        const colon = std.mem.lastIndexOfScalar(u8, authority, ':') orelse return error.BadRedirect;
        const host = authority[0..colon];
        const port = std.fmt.parseInt(u16, authority[colon + 1 ..], 10) catch return error.BadRedirect;

        const request = try std.fmt.allocPrint(self.alloc, "GET {s}?code=code-P47-1&state={s} HTTP/1.1\r\nHost: {s}:{d}\r\nConnection: close\r\n\r\n", .{ path, state, host, port });
        defer self.alloc.free(request);

        // The listener is already listening, so the connection is queued and
        // the request is buffered; the flow accepts it when it waits.
        const address = try iog.net.parseIp(host, port);
        var stream = try iog.net.tcpConnectToAddress(address);
        defer stream.close(iog.get());
        var write_buf: [256]u8 = undefined;
        var writer = stream.writer(iog.get(), &write_buf);
        try writer.interface.writeAll(request);
        try writer.interface.flush();
        self.delivered = true;
    }

    fn deinit(self: *Browser) void {
        if (self.authorization_url) |url| self.alloc.free(url);
        self.* = undefined;
    }
};

/// The value of one query parameter, decoded, or null.
fn queryValue(allocator: std.mem.Allocator, query: []const u8, name: []const u8) !?[]u8 {
    var it = std.mem.splitScalar(u8, query, '&');
    while (it.next()) |pair| {
        const separator = std.mem.indexOfScalar(u8, pair, '=') orelse continue;
        if (!std.mem.eql(u8, pair[0..separator], name)) continue;
        return try url_codec.decodeQueryValue(allocator, pair[separator + 1 ..]);
    }
    return null;
}

/// The bytes of an absolute file.
fn readAbsolute(path: []const u8) ![]u8 {
    const file = try iog.openFileAbsolute(path, .{});
    defer iog.close(file);
    return iog.readFileAllocHandle(alloc, file, 4 * 1024 * 1024);
}

/// Every file under `path` whose bytes contain `needle`, as relative paths.
fn filesContaining(allocator: std.mem.Allocator, root: []const u8, needle: []const u8) ![][]u8 {
    var found: std.ArrayList([]u8) = .empty;
    errdefer {
        for (found.items) |item| allocator.free(item);
        found.deinit(allocator);
    }
    var dir = try std.Io.Dir.openDirAbsolute(iog.get(), root, .{ .iterate = true });
    defer dir.close(iog.get());
    try scanInto(allocator, dir, "", needle, &found);
    return found.toOwnedSlice(allocator);
}

fn scanInto(
    allocator: std.mem.Allocator,
    dir: std.Io.Dir,
    prefix: []const u8,
    needle: []const u8,
    found: *std.ArrayList([]u8),
) !void {
    var it = dir.iterate();
    while (it.next(iog.get()) catch null) |entry| { // cleanup: a failed iteration ends the scan
        const name = try std.fmt.allocPrint(allocator, "{s}{s}", .{ prefix, entry.name });
        switch (entry.kind) {
            .file => {
                const bytes = dir.readFileAlloc(iog.get(), entry.name, allocator, .limited(4 * 1024 * 1024)) catch {
                    allocator.free(name);
                    continue;
                };
                defer allocator.free(bytes);
                if (std.mem.indexOf(u8, bytes, needle) != null) {
                    try found.append(allocator, name);
                } else allocator.free(name);
            },
            .directory => {
                var sub = dir.openDir(iog.get(), entry.name, .{ .iterate = true }) catch {
                    allocator.free(name);
                    continue;
                };
                defer sub.close(iog.get());
                const sub_prefix = std.fmt.allocPrint(allocator, "{s}/", .{name}) catch {
                    allocator.free(name);
                    return error.OutOfMemory;
                };
                allocator.free(name);
                defer allocator.free(sub_prefix);
                try scanInto(allocator, sub, sub_prefix, needle, found);
            },
            else => allocator.free(name),
        }
    }
}

/// The single server both flows connect to, in the profile's `mcp.json`.
fn addServer(fixture: *const Fixture, port: u16) ![]u8 {
    const mcp_url = try std.fmt.allocPrint(alloc, "http://127.0.0.1:{d}/mcp", .{port});
    defer alloc.free(mcp_url);
    return mcp_cmd.run(alloc, fixture.options(), &.{ "add", "docs", "--url", mcp_url, "--description", "the docs" });
}

// ── The acceptance test ─────────────────────────────────────────────────

test "PI140-P47-mcp-cli" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const options = fixture.options();

    // 1. The five sub-commands exist: each one is dispatched, not printed as
    //    usage, and each one needs the agent directory (pz never resolves the
    //    real ~/.pi).
    for ([_][]const u8{ "add", "remove", "login", "logout" }) |command| {
        try testing.expectError(error.ProfileRequired, mcp_cmd.run(alloc, .{}, &.{ command, "docs" }));
    }
    const usage = try mcp_cmd.run(alloc, options, &.{});
    defer alloc.free(usage);
    for ([_][]const u8{ "add", "remove", "list", "login", "logout" }) |command| {
        const needle = try std.fmt.allocPrint(alloc, "pz mcp {s} ", .{command});
        defer alloc.free(needle);
        try testing.expect(std.mem.indexOf(u8, usage, needle) != null);
    }

    // 2. `add` writes the server into the global `mcp.json` in Pi's shape,
    //    and `-l` into the project one.
    const added = try mcp_cmd.run(alloc, options, &.{ "add", "docs", "--url", "https://docs.example.test/mcp" });
    defer alloc.free(added);
    try testing.expect(std.mem.indexOf(u8, added, "Added global MCP server \"docs\"") != null);

    const global_path = try fixture.path(&.{ "agent", "mcp.json" });
    defer alloc.free(global_path);
    const global_raw = try readAbsolute(global_path);
    defer alloc.free(global_raw);
    const global_doc = try std.json.parseFromSlice(std.json.Value, alloc, global_raw, .{});
    defer global_doc.deinit();
    const global_entry = global_doc.value.object.get("mcpServers").?.object.get("docs").?.object;
    try testing.expectEqualStrings("https://docs.example.test/mcp", global_entry.get("url").?.string);

    const local = try mcp_cmd.run(alloc, options, &.{ "add", "local-only", "--url", "https://local.test/mcp", "-l" });
    defer alloc.free(local);
    const project_path = try fixture.path(&.{ "project", ".pi", "mcp.json" });
    defer alloc.free(project_path);
    const project_raw = try readAbsolute(project_path);
    defer alloc.free(project_raw);
    const project_doc = try std.json.parseFromSlice(std.json.Value, alloc, project_raw, .{});
    defer project_doc.deinit();
    try testing.expect(project_doc.value.object.get("mcpServers").?.object.get("local-only") != null);

    // `list` reports it.
    const listed = try mcp_cmd.run(alloc, options, &.{"list"});
    defer alloc.free(listed);
    try testing.expect(std.mem.indexOf(u8, listed, "docs: needs-auth") != null);

    // 3. `login` stores a token in the profile's `mcp-auth.json`; `logout`
    //    removes it.
    //
    // The stub OAuth server: protected resource metadata, authorization
    // server metadata, a client registration and the token exchange.
    var stub = try startStub();
    defer stub.deinit();

    // The server definition points at the stub's URL, so discovery and the
    // token request land there.
    const mcp_url = try std.fmt.allocPrint(alloc, "http://127.0.0.1:{d}/mcp", .{stub.port()});
    defer alloc.free(mcp_url);
    const replaced = try mcp_cmd.run(alloc, options, &.{ "add", "docs", "--url", mcp_url });
    defer alloc.free(replaced);

    var bodies = try StubBodies.init(stub.port(), token_answer);
    defer bodies.deinit();
    stub.setBodies(&bodies);
    const thread = try stub.server.spawn();

    var browser: Browser = .{ .alloc = alloc };
    defer browser.deinit();
    var login_options = options;
    login_options.show_url = Browser.showUrl;
    login_options.ctx = &browser;
    login_options.default_login_timeout_ms = 15_000;

    const login_text = try mcp_cmd.run(alloc, login_options, &.{ "login", "docs" });
    defer alloc.free(login_text);
    try stub.server.join(thread);
    try testing.expect(browser.delivered);
    try testing.expect(std.mem.indexOf(u8, login_text, "Signed in to MCP server \"docs\"") != null);
    // The report shows the authorization URL, which carries the challenge and
    // the state, and never the token.
    try testing.expect(std.mem.indexOf(u8, login_text, "code_challenge=") != null);
    try testing.expect(std.mem.indexOf(u8, login_text, access_token) == null);

    // The flow walked Pi's steps in Pi's order: the protected resource
    // metadata, the authorization server metadata, the client registration
    // and the token request.
    try testing.expectEqual(@as(usize, 4), stub.server.requestCount());
    try testing.expect(std.mem.startsWith(u8, stub.server.request(0), "GET /.well-known/oauth-protected-resource/mcp"));
    try testing.expect(std.mem.startsWith(u8, stub.server.request(1), "GET /.well-known/oauth-authorization-server"));
    try testing.expect(std.mem.startsWith(u8, stub.server.request(2), "POST /register"));
    try testing.expect(std.mem.startsWith(u8, stub.server.request(3), "POST /token"));

    // The token file: `<agent-dir>/mcp-auth.json`, keyed by Pi's
    // `<namespace>|<url>`, holding the stub's token.
    const auth_path = try fixture.path(&.{ "agent", "mcp-auth.json" });
    defer alloc.free(auth_path);
    const auth_raw = try readAbsolute(auth_path);
    defer alloc.free(auth_raw);
    const auth_doc = try std.json.parseFromSlice(std.json.Value, alloc, auth_raw, .{});
    defer auth_doc.deinit();
    const key = try std.fmt.allocPrint(alloc, "mcp__docs|{s}", .{mcp_url});
    defer alloc.free(key);
    const stored = auth_doc.value.object.get(key) orelse return error.NoStoredToken;
    try testing.expectEqualStrings(access_token, stored.object.get("tokens").?.object.get("access_token").?.string);
    try testing.expectEqualStrings(refresh_token, stored.object.get("tokens").?.object.get("refresh_token").?.string);
    try testing.expectEqualStrings("client-P47", stored.object.get("clientInformation").?.object.get("client_id").?.string);
    try testing.expect(stored.object.get("tokensExpireAt").?.integer != 0);

    // `list` now knows the server is signed in.
    const listed_after = try mcp_cmd.run(alloc, options, &.{"list"});
    defer alloc.free(listed_after);
    try testing.expect(std.mem.indexOf(u8, listed_after, "docs: configured") != null);

    const logged_out = try mcp_cmd.run(alloc, options, &.{ "logout", "docs" });
    defer alloc.free(logged_out);
    try testing.expect(std.mem.indexOf(u8, logged_out, "Signed out of MCP server \"docs\"") != null);

    const after_logout = try readAbsolute(auth_path);
    defer alloc.free(after_logout);
    const after_doc = try std.json.parseFromSlice(std.json.Value, alloc, after_logout, .{});
    defer after_doc.deinit();
    try testing.expect(after_doc.value.object.get(key) == null);

    // `remove` takes the server out of the file it was written to.
    const removed = try mcp_cmd.run(alloc, options, &.{ "remove", "docs" });
    defer alloc.free(removed);
    try testing.expect(std.mem.indexOf(u8, removed, "Removed global MCP server \"docs\"") != null);
}

/// Start a stub OAuth server on a free port. `initSeq` answers the requests
/// in order and records each one, so the test can assert the shape of the
/// registration and the token request.
const Stub = struct {
    server: http_mock.Server,
    responses: [4]http_mock.Response = undefined,

    fn deinit(self: *Stub) void {
        self.server.deinit();
    }

    fn port(self: *const Stub) u16 {
        return self.server.port();
    }

    fn setBodies(self: *Stub, bodies: *const StubBodies) void {
        self.responses = .{
            jsonResponse(bodies.protected_resource),
            jsonResponse(bodies.authorization_server),
            jsonResponse(bodies.registration),
            jsonResponse(bodies.token),
        };
        self.server.resps = &self.responses;
    }

    fn spawn(self: *Stub) !std.Thread {
        return self.server.spawn();
    }
};

fn startStub() !Stub {
    // The real sequence is set by `setBodies` before the server is spawned;
    // `initSeq` only needs a non-empty list to start with.
    const placeholder = [_]http_mock.Response{ .{}, .{}, .{}, .{} };
    return .{ .server = try http_mock.Server.initSeq(alloc, &placeholder) };
}

// ── The credential rules ────────────────────────────────────────────────

test "PI140-P47-mcp-cli-no-token-leak" {
    // The token may appear in exactly one place: the profile's
    // `mcp-auth.json`. Not in the report, not in an error, not in a session
    // file, not in anything else the run could write.
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const options = fixture.options();

    // A session directory with a session file in it, so the scan has one to
    // find: a login runs outside a session, and must not write into one.
    try iog.makePath(fixture.tmp.dir, "agent/sessions/--project--");
    const session_rel = "agent/sessions/--project--/2026-11-02T10-00-00-000Z_p47.jsonl";
    const session_path = try fixture.path(&.{session_rel});
    defer alloc.free(session_path);
    {
        const file = try iog.createFileAbsolute(session_path, .{ .truncate = true });
        defer iog.close(file);
        try iog.fileWriteAll(file, "{\"type\":\"session\",\"version\":3}\n");
    }

    var stub = try startStub();
    defer stub.deinit();
    var bodies = try StubBodies.init(stub.port(), token_answer);
    defer bodies.deinit();
    stub.setBodies(&bodies);
    const thread = try stub.server.spawn();

    const mcp_url = try std.fmt.allocPrint(alloc, "http://127.0.0.1:{d}/mcp", .{stub.port()});
    defer alloc.free(mcp_url);
    const added = try mcp_cmd.run(alloc, options, &.{ "add", "docs", "--url", mcp_url });
    defer alloc.free(added);

    var browser: Browser = .{ .alloc = alloc };
    defer browser.deinit();
    var login_options = options;
    login_options.show_url = Browser.showUrl;
    login_options.ctx = &browser;
    login_options.default_login_timeout_ms = 15_000;

    const stdout_text = try mcp_cmd.run(alloc, login_options, &.{ "login", "docs" });
    defer alloc.free(stdout_text);
    try stub.server.join(thread);
    // The error channel is empty on success; it is scanned all the same.
    const stderr_text = mcp_cmd.lastErrorText();
    try testing.expectEqualStrings("", stderr_text);

    // Nothing the command printed carries the token, or the refresh token.
    try testing.expect(std.mem.indexOf(u8, stdout_text, access_token) == null);
    try testing.expect(std.mem.indexOf(u8, stdout_text, refresh_token) == null);
    try testing.expect(std.mem.indexOf(u8, stderr_text, access_token) == null);

    // Neither does the session file, and neither does anything else in the
    // tree.
    const session_bytes = try readAbsolute(session_path);
    defer alloc.free(session_bytes);
    try testing.expect(std.mem.indexOf(u8, session_bytes, access_token) == null);

    for ([_][]const u8{ access_token, refresh_token }) |secret| {
        const hits = try filesContaining(alloc, fixture.root, secret);
        defer {
            for (hits) |hit| alloc.free(hit);
            alloc.free(hits);
        }
        try testing.expectEqual(@as(usize, 1), hits.len);
        try testing.expect(std.mem.endsWith(u8, hits[0], "agent/mcp-auth.json"));
    }
}

test "PI140-P47-mcp-cli-token-file-is-owner-only" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const options = fixture.options();

    var stub = try startStub();
    defer stub.deinit();
    var bodies = try StubBodies.init(stub.port(), token_answer);
    defer bodies.deinit();
    stub.setBodies(&bodies);
    const thread = try stub.server.spawn();

    const mcp_url = try std.fmt.allocPrint(alloc, "http://127.0.0.1:{d}/mcp", .{stub.port()});
    defer alloc.free(mcp_url);
    const added = try mcp_cmd.run(alloc, options, &.{ "add", "docs", "--url", mcp_url });
    defer alloc.free(added);

    var browser: Browser = .{ .alloc = alloc };
    defer browser.deinit();
    var login_options = options;
    login_options.show_url = Browser.showUrl;
    login_options.ctx = &browser;
    login_options.default_login_timeout_ms = 15_000;
    const login_text = try mcp_cmd.run(alloc, login_options, &.{ "login", "docs" });
    defer alloc.free(login_text);
    try stub.server.join(thread);

    const auth_path = try fixture.path(&.{ "agent", "mcp-auth.json" });
    defer alloc.free(auth_path);
    var dir = try std.Io.Dir.openDirAbsolute(iog.get(), fixture.agent, .{});
    defer dir.close(iog.get());
    const st = try dir.statFile(iog.get(), "mcp-auth.json", .{});
    try testing.expectEqual(@as(u32, 0o600), @as(u32, @intCast(@backingInt(st.permissions))) & 0o777);
}

test "PI140-P47-mcp-cli-refresh-uses-the-stored-grant" {
    // An expired access token with a stored refresh token is refreshed
    // instead of sending the user to the browser: discovery (2 requests) and
    // the token endpoint (1), and the new token replaces the old one in
    // `mcp-auth.json` while the refresh token is kept (RFC 6749 section 6).
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const options = fixture.options();

    var stub = try startStub();
    defer stub.deinit();

    const mcp_url = try std.fmt.allocPrint(alloc, "http://127.0.0.1:{d}/mcp", .{stub.port()});
    defer alloc.free(mcp_url);
    const added = try mcp_cmd.run(alloc, options, &.{ "add", "docs", "--url", mcp_url });
    defer alloc.free(added);

    // The stored state: an access token that expired an hour ago, the refresh
    // token, and the registration that goes with them.
    const auth_path = try fixture.path(&.{ "agent", "mcp-auth.json" });
    defer alloc.free(auth_path);
    const expired = try std.fmt.allocPrint(alloc,
        \\{{"mcp__docs|{s}":{{"clientInformation":{{"client_id":"client-P47"}},"tokens":{{"access_token":"old-token","token_type":"Bearer","refresh_token":"{s}"}},"tokensExpireAt":1000}}}}
    , .{ mcp_url, refresh_token });
    defer alloc.free(expired);
    {
        const file = try iog.createFileAbsolute(auth_path, .{ .truncate = true });
        defer iog.close(file);
        try iog.fileWriteAll(file, expired);
    }

    // The stub: discovery, then the refresh answer.
    var bodies = try StubBodies.init(stub.port(), token_answer);
    defer bodies.deinit();
    const responses = [_]http_mock.Response{
        jsonResponse(bodies.protected_resource),
        jsonResponse(bodies.authorization_server),
        jsonResponse(refreshed_answer),
    };
    stub.server.resps = &responses;
    const thread = try stub.server.spawn();

    var browser: Browser = .{ .alloc = alloc };
    defer browser.deinit();
    var login_options = options;
    login_options.show_url = Browser.showUrl;
    login_options.ctx = &browser;
    login_options.default_login_timeout_ms = 15_000;

    const text = try mcp_cmd.run(alloc, login_options, &.{ "login", "docs" });
    defer alloc.free(text);
    try stub.server.join(thread);
    try testing.expect(std.mem.indexOf(u8, text, "Refreshed the credentials of MCP server \"docs\"") != null);
    // No browser was involved: the refresh kept the grant.
    try testing.expect(!browser.delivered);

    const raw = try readAbsolute(auth_path);
    defer alloc.free(raw);
    const doc = try std.json.parseFromSlice(std.json.Value, alloc, raw, .{});
    defer doc.deinit();
    const key = try std.fmt.allocPrint(alloc, "mcp__docs|{s}", .{mcp_url});
    defer alloc.free(key);
    const state = doc.value.object.get(key).?.object;
    try testing.expectEqualStrings("tok-P47-refreshed-8d3b", state.get("tokens").?.object.get("access_token").?.string);
    try testing.expectEqualStrings(refresh_token, state.get("tokens").?.object.get("refresh_token").?.string);

    // The flow made exactly three requests — discovery twice, then the token
    // endpoint with the refresh grant — and never opened a browser.
    try testing.expectEqual(@as(usize, 3), stub.server.requestCount());
    try testing.expect(std.mem.startsWith(u8, stub.server.request(2), "POST /token"));
    // No new token was printed.
    try testing.expect(std.mem.indexOf(u8, text, "tok-P47-refreshed-8d3b") == null);
}

test "PI140-P47-mcp-cli-login-is-already-signed-in" {
    // A stored token that is still valid sends no request at all: no stub is
    // running here, so a request would fail.
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const options = fixture.options();

    const mcp_url = "https://docs.example.test/mcp";
    const added = try mcp_cmd.run(alloc, options, &.{ "add", "docs", "--url", mcp_url });
    defer alloc.free(added);

    const auth_path = try fixture.path(&.{ "agent", "mcp-auth.json" });
    defer alloc.free(auth_path);
    const valid = try std.fmt.allocPrint(alloc,
        \\{{"mcp__docs|{s}":{{"tokens":{{"access_token":"{s}"}},"tokensExpireAt":{d}}}}}
    , .{ mcp_url, access_token, iog.unixMilli() + 3_600_000 });
    defer alloc.free(valid);
    {
        const file = try iog.createFileAbsolute(auth_path, .{ .truncate = true });
        defer iog.close(file);
        try iog.fileWriteAll(file, valid);
    }

    const text = try mcp_cmd.run(alloc, options, &.{ "login", "docs" });
    defer alloc.free(text);
    try testing.expect(std.mem.indexOf(u8, text, "Already signed in to MCP server \"docs\"") != null);
    try testing.expect(std.mem.indexOf(u8, text, access_token) == null);
}

test "PI140-P47-mcp-cli-login-reports-a-dead-discovery" {
    // No stub answers: the sign-in fails with a message, and the message
    // names the server and never a token.
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const options = fixture.options();

    // A port that is closed: the request fails at once.
    var stub = try startStub();
    const port = stub.port();
    stub.deinit();

    const mcp_url = try std.fmt.allocPrint(alloc, "http://127.0.0.1:{d}/mcp", .{port});
    defer alloc.free(mcp_url);
    const added = try mcp_cmd.run(alloc, options, &.{ "add", "docs", "--url", mcp_url });
    defer alloc.free(added);

    var login_options = options;
    login_options.default_login_timeout_ms = 5_000;
    try testing.expectError(error.SignInFailed, mcp_cmd.run(alloc, login_options, &.{ "login", "docs" }));
    const text = mcp_cmd.lastErrorText();
    try testing.expect(std.mem.indexOf(u8, text, "Sign-in to MCP server \"docs\" failed") != null);
    try testing.expect(std.mem.indexOf(u8, text, access_token) == null);
}
