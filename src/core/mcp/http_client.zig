//! MCP client over streamable HTTP.
//!
//! Same protocol as the stdio client (`jsonrpc.zig`), different transport:
//! the server is named by a URL, and every message is one HTTP POST that
//! carries one JSON-RPC message. A server definition says which it is:
//! `command` means stdio, `url` means HTTP.
//!
//! - The request is a POST to the configured endpoint with
//!   `Content-Type: application/json` and
//!   `Accept: application/json, text/event-stream`. A server that can answer
//!   with JSON does; one that only speaks event streams answers with those.
//!   Both answers are accepted here.
//! - The bearer token, when the server definition names one, is sent as
//!   `Authorization: Bearer <token>`. It is read from a file (`token_file`)
//!   or from an environment variable (`token_env`), trimmed, and checked to
//!   be visible ASCII: a token with a CR or an LF in it could inject a
//!   header. The token is never logged and never written anywhere.
//! - `initialize` hands out a session id; every later request carries it as
//!   `Mcp-Session-Id`.
//! - Redirects are not followed: a redirect could hand the bearer token to
//!   another host.
//! - The endpoint can be derived from a base URL, or taken from the
//!   environment. The endpoint that is actually used is also the trust
//!   anchor of the server, so a server that moves loses its approvals.
//!
//! Fail closed: a non-2xx answer, a body that is not a JSON-RPC message for
//! the request that was sent, a protocol version pz does not speak, and a
//! token file that cannot be read all fail the server. A server that failed
//! publishes no tools at all, never a partial list.

const std = @import("std");
const hubnames = @import("../names.zig");
const workflow = @import("../hub/workflow.zig");
const iog = @import("iog");
const jsonrpc = @import("jsonrpc.zig");
const config = @import("config.zig");
const client = @import("client.zig");
const resources = @import("resources.zig");
const hub = @import("../providers/hub.zig");
const tools_call = @import("../tools.zig");

/// Largest response body accepted.
pub const max_body_bytes: usize = 16 * 1024 * 1024;
/// Upper bound on tools/list pages, so a server cannot page forever.
pub const max_list_pages: usize = 256;
/// Longest token file accepted.
pub const max_token_bytes: usize = 4096;
/// What the client accepts in return.
pub const accept_value = "application/json, text/event-stream";
/// The marker that ends an event stream.
pub const done_marker = "[DONE]";

pub const HubOptions = struct {
    connection: hub.Connection,
    /// Callback context is borrowed and must outlive the client. Connection
    /// strings, headers and credential references are copied by the client.
    reader: hub.SecretReader,
};

pub const Options = struct {
    /// Pi's selected profile, for OAuth credentials scoped to this server and URL.
    agent_dir: ?[]const u8 = null,
    /// Environment the token variable is read from. Null reads the process
    /// environment.
    parent_env: ?*const std.process.Environ.Map = null,
    hub: ?HubOptions = null,
};

const OwnedHub = struct {
    arena: std.heap.ArenaAllocator,
    connection: hub.Connection,
    reader: hub.SecretReader,
    header_buf: []std.http.Header,

    fn init(alloc: std.mem.Allocator, options: HubOptions) !OwnedHub {
        var arena = std.heap.ArenaAllocator.init(alloc);
        errdefer arena.deinit();
        const ar = arena.allocator();
        var connection = options.connection;
        connection.base_url = try ar.dupe(u8, connection.base_url);
        connection.mcp_url = try ar.dupe(u8, connection.mcp_url);
        connection.origin = try ar.dupe(u8, connection.origin);
        connection.mcp_origin = try ar.dupe(u8, connection.mcp_origin);
        connection.refresh_url = try ar.dupe(u8, connection.refresh_url);
        connection.credential = switch (connection.credential) {
            .file => |value| .{ .file = try ar.dupe(u8, value) },
            .environment => |value| .{ .environment = try ar.dupe(u8, value) },
            .automatic_local => |value| .{ .automatic_local = try ar.dupe(u8, value) },
            .literal => |value| .{ .literal = try ar.dupe(u8, value) },
        };
        const headers = try ar.alloc(hub.Header, connection.headers.len);
        for (connection.headers, headers) |source, *destination| destination.* = .{
            .name = try ar.dupe(u8, source.name),
            .value = try ar.dupe(u8, source.value),
        };
        connection.headers = headers;
        const header_buf = try ar.alloc(std.http.Header, 5 + headers.len);
        return .{ .arena = arena, .connection = connection, .reader = options.reader, .header_buf = header_buf };
    }
};

pub const Client = struct {
    alloc: std.mem.Allocator,
    startup_cancel: ?*tools_call.CancelSrc = null,
    http: std.http.Client,
    /// The endpoint every request is posted to.
    url: []u8,
    /// "Bearer <token>", ready for the Authorization header. Null when the
    /// server definition names no token.
    auth: ?[]u8 = null,
    prepared_hub: ?OwnedHub = null,
    shared_lease: ?@import("shared_host.zig").Lease = null,
    /// Configured reserved route, independent of initialize's serverInfo.name.
    workflow_route: bool = false,
    /// Session id the server handed out on initialize.
    session_id: ?[]u8 = null,
    /// The protocol version the server agreed to.
    protocol: ?[]u8 = null,
    timeout_ms: u64,
    /// Interrupted requests invalidate this client. close() still owns cleanup.
    closed: bool = false,
    next_id: i64 = 1,
    /// Number of JSON-RPC requests sent to the server. A refused tool call
    /// must not change this: it is the proof that nothing was asked of the
    /// server.
    requests_sent: u64 = 0,
    /// serverInfo.name from the initialize reply, owned by `alloc`.
    server_name: ?[]u8 = null,
    /// The server's `instructions` from the initialize reply, owned by `alloc`.
    instructions: ?[]u8 = null,
    /// `client.serverCapabilities?.resources !== undefined`: whether the server has resources,
    /// which is what makes the resource tools reach it.
    has_resources: bool = false,

    /// Opens the connection and runs the initialize handshake. The returned
    /// client must be closed. On any error the client is closed first.
    pub fn start(alloc: std.mem.Allocator, server: config.ServerConfig, opts: Options) !*Client {
        const self = try open(alloc, server, opts);
        errdefer self.close();
        try self.connect();
        return self;
    }

    /// UXJ-13 phase one: every piece of route metadata, and no network socket.
    /// `connect` opens the connection.
    pub fn open(alloc: std.mem.Allocator, server: config.ServerConfig, opts: Options) !*Client {
        return prepare(alloc, server, opts);
    }

    /// Keep the original server definition and trust record in the manager.
    /// Only the transport receives the private localhost credential and job handle.
    pub fn openShared(alloc: std.mem.Allocator, server: config.ServerConfig, lease: @import("shared_host.zig").Lease) !*Client {
        const self = try open(alloc, .{ .name = server.name, .command = "", .url = lease.url, .timeout_ms = server.timeout_ms }, .{});
        errdefer self.close();
        self.auth = try std.fmt.allocPrint(alloc, "Bearer {s}", .{lease.token});
        self.shared_lease = lease;
        return self;
    }

    /// UXJ-13 phase two: the initialize handshake, on any thread.
    pub fn connect(self: *Client) !void {
        try self.handshake();
    }

    /// Prepare all retained route metadata without opening a network socket.
    fn prepare(alloc: std.mem.Allocator, server: config.ServerConfig, opts: Options) !*Client {
        if (!server.enabled) return error.ServerDisabled;

        const self = try alloc.create(Client);
        self.* = .{
            .alloc = alloc,
            .http = std.http.Client{ .allocator = alloc, .io = iog.get() },
            .url = "",
            .timeout_ms = config.default_timeout_ms,
            .workflow_route = opts.hub != null and hubnames.isHub(server.name),
        };
        errdefer self.close();

        // A null `now` makes the client rescan the system root certificates
        // on the next request; setting a timestamp says the bundle is the
        // authority. Mirrors app/tls.zig.
        self.http.now = iog.nowTs();

        self.url = try resolveEndpoint(alloc, server, opts);
        if (opts.hub) |prepared| {
            self.prepared_hub = try OwnedHub.init(alloc, prepared);
            self.timeout_ms = prepared.connection.timeout_ms;
        } else {
            self.timeout_ms = try resolveTimeout(alloc, server, opts);
            var resolved_server = server;
            resolved_server.url = self.url;
            if (try resolveToken(alloc, resolved_server, opts)) |token| {
                defer {
                    std.crypto.secureZero(u8, token);
                    alloc.free(token);
                }
                self.auth = try std.fmt.allocPrint(alloc, "Bearer {s}", .{token});
            }
        }
        return self;
    }

    /// Lists every tool, following nextCursor page by page.
    pub fn listTools(self: *Client, alloc: std.mem.Allocator) !client.ListOutcome {
        var arena = std.heap.ArenaAllocator.init(self.alloc);
        defer arena.deinit();
        const aa = arena.allocator();

        var tools = std.ArrayList(client.Tool).empty;
        errdefer {
            for (tools.items) |tool| client.freeToolFields(alloc, tool);
            tools.deinit(alloc);
        }
        var cursor: ?[]const u8 = null;
        var pages: usize = 0;
        while (true) {
            if (pages == max_list_pages) return error.TooManyPages;
            pages += 1;
            const params: ?std.json.Value = if (cursor) |c| try client.toValue(aa, .{ .cursor = c }) else null;
            var reply = try self.request("tools/list", params, .{});
            defer reply.deinit();
            const result = switch (reply.message.response.payload) {
                .result => |v| v,
                .err => |e| {
                    const message = try alloc.dupe(u8, e.message);
                    for (tools.items) |tool| client.freeToolFields(alloc, tool);
                    tools.deinit(alloc);
                    return client.ListOutcome{ .rpc_error = .{ .code = e.code, .message = message } };
                },
            };
            const list = client.objectField(result, "tools") orelse return error.MalformedResponse;
            if (list != .array) return error.MalformedResponse;
            for (list.array.items) |item| {
                const tool = try client.parseTool(alloc, item);
                tools.append(alloc, tool) catch |err| {
                    client.freeToolFields(alloc, tool);
                    return err;
                };
            }
            const next = client.stringField(result, "nextCursor") orelse break;
            if (next.len == 0) break;
            cursor = try aa.dupe(u8, next);
        }
        return client.ListOutcome{ .tools = try tools.toOwnedSlice(alloc) };
    }

    /// `resources/list` for one page: `cursor` continues a listing, null lists the first page.
    pub fn resourcesPage(self: *Client, alloc: std.mem.Allocator, cursor: ?[]const u8) !resources.Page {
        return self.page(alloc, "resources/list", resources.resources_key, cursor);
    }

    /// `resources/templates/list` for one page.
    pub fn resourceTemplatesPage(self: *Client, alloc: std.mem.Allocator, cursor: ?[]const u8) !resources.Page {
        return self.page(alloc, "resources/templates/list", resources.resource_templates_key, cursor);
    }

    /// `resources/read`: the `contents` array as compact JSON.
    pub fn readResource(self: *Client, alloc: std.mem.Allocator, uri: []const u8) ![]u8 {
        if (self.closed) return error.ClientClosed;
        var arena = std.heap.ArenaAllocator.init(self.alloc);
        defer arena.deinit();
        const aa = arena.allocator();
        var reply = try self.request("resources/read", try resources.readParams(aa, uri), .{});
        defer reply.deinit();
        return switch (reply.message.response.payload) {
            .result => |v| resources.contentsJson(alloc, v),
            .err => error.RpcError,
        };
    }

    /// One paged listing request. A JSON-RPC error is `error.RpcError`; the caller names the
    /// server.
    fn page(self: *Client, alloc: std.mem.Allocator, method: []const u8, list_key: []const u8, cursor: ?[]const u8) !resources.Page {
        if (self.closed) return error.ClientClosed;
        var arena = std.heap.ArenaAllocator.init(self.alloc);
        defer arena.deinit();
        const aa = arena.allocator();
        var reply = try self.request(method, try resources.pageParams(aa, cursor), .{});
        defer reply.deinit();
        return switch (reply.message.response.payload) {
            .result => |v| resources.pageJson(alloc, v, list_key),
            .err => error.RpcError,
        };
    }

    fn resultMode(self: *const Client, name: []const u8) client.ResultMode {        return if (self.workflow_route and self.prepared_hub != null and workflow.fromRemote(name) != null)
            .hub_workflow
        else
            .generic;
    }

    /// tools/call. `arguments` should be a JSON object; null sends an empty
    /// object.
    pub fn callTool(self: *Client, alloc: std.mem.Allocator, name: []const u8, arguments: ?std.json.Value, options: client.CallOptions) !client.CallOutcome {
        const cancel = options.cancel;
        if (cancel) |source| if (source.isCanceled()) return error.Canceled;
        try iog.get().checkCancel();
        if (self.closed) return error.ClientClosed;
        try self.validateOptions(options);
        var arena = std.heap.ArenaAllocator.init(self.alloc);
        defer arena.deinit();
        const aa = arena.allocator();

        const args: std.json.Value = if (arguments) |a| a else try client.toValue(aa, EmptyObject{});
        var params = try client.toValue(aa, .{ .name = name, .arguments = args });
        if (options.hub_activity) |activity| {
            var owned_activity = try client.toValue(aa, activity);
            try owned_activity.object.put(aa, "client_request_id", .{ .string = options.request_id.? });
            const meta = try client.toValue(aa, .{ .hub_activity = owned_activity });
            try params.object.put(aa, "_meta", meta);
        }
        var reply = try self.request("tools/call", params, options);
        defer reply.deinit();
        const outcome: client.CallOutcome = switch (reply.message.response.payload) {
            .result => |v| .{ .ok = try client.parseCallResult(alloc, v, self.resultMode(name)) },
            .err => |e| .{ .rpc_error = .{ .code = e.code, .message = try alloc.dupe(u8, e.message) } },
        };
        errdefer outcome.deinit(alloc);
        iog.get().checkCancel() catch |err| {
            self.closed = true;
            return err;
        };
        if (cancel) |source| if (source.isCanceled()) {
            self.closed = true;
            return error.Canceled;
        };
        return outcome;
    }

    /// Closes the connection and frees the client, which must not be used
    /// afterwards. Cleanup cannot propagate errors.
    pub fn close(self: *Client) void {
        if (self.shared_lease != null and self.session_id != null and !self.closed) {
            // Release this protocol session while other PZ clients continue using
            // the process. Unreachable peers cannot hold shutdown indefinitely.
            _ = self.exchange(.DELETE, &.{}, null, .{ .timeout_ms = 150 }) catch |err| {
                std.log.debug("mcp: closing shared session: {s}", .{@errorName(err)});
            };
        }
        self.http.deinit();
        if (self.shared_lease) |*lease| lease.deinit();
        if (self.url.len != 0) self.alloc.free(self.url);
        if (self.auth) |a| {
            std.crypto.secureZero(u8, a);
            self.alloc.free(a);
        }
        if (self.prepared_hub) |*prepared| {
            switch (prepared.connection.credential) {
                .literal => |bytes| std.crypto.secureZero(u8, @constCast(bytes)),
                else => {},
            }
            prepared.arena.deinit();
        }
        if (self.session_id) |s| self.alloc.free(s);
        if (self.protocol) |p| self.alloc.free(p);
        if (self.server_name) |n| self.alloc.free(n);
        if (self.instructions) |text| self.alloc.free(text);
        self.alloc.destroy(self);
    }

    fn handshake(self: *Client) !void {
        var arena = std.heap.ArenaAllocator.init(self.alloc);
        defer arena.deinit();
        const aa = arena.allocator();

        const params = try client.toValue(aa, .{
            .protocolVersion = client.protocol_version,
            .capabilities = EmptyObject{},
            .clientInfo = .{ .name = client.client_name, .version = client.client_version },
        });
        var reply = try self.request("initialize", params, .{});
        defer reply.deinit();
        const result = switch (reply.message.response.payload) {
            .result => |v| v,
            .err => return error.InitializeRejected,
        };
        const version = client.stringField(result, "protocolVersion") orelse return error.MalformedResponse;
        if (!client.isSupportedVersion(version)) return error.UnsupportedProtocolVersion;
        self.protocol = try self.alloc.dupe(u8, version);
        if (client.objectField(result, "serverInfo")) |info| {
            if (client.stringField(info, "name")) |name| self.server_name = try self.alloc.dupe(u8, name);
        }
        if (client.stringField(result, "instructions")) |instructions| self.instructions = try self.alloc.dupe(u8, instructions);
        if (client.objectField(result, "capabilities")) |capabilities| {
            self.has_resources = client.objectField(capabilities, "resources") != null;
        }
        // The notification that completes the handshake. A server answers it
        // with 202 and an empty body; only a non-2xx answer fails.
        try self.notify("notifications/initialized", null);
    }

    /// Reject invalid options before credentials, counters or network activity.
    fn validateOptions(self: *const Client, options: client.CallOptions) !void {
        if (options.timeout_ms) |timeout| {
            if (timeout == 0 or timeout > std.math.maxInt(i64)) return error.InvalidCallOptions;
        }
        if (options.request_id) |id| if (id.len == 0) return error.InvalidCallOptions;
        if (options.hub_activity) |activity| {
            if (self.prepared_hub == null or options.request_id == null or activity != .object)
                return error.InvalidCallOptions;
        }
    }

    /// Sends one request and waits for its reply.
    fn request(self: *Client, method: []const u8, params: ?std.json.Value, options: client.CallOptions) !jsonrpc.Parsed {
        const cancel = options.cancel;
        if (cancel) |source| if (source.isCanceled()) return error.Canceled;
        try iog.get().checkCancel();
        if (self.closed) return error.ClientClosed;
        try self.validateOptions(options);
        var arena = std.heap.ArenaAllocator.init(self.alloc);
        defer arena.deinit();
        const id: jsonrpc.Id = if (options.request_id) |value|
            .{ .string = try arena.allocator().dupe(u8, value) }
        else blk: {
            const integer = self.next_id;
            self.next_id += 1;
            break :blk .{ .integer = integer };
        };
        const framed = try jsonrpc.buildRequest(arena.allocator(), id, method, params);
        self.requests_sent += 1;
        const maybe = try self.exchange(.POST, framed, id, options);
        return maybe orelse error.NoReply;
    }

    /// Sends one notification. No reply is expected.
    fn notify(self: *Client, method: []const u8, params: ?std.json.Value) !void {
        var arena = std.heap.ArenaAllocator.init(self.alloc);
        defer arena.deinit();
        const framed = try jsonrpc.buildNotification(arena.allocator(), method, params);
        _ = try self.exchange(.POST, framed, null, .{});
    }

    /// Prepare replacement credentials atomically, retaining usable old auth
    /// when the injected reader or an allocation fails.
    fn refreshHubAuth(self: *Client) !void {
        if (self.prepared_hub) |prepared| {
            // Recheck the real target before invoking the injected reader on
            // every request, including the initialized notification.
            var secret = try hub.resolveToken(self.alloc, prepared.connection, self.url, prepared.reader);
            defer secret.deinit();
            const next_auth = try std.fmt.allocPrint(self.alloc, "Bearer {s}", .{secret.bytes});
            if (self.auth) |old| {
                std.crypto.secureZero(u8, old);
                self.alloc.free(old);
            }
            self.auth = next_auth;
        }
    }

    /// Posts one JSON-RPC message. A notification has a null id and no reply.
    const PostResult = anyerror!?jsonrpc.Parsed;
    const Completion = union(enum) { request: void, interrupted: anyerror };

    /// Only completion tags travel through Select. The joined slot is the
    /// unique owner of a reply until it is moved to the caller.
    fn exchange(self: *Client, method: std.http.Method, body: []u8, id: ?jsonrpc.Id, options: client.CallOptions) !?jsonrpc.Parsed {
        const cancel = options.cancel orelse self.startup_cancel;
        if (cancel) |source| if (source.isCanceled()) return error.Canceled;
        const io = iog.get();
        try io.checkCancel();
        if (self.closed) return error.ClientClosed;
        const now = std.Io.Clock.now(.awake, io);
        const Ns = @TypeOf(now.nanoseconds);
        const milliseconds = std.math.cast(Ns, options.timeout_ms orelse self.timeout_ms) orelse return error.InvalidCallOptions;
        const span = std.math.mul(Ns, milliseconds, std.time.ns_per_ms) catch return error.InvalidCallOptions;
        const deadline: std.Io.Timestamp = .{ .nanoseconds = std.math.add(Ns, now.nanoseconds, span) catch return error.InvalidCallOptions };
        var slot: ?PostResult = null;
        defer clearPost(&slot);
        var events: [2]Completion = undefined;
        var selection = std.Io.Select(Completion).init(io, &events);
        // Joins before clearPost and before caller-owned body/auth can die.
        // Select contains no owning payload; the slot is cleaned separately.
        defer selection.cancelDiscard();
        try selection.concurrent(.request, runExchange, .{ self, method, body, id, &slot });
        selection.concurrent(.interrupted, waitInterrupt, .{ io, deadline, cancel }) catch |err| {
            self.closed = true;
            return err;
        };
        const winner = selection.await() catch |err| {
            self.closed = true;
            return err;
        };
        selection.cancelDiscard();
        switch (winner) {
            .interrupted => |err| {
                self.closed = true;
                return err;
            },
            .request => {},
        }
        // A queued result must not beat an already elapsed deadline or a
        // cancellation just because the watcher was scheduled later.
        io.checkCancel() catch |err| {
            self.closed = true;
            return err;
        };
        if (cancel) |source| if (source.isCanceled()) {
            self.closed = true;
            return error.Canceled;
        };
        if (std.Io.Clock.now(.awake, io).nanoseconds >= deadline.nanoseconds) {
            self.closed = true;
            return error.Timeout;
        }
        const outcome = slot orelse return error.RequestIncomplete;
        slot = null;
        return try outcome;
    }

    fn runExchange(self: *Client, method: std.http.Method, body: []u8, id: ?jsonrpc.Id, slot: *?PostResult) void {
        slot.* = self.exchangeInner(method, body, id);
    }

    fn clearPost(slot: *?PostResult) void {
        if (slot.*) |outcome| {
            if (outcome) |reply| {
                if (reply) |parsed| {
                    var owned = parsed;
                    owned.deinit();
                }
            } else |_| {
                // The winning timeout/cancel/concurrency error is returned.
            }
            slot.* = null;
        }
    }

    fn waitInterrupt(io: std.Io, deadline: std.Io.Timestamp, cancel: ?*tools_call.CancelSrc) anyerror {
        while (true) {
            if (cancel) |source| if (source.isCanceled()) return error.Canceled;
            const remaining = deadline.nanoseconds - std.Io.Clock.now(.awake, io).nanoseconds;
            if (remaining <= 0) return error.Timeout;
            const ns = if (cancel != null) @min(remaining, 10 * std.time.ns_per_ms) else remaining;
            std.Io.sleep(io, .fromNanoseconds(ns), .awake) catch |err| return err;
        }
    }

    /// Existing HTTP stack, executed concurrently so the watcher starts even
    /// when connect/send/receiveHead/body blocks. The wrapper always joins it.
    fn exchangeInner(self: *Client, method: std.http.Method, body: []u8, id: ?jsonrpc.Id) !?jsonrpc.Parsed {
        try self.refreshHubAuth();
        const uri = try std.Uri.parse(self.url);
        var header_buf: [5]std.http.Header = undefined;
        const headers = self.buildHeaders(if (self.prepared_hub) |prepared| prepared.header_buf else &header_buf);

        var req = try self.http.request(method, uri, .{
            .extra_headers = headers,
            .keep_alive = false,
            // A redirect could hand the bearer token to another host.
            .redirect_behavior = .not_allowed,
        });
        defer req.deinit();
        // request() has connected, but writes no headers or body. Check the
        // original process now that TCP has bound this connection to its peer.
        // A recycled port can never receive the bearer or the tool arguments.
        if (self.shared_lease) |*lease| try lease.checkAlive();
        if (method == .DELETE) try req.sendBodiless() else try req.sendBodyComplete(body);

        var head_buf: [4096]u8 = undefined;
        var resp = try req.receiveHead(&head_buf);
        const status = @intFromEnum(resp.head.status);

        // The header strings die when the body reader is initialized, so
        // what is needed is copied out first.
        const is_sse = if (resp.head.content_type) |ct|
            std.mem.indexOf(u8, ct, "text/event-stream") != null
        else
            false;
        if (headerValue(resp.head.bytes, "mcp-session-id")) |value| {
            const next_session = try self.alloc.dupe(u8, value);
            if (self.session_id) |old| self.alloc.free(old);
            self.session_id = next_session;
        }

        // A refused credential is its own error: the tool's report says the
        // hub refused it instead of the generic HTTP status. Only a request
        // that carried a credential can be refused as one: a plain MCP server
        // that answers 401 without one is the generic HTTP status, which is
        // what the transport has always reported.
        if (status == 401 and self.auth != null) return error.HttpUnauthorized;
        if (status < 200 or status >= 300) return error.HttpStatus;

        var transfer_buf: [16384]u8 = undefined;
        var decomp: std.http.Decompress = undefined;
        var decomp_buf: [std.compress.flate.max_window_len]u8 = undefined;
        const reader = resp.readerDecompressing(&transfer_buf, &decomp, &decomp_buf);

        const raw = reader.allocRemaining(self.alloc, .limited(max_body_bytes)) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.StreamTooLong => return error.BodyTooLarge,
            else => return err,
        };
        defer self.alloc.free(raw);
        // Notifications still drain and free their bounded response body.
        if (id == null) return null;
        if (is_sse) return try self.readEventStream(raw, id.?);
        var parsed = try jsonrpc.parseLine(self.alloc, raw);
        errdefer parsed.deinit();
        if (parsed.message != .response or !parsed.message.response.id.eql(id.?))
            return error.UnexpectedResponse;
        return parsed;
    }

    /// The headers every request carries.
    fn buildHeaders(self: *Client, buf: []std.http.Header) []std.http.Header {
        var n: usize = 0;
        buf[n] = .{ .name = "Content-Type", .value = "application/json" };
        n += 1;
        buf[n] = .{ .name = "Accept", .value = accept_value };
        n += 1;
        if (self.auth) |a| {
            buf[n] = .{ .name = "Authorization", .value = a };
            n += 1;
        }
        if (self.prepared_hub) |prepared| {
            for (prepared.connection.headers) |header| {
                buf[n] = .{ .name = header.name, .value = header.value };
                n += 1;
            }
        }
        if (self.session_id) |s| {
            buf[n] = .{ .name = "Mcp-Session-Id", .value = s };
            n += 1;
        }
        if (self.protocol) |p| {
            buf[n] = .{ .name = "Mcp-Protocol-Version", .value = p };
            n += 1;
        }
        return buf[0..n];
    }

    /// Reads an event stream and returns the first JSON-RPC message that
    /// answers `id`.
    fn readEventStream(self: *Client, body: []const u8, id: jsonrpc.Id) !jsonrpc.Parsed {
        return parseEventStream(self.alloc, body, id);
    }
};

/// Reads an event stream and returns the first JSON-RPC message that
/// answers `id`. Events for other ids are skipped.
///
/// The body is read whole: a server that answers with an event stream ends
/// the stream after the answer, and a body that never ends is bounded by
/// `max_body_bytes`.
///
/// A `data: [DONE]` line ends the stream. It is a terminator, not a
/// message, so it is not parsed and not reported as a malformed event.
pub fn parseEventStream(alloc: std.mem.Allocator, body: []const u8, id: jsonrpc.Id) !jsonrpc.Parsed {
    var data = std.ArrayList(u8).empty;
    defer data.deinit(alloc);
    var lines = std.mem.splitScalar(u8, body, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (line.len == 0) {
            // A blank line ends the event. The payload is parsed before
            // the buffer is cleared: clearing it poisons the bytes.
            if (data.items.len == 0) continue;
            var parsed = jsonrpc.parseLine(alloc, data.items) catch |err| {
                std.log.warn("mcp: an event of the HTTP stream is not JSON-RPC: {s}", .{@errorName(err)});
                data.clearRetainingCapacity();
                continue;
            };
            data.clearRetainingCapacity();
            if (parsed.message == .response and
                parsed.message.response.id.eql(id))
            {
                return parsed;
            }
            parsed.deinit();
            continue;
        }
        if (std.mem.startsWith(u8, line, "data:")) {
            const payload = std.mem.trimStart(u8, line["data:".len..], " ");
            if (std.mem.eql(u8, payload, done_marker)) return error.NoReply;
            if (data.items.len != 0) try data.append(alloc, '\n');
            try data.appendSlice(alloc, payload);
        }
    }
    return error.NoReply;
}

const EmptyObject = struct {};

/// The endpoint an HTTP server is reached at.
///
/// `url_env` wins over `url`: a deployment that points the server somewhere
/// else changes one variable, not the configuration. A base URL is derived
/// into an endpoint the way the Hub service derives it: the base is
/// normalised to end in `/v1`, and the endpoint is that URL with the `/v1`
/// replaced by `/mcp`.
///
/// The returned bytes belong to the caller.
pub fn resolveEndpoint(
    alloc: std.mem.Allocator,
    server: config.ServerConfig,
    opts: Options,
) ![]u8 {
    if (opts.hub) |prepared| {
        if (!server.isHttp()) return error.HubRequiresHttp;
        if (server.token_file != null or server.token_env != null) return error.HubCredentialConflict;
        const endpoint = try resolveConfiguredEndpoint(alloc, server, opts);
        defer alloc.free(endpoint);
        // Validate the actual configured target before any credential read.
        try hub.checkTarget(prepared.connection, endpoint);
        const normalized = try hub.normalizeMcpUrl(alloc, endpoint);
        errdefer alloc.free(normalized);
        if (!std.mem.eql(u8, normalized, prepared.connection.mcp_url)) return error.HubEndpointConflict;
        return normalized;
    }
    return resolveConfiguredEndpoint(alloc, server, opts);
}

fn resolveConfiguredEndpoint(alloc: std.mem.Allocator, server: config.ServerConfig, opts: Options) ![]u8 {
    if (server.url_env) |name| {
        const value = try readEnv(alloc, name, opts);
        defer alloc.free(value);
        const trimmed = std.mem.trim(u8, value, " \t\r\n");
        if (trimmed.len == 0) return error.EmptyUrl;
        return try alloc.dupe(u8, trimmed);
    }
    if (server.url) |u| return try alloc.dupe(u8, u);
    if (server.url_base) |b| return try config.deriveEndpoint(alloc, b);
    return error.NotHttpServer;
}

/// The request timeout of a server. `timeout_ms` is the default;
/// `timeout_env` overrides it for one deployment.
fn resolveTimeout(
    alloc: std.mem.Allocator,
    server: config.ServerConfig,
    opts: Options,
) !u64 {
    const name = server.timeout_env orelse return server.timeout_ms;
    const value = try readEnv(alloc, name, opts);
    defer alloc.free(value);
    const trimmed = std.mem.trim(u8, value, " \t\r\n");
    if (trimmed.len == 0) return error.EmptyTimeout;
    const n = std.fmt.parseInt(u64, trimmed, 10) catch return error.BadTimeout;
    if (n < config.min_timeout_ms or n > config.max_timeout_ms) return error.BadTimeout;
    return n;
}

/// The value of one environment variable. The caller frees it.
fn readEnv(alloc: std.mem.Allocator, name: []const u8, opts: Options) ![]u8 {
    var owned: ?std.process.Environ.Map = null;
    defer if (owned) |*m| m.deinit();
    const parent: *const std.process.Environ.Map = opts.parent_env orelse blk: {
        owned = try iog.environMap(alloc);
        break :blk &owned.?;
    };
    const value = parent.get(name) orelse return error.EnvNotFound;
    return try alloc.dupe(u8, value);
}

/// Reads the bearer token of an HTTP server. Null when the definition names
/// no token.
fn resolveToken(alloc: std.mem.Allocator, server: config.ServerConfig, opts: Options) !?[]u8 {
    if (server.token_file) |path| {
        const raw = try readTokenFile(alloc, path);
        defer alloc.free(raw);
        return try finishToken(alloc, raw);
    }
    if (server.token_env) |name| {
        var owned: ?std.process.Environ.Map = null;
        defer if (owned) |*m| m.deinit();
        const parent: *const std.process.Environ.Map = opts.parent_env orelse blk: {
            owned = try iog.environMap(alloc);
            break :blk &owned.?;
        };
        const value = parent.get(name) orelse return error.TokenNotFound;
        return try finishToken(alloc, value);
    }
    if (opts.agent_dir) |dir| {
        const url = server.url orelse return null;
        if (server.auth != null) return null;
        for (server.headers) |header| if (std.ascii.eqlIgnoreCase(header.name, "authorization")) return null;
        const auth_store = @import("auth_store.zig");
        const path = try auth_store.pathAlloc(alloc, dir);
        defer alloc.free(path);
        var store = try auth_store.load(alloc, path);
        defer store.deinit();
        if (store.load_error) |err| return err;
        const state = (try store.scopedStateOf(server.name, url)) orelse return null;
        const tokens = state.tokens orelse return null;
        if (auth_store.expired(state.tokens_expire_at, iog.unixMilli())) return error.OAuthTokenExpired;
        if (tokens.token_type) |kind| if (!std.ascii.eqlIgnoreCase(kind, "Bearer")) return error.UnsupportedTokenType;
        return try finishToken(alloc, tokens.access_token);
    }
    return null;
}

fn readTokenFile(alloc: std.mem.Allocator, path: []const u8) ![]u8 {
    // The path must be absolute: a relative one would depend on the working
    // directory of whatever started pz, and that is not a path a human can
    // check.
    if (!std.fs.path.isAbsolute(path)) return error.TokenFileNotAbsolute;
    const file = iog.openFileAbsolute(path, .{}) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return error.TokenFileNotFound,
        else => return error.TokenFileUnreadable,
    };
    defer iog.close(file);
    return iog.readFileAllocHandle(alloc, file, max_token_bytes) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.TokenFileUnreadable,
    };
}

/// Trims the token and checks that it is visible ASCII. A token that carries
/// a CR or an LF could inject a header, so it is refused.
fn finishToken(alloc: std.mem.Allocator, raw: []const u8) ![]u8 {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len == 0 or trimmed.len > max_token_bytes) return error.InvalidToken;
    for (trimmed) |c| {
        if (c < 0x21 or c > 0x7e) return error.InvalidToken;
    }
    return try alloc.dupe(u8, trimmed);
}

/// The value of one header in a raw header block. Null when the header is
/// not there.
fn headerValue(raw: []const u8, name: []const u8) ?[]const u8 {
    var it = std.mem.splitSequence(u8, raw, "\r\n");
    _ = it.next(); // the status line
    while (it.next()) |line| {
        if (line.len == 0) return null;
        const sep = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        if (!std.ascii.eqlIgnoreCase(std.mem.trim(u8, line[0..sep], " \t"), name)) continue;
        return std.mem.trim(u8, line[sep + 1 ..], " \t");
    }
    return null;
}

// ── Tests ──────────────────────────────────────────────────────────────────

const testing = std.testing;
const mock = @import("../../test/mcp_http_mock.zig");
const deadline_mock = @import("../../test/mcp_deadline_mock.zig");

fn mc02Free(outcome: client.CallOutcome, alloc: std.mem.Allocator) void {
    outcome.deinit(alloc);
}

fn mc02Deadline(stage: deadline_mock.Server.Stage, canceled: bool) !void {
    const alloc = testing.allocator;
    var source: deadline_mock.Cancel = .{};
    var server = try deadline_mock.Server.init();
    defer server.deinit();
    server.stage = stage;
    server.cancel = if (canceled) &source else null;
    var future = try server.start();
    defer server.join(&future) catch @panic("MC02 mock join failed");
    const url = try server.url(alloc);
    defer alloc.free(url);
    const c = try Client.prepare(alloc, .{ .name = "mock", .command = "", .url = url, .timeout_ms = if (canceled) 2000 else 100 }, .{});
    defer c.close();
    const before = std.Io.Clock.now(.awake, iog.get());
    const result = c.callTool(alloc, "echo", null, .{ .cancel = if (canceled) &source.cancel_src else null });
    const elapsed = before.durationTo(std.Io.Clock.now(.awake, iog.get()));
    const outcome_name = if (result) |outcome| blk: {
        mc02Free(outcome, alloc);
        break :blk "success";
    } else |err| @errorName(err);
    // Snapshot proves timeout/cancel rather than an early unrelated error.
    const summary = try std.fmt.allocPrint(alloc, "outcome={s} bounded={} entered={}", .{ outcome_name, elapsed.nanoseconds < 450 * std.time.ns_per_ms, server.entered.load(.acquire) });
    defer alloc.free(summary);
    const OhSnap = @import("ohsnap");
    const oh = OhSnap{};
    if (canceled) {
        try oh.snap(@src(),
            \\[]const u8
            \\  "outcome=Canceled bounded=true entered=true"
        ).expectEqual(@as([]const u8, summary));
    } else {
        try oh.snap(@src(),
            \\[]const u8
            \\  "outcome=Timeout bounded=true entered=true"
        ).expectEqual(@as([]const u8, summary));
    }
    try testing.expectError(error.ClientClosed, c.callTool(alloc, "echo", null, .{}));
}

test "MC02 response head deadline closes interrupted client" {
    try mc02Deadline(.head, false);
}

test "MC02 delayed response body deadline" {
    try mc02Deadline(.body, false);
}

test "MC02 dripping response body keeps original deadline" {
    try mc02Deadline(.drip, false);
}

test "MC02 chunked SSE body deadline" {
    try mc02Deadline(.chunked_sse, false);
}

test "MC02 external cancellation interrupts response head" {
    try mc02Deadline(.head, true);
}

test "MC02 external cancellation interrupts response body" {
    try mc02Deadline(.body, true);
}

test "MC02 initialize response head deadline" {
    try mc02HandshakeDeadline("initialize");
}

test "MC02 initialized notification response head deadline" {
    try mc02HandshakeDeadline("notifications/initialized");
}

test "MC02 tools list response deadline" {
    try mc02HandshakeDeadline("tools/list");
}

fn mc02HandshakeDeadline(method: []const u8) !void {
    const alloc = testing.allocator;
    var server = try deadline_mock.Server.init();
    defer server.deinit();
    server.method = method;
    var future = try server.start();
    defer server.join(&future) catch @panic("MC02 mock join failed");
    const url = try server.url(alloc);
    defer alloc.free(url);
    const result = Client.start(alloc, .{ .name = "mock", .command = "", .url = url, .timeout_ms = 100 }, .{});
    if (std.mem.eql(u8, method, "tools/list")) {
        const c = try result;
        defer c.close();
        if (c.listTools(alloc)) |outcome| {
            switch (outcome) {
                .tools => |list| client.freeTools(alloc, list),
                .rpc_error => |err| alloc.free(err.message),
            }
            return error.TestExpectedError;
        } else |err| try testing.expectEqual(error.Timeout, err);
    } else if (result) |c| {
        c.close();
        return error.TestExpectedError;
    } else |err| try testing.expectEqual(error.Timeout, err);
}

test "MC02 already canceled precedes secret reader and IO" {
    const alloc = testing.allocator;
    var prepared = try prepareHubFixture(alloc, "http://127.0.0.1:1/mcp");
    defer prepared.deinit();
    var reader: HubReaderFixture = .{};
    const c = try Client.prepare(alloc, .{ .name = hubnames.real("hub"), .command = "", .url = prepared.connection.mcp_url }, .{ .hub = .{ .connection = prepared.connection, .reader = reader.reader() } });
    defer c.close();
    var cancel: deadline_mock.Cancel = .{};
    cancel.canceled.store(true, .release);
    try testing.expectError(error.Canceled, c.callTool(alloc, "echo", null, .{ .cancel = &cancel.cancel_src }));
    try testing.expectEqual(@as(usize, 0), reader.calls);
    try testing.expectEqual(@as(u64, 0), c.requests_sent);
}

test "MC02 ordinary call succeeds and client remains reusable" {
    const alloc = testing.allocator;
    var server = try deadline_mock.Server.init();
    defer server.deinit();
    server.method = "never";
    var future = try server.start();
    defer server.join(&future) catch @panic("MC02 mock join failed");
    const url = try server.url(alloc);
    defer alloc.free(url);
    const c = try Client.start(alloc, .{ .name = "mock", .command = "", .url = url, .timeout_ms = 2000 }, .{});
    defer c.close();
    for (0..2) |_| {
        const result = try c.callTool(alloc, "echo", null, .{});
        defer mc02Free(result, alloc);
        try testing.expectEqualStrings("late reply", result.ok.text);
    }
}

test "MC02 initialized notification response body deadline" {
    const alloc = testing.allocator;
    var server = try deadline_mock.Server.init();
    defer server.deinit();
    server.method = "notifications/initialized";
    server.stage = .body;
    var future = try server.start();
    defer server.join(&future) catch @panic("MC02 mock join failed");
    const url = try server.url(alloc);
    defer alloc.free(url);
    if (Client.start(alloc, .{ .name = "mock", .command = "", .url = url, .timeout_ms = 100 }, .{})) |c| {
        c.close();
        return error.TestExpectedError;
    } else |err| try testing.expectEqual(error.Timeout, err);
}

test "MC02 standard Io cancellation interrupts blocked HTTP" {
    const alloc = testing.allocator;
    var server = try deadline_mock.Server.init();
    defer server.deinit();
    var serving = try server.start();
    defer server.join(&serving) catch @panic("MC02 mock join failed");
    const url = try server.url(alloc);
    defer alloc.free(url);
    const c = try Client.prepare(alloc, .{ .name = "mock", .command = "", .url = url, .timeout_ms = 2000 }, .{});
    defer c.close();
    var calling = try std.Io.concurrent(iog.get(), Client.callTool, .{ c, alloc, "echo", null, client.CallOptions{} });
    // Bounded wait proves cancellation happens after the server receives IO.
    var polls: usize = 0;
    while (!server.entered.load(.acquire) and polls < 100) : (polls += 1)
        try std.Io.sleep(iog.get(), .fromMilliseconds(5), .awake);
    const result = calling.cancel(iog.get());
    if (result) |value| {
        mc02Free(value, alloc);
        return error.TestExpectedError;
    } else |err| try testing.expectEqual(error.Canceled, err);
    try testing.expect(server.entered.load(.acquire));
    try testing.expectError(error.ClientClosed, c.callTool(alloc, "echo", null, .{}));
}

test "MC02 JSON reply validates request identity" {
    try mc02JsonReply(false);
}

test "MC02 JSON reply validates response type" {
    try mc02JsonReply(true);
}

fn mc02JsonReply(notification: bool) !void {
    const alloc = testing.allocator;
    var server = try deadline_mock.Server.init();
    defer server.deinit();
    server.method = "never";
    server.bad_id = !notification;
    server.notification_reply = notification;
    var future = try server.start();
    defer server.join(&future) catch @panic("MC02 mock join failed");
    const url = try server.url(alloc);
    defer alloc.free(url);
    const c = try Client.prepare(alloc, .{ .name = "mock", .command = "", .url = url, .timeout_ms = 2000 }, .{});
    defer c.close();
    if (c.request("tools/list", null, .{})) |parsed| {
        var owned = parsed;
        owned.deinit();
        return error.TestExpectedError;
    } else |err| try testing.expectEqual(error.UnexpectedResponse, err);
}

const HubReaderFixture = struct {
    calls: usize = 0,
    token: []const u8 = "mock-token-alpha-1234",
    fail: bool = false,

    fn read(context: ?*anyopaque, credential: hub.Credential, destination: []u8) !usize {
        const self: *HubReaderFixture = @ptrCast(@alignCast(context.?));
        self.calls += 1;
        switch (credential) {
            .environment => |name| try testing.expectEqualStrings("PZ_MOCK_REFERENCE", name),
            else => return error.TestUnexpectedResult,
        }
        if (self.fail) return error.MockSecretUnavailable;
        @memcpy(destination[0..self.token.len], self.token);
        return self.token.len;
    }

    fn reader(self: *HubReaderFixture) hub.SecretReader {
        return .{ .context = self, .read = read };
    }
};

fn prepareHubFixture(alloc: std.mem.Allocator, url: []const u8) !hub.Prepared {
    return hub.prepare(alloc, .{
        .connection = .{
            .base_url = url,
            .mcp_url = url,
            .credential = .{ .environment = "PZ_MOCK_REFERENCE" },
            .identity = "mock-identity",
            .client_host = "mock-host",
            .harness_version = "pz/mock-version",
            .timeout_ms = 1234,
        },
        .catalog_json = "{\"providers\":[{\"name\":\"mock\",\"models\":[\"chosen\"]}]}",
        .selected_model = "chosen",
    });
}

test "MC01 prepared Hub identity reaches initialize notification list and read call" {
    try withMock(.{ .token = "mock-token-alpha-1234", .tool_names = &.{"read_status"} }, struct {
        fn body(alloc: std.mem.Allocator, server: *mock.Server) !void {
            const url = try server.urlAlloc(alloc, "/mcp");
            defer alloc.free(url);
            var prepared = try prepareHubFixture(alloc, url);
            defer prepared.deinit();
            var reader: HubReaderFixture = .{};
            const c = try Client.start(alloc, .{ .name = hubnames.real("hub"), .command = "", .url = url }, .{
                .hub = .{ .connection = prepared.connection, .reader = reader.reader() },
            });
            defer c.close();
            try testing.expectEqualStrings(prepared.connection.mcp_url, c.url);
            try testing.expectEqual(@as(u64, 1234), c.timeout_ms);
            const listed = try c.listTools(alloc);
            switch (listed) {
                .tools => |tools| {
                    defer client.freeTools(alloc, tools);
                    try testing.expectEqual(@as(usize, 1), tools.len);
                    try testing.expectEqualStrings("read_status", tools[0].name);
                },
                .rpc_error => return error.TestUnexpectedResult,
            }
            const result = try c.callTool(alloc, "read_status", null, .{});
            switch (result) {
                .ok => |value| {
                    defer value.deinit(alloc);
                    try testing.expect(!value.is_error);
                    try testing.expectEqualStrings("hello from the mock", value.text);
                },
                .rpc_error => return error.TestUnexpectedResult,
            }
            try testing.expectEqual(@as(usize, 4), reader.calls);
            try testing.expectEqual(@as(usize, 4), server.requestCount());
            const methods = [_][]const u8{ "initialize", "notifications/initialized", "tools/list", "tools/call" };
            for (methods, 0..) |method, index| {
                try testing.expectEqualStrings(method, server.methodAt(index));
                const head = server.headAt(index);
                try testing.expectEqualStrings("Bearer mock-token-alpha-1234", mock.headerValue(head, "authorization").?);
                try testing.expectEqualStrings("mock-identity", mock.headerValue(head, "x-hub-identity").?);
                try testing.expectEqualStrings("mock-host", mock.headerValue(head, "x-hub-client-host").?);
                try testing.expectEqualStrings("pz/mock-version", mock.headerValue(head, "x-hub-harness-version").?);
                try testing.expectEqualStrings(accept_value, mock.headerValue(head, "accept").?);
                if (index > 0) {
                    try testing.expectEqualStrings("mock-session", mock.headerValue(head, "mcp-session-id").?);
                    try testing.expectEqualStrings("2025-06-18", mock.headerValue(head, "mcp-protocol-version").?);
                }
            }
        }
    }.body);
}

test "MC01 rejects endpoint origin and conflicting credentials before reader or IO" {
    const alloc = testing.allocator;
    var prepared = try prepareHubFixture(alloc, "http://127.0.0.1:1/mcp");
    defer prepared.deinit();
    var reader: HubReaderFixture = .{};
    const options: Options = .{ .hub = .{ .connection = prepared.connection, .reader = reader.reader() } };
    try testing.expectError(error.CredentialOriginMismatch, Client.start(alloc, .{
        .name = hubnames.real("hub"), .command = "", .url = "http://127.0.0.1:2/mcp",
    }, options));
    try testing.expectError(error.HubEndpointConflict, Client.start(alloc, .{
        .name = hubnames.real("hub"), .command = "", .url = "http://127.0.0.1:1/other",
    }, options));
    for ([_]config.ServerConfig{
        .{ .name = hubnames.real("hub"), .command = "", .url = prepared.connection.mcp_url, .token_file = "must-never-open" },
        .{ .name = hubnames.real("hub"), .command = "", .url = prepared.connection.mcp_url, .token_env = "MUST_NEVER_READ" },
    }) |cfg| try testing.expectError(error.HubCredentialConflict, Client.start(alloc, cfg, options));
    try testing.expectEqual(@as(usize, 0), reader.calls);
}

test "MC01 normalized endpoint aliases preserve query and reject query or path changes" {
    const alloc = testing.allocator;
    var prepared = try prepareHubFixture(alloc, "http://127.0.0.1:1/mcp?scope=read");
    defer prepared.deinit();
    var reader: HubReaderFixture = .{};
    const options: Options = .{ .hub = .{ .connection = prepared.connection, .reader = reader.reader() } };
    const endpoint = try resolveEndpoint(alloc, .{
        .name = hubnames.real("hub"), .command = "", .url = "HTTP://127.0.0.1:00001/a/%2e%2e/./mcp?scope=read",
    }, options);
    defer alloc.free(endpoint);
    try testing.expectEqualStrings(prepared.connection.mcp_url, endpoint);
    for ([_][]const u8{ "http://127.0.0.1:1/mcp?scope=write", "http://127.0.0.1:1/other?scope=read" }) |conflict| {
        try testing.expectError(error.HubEndpointConflict, resolveEndpoint(alloc, .{
            .name = hubnames.real("hub"), .command = "", .url = conflict,
        }, options));
    }
    try testing.expectEqual(@as(usize, 0), reader.calls);
}

test "MC01 owns prepared metadata refreshes token and preserves auth on reader failure" {
    try withMock(.{}, struct {
        fn body(alloc: std.mem.Allocator, server: *mock.Server) !void {
            const url = try server.urlAlloc(alloc, "/mcp");
            defer alloc.free(url);
            var prepared = try prepareHubFixture(alloc, url);
            var owns_prepared = true;
            defer if (owns_prepared) prepared.deinit();
            var reader: HubReaderFixture = .{};
            const c = try Client.start(alloc, .{ .name = hubnames.real("hub"), .command = "", .url = url }, .{
                .hub = .{ .connection = prepared.connection, .reader = reader.reader() },
            });
            defer c.close();
            // Poison all arena-backed connection metadata before releasing it.
            try testing.expect(c.auth != null);
            @memset(@constCast(prepared.connection.mcp_url), 'x');
            switch (prepared.connection.credential) {
                .environment => |name| @memset(@constCast(name), 'x'),
                else => return error.TestUnexpectedResult,
            }
            for (prepared.connection.headers) |header| @memset(@constCast(header.value), 'x');
            prepared.deinit();
            owns_prepared = false;
            reader.token = "mock-token-omega-5678";
            var result = try c.request("tools/list", null, .{});
            result.deinit();
            try testing.expectEqualStrings("Bearer mock-token-omega-5678", c.auth.?);
            try testing.expectEqualStrings("mock-identity", mock.headerValue(server.headAt(2), "x-hub-identity").?);
            const sent = server.requestCount();
            reader.fail = true;
            try testing.expectError(error.CredentialReadFailed, c.request("tools/list", null, .{}));
            try testing.expectEqual(sent, server.requestCount());
            try testing.expectEqualStrings("Bearer mock-token-omega-5678", c.auth.?);
            reader.fail = false;
            // Each request rechecks its actual target before asking for a secret.
            const old_url = c.url;
            c.url = try alloc.dupe(u8, "http://127.0.0.1:2/mcp");
            const reads = reader.calls;
            try testing.expectError(error.CredentialOriginMismatch, c.request("tools/list", null, .{}));
            try testing.expectEqual(reads, reader.calls);
            alloc.free(c.url);
            c.url = old_url;
            result = try c.request("tools/list", null, .{});
            result.deinit();
        }
    }.body);
}

test "MC01 refuses redirect without following or rereading credential" {
    try withMock(.{ .refuse = "302 Found\r\nLocation: http://127.0.0.1:1/stolen" }, struct {
        fn body(alloc: std.mem.Allocator, server: *mock.Server) !void {
            const url = try server.urlAlloc(alloc, "/mcp");
            defer alloc.free(url);
            var prepared = try prepareHubFixture(alloc, url);
            defer prepared.deinit();
            var reader: HubReaderFixture = .{};
            try testing.expectError(error.TooManyHttpRedirects, Client.start(alloc, .{ .name = hubnames.real("hub"), .command = "", .url = url }, .{
                .hub = .{ .connection = prepared.connection, .reader = reader.reader() },
            }));
            try testing.expectEqual(@as(usize, 1), reader.calls);
            try testing.expectEqual(@as(usize, 1), server.requestCount());
        }
    }.body);
}

fn hubAllocationCase(alloc: std.mem.Allocator, connection: hub.Connection) !void {
    var reader: HubReaderFixture = .{};
    const c = try Client.prepare(alloc, .{ .name = hubnames.real("hub"), .command = "", .url = connection.mcp_url }, .{
        .hub = .{ .connection = connection, .reader = reader.reader() },
    });
    defer c.close();
    try c.refreshHubAuth();
}

test "MC01 allocation failures clean prepared HTTP startup atomically" {
    const alloc = testing.allocator;
    var prepared = try prepareHubFixture(alloc, "http://127.0.0.1:1/mcp");
    defer prepared.deinit();
    // The sweep ends before opening a socket: a simulated allocation failure
    // must not strand a mock handling a partially written HTTP request.
    // It runs on an allocator that never grows a block in place: whether a
    // growth succeeds in place depends on the heap layout the preparation
    // above leaves, and with it the number of allocations, which the sweep
    // needs to be the same on every run (`no_grow`).
    var grow = @import("../no_grow.zig").NoGrow.init(alloc);
    try testing.checkAllAllocationFailures(grow.allocator(), hubAllocationCase, .{prepared.connection});
}

test "mcp: the endpoint comes from the environment when the definition names one" {
    var env = std.process.Environ.Map.init(testing.allocator);
    defer env.deinit();
    try env.put("PZ_TEST_MCP_URL", "http://from-env:9/mcp");

    const url = try resolveEndpoint(testing.allocator, .{
        .name = "mock",
        .command = "",
        .url = "http://from-config:1/mcp",
        .url_env = "PZ_TEST_MCP_URL",
    }, .{ .parent_env = &env });
    defer testing.allocator.free(url);
    try testing.expectEqualStrings("http://from-env:9/mcp", url);
}

test "mcp: a missing endpoint variable is an error, not a fallback" {
    var env = std.process.Environ.Map.init(testing.allocator);
    defer env.deinit();
    try testing.expectError(error.EnvNotFound, resolveEndpoint(testing.allocator, .{
        .name = "mock",
        .command = "",
        .url = "http://from-config:1/mcp",
        .url_env = "PZ_TEST_MCP_URL_THAT_IS_NOT_SET",
    }, .{ .parent_env = &env }));
}

test "mcp: the endpoint is derived from a base URL" {
    const url = try resolveEndpoint(testing.allocator, .{
        .name = "mock",
        .command = "",
        .url_base = "http://198.51.100.35:8280/v1",
    }, .{});
    defer testing.allocator.free(url);
    try testing.expectEqualStrings("http://198.51.100.35:8280/mcp", url);
}

test "mcp: the timeout comes from the environment when the definition names one" {
    var env = std.process.Environ.Map.init(testing.allocator);
    defer env.deinit();
    try env.put("PZ_TEST_MCP_TIMEOUT", "1500");
    const t = try resolveTimeout(testing.allocator, .{
        .name = "mock",
        .command = "",
        .timeout_ms = 30_000,
        .timeout_env = "PZ_TEST_MCP_TIMEOUT",
    }, .{ .parent_env = &env });
    try testing.expectEqual(@as(u64, 1500), t);
}

test "mcp: a timeout that is not a number is an error, not a fallback" {
    var env = std.process.Environ.Map.init(testing.allocator);
    defer env.deinit();
    try env.put("PZ_TEST_MCP_TIMEOUT_BAD", "soon");
    try testing.expectError(error.BadTimeout, resolveTimeout(testing.allocator, .{
        .name = "mock",
        .command = "",
        .timeout_ms = 30_000,
        .timeout_env = "PZ_TEST_MCP_TIMEOUT_BAD",
    }, .{ .parent_env = &env }));
}

test "mcp: an event stream that ends with the done marker is read" {
    const body =
        \\event: message
        \\data: {"jsonrpc":"2.0","id":7,"result":{"ok":true}}
        \\n        \\data: [DONE]
        \\
    ;
    var parsed = try parseEventStream(testing.allocator, body, .{ .integer = 7 });
    defer parsed.deinit();
    try testing.expect(parsed.message == .response);
}

test "mcp: a stream that only carries the done marker has no reply" {
    const body =
        \\data: [DONE]
        \\
    ;
    try testing.expectError(error.NoReply, parseEventStream(testing.allocator, body, .{ .integer = 7 }));
}

/// Starts the mock, runs `body` against it, and stops the mock afterwards.
fn withMock(opts: mock.Options, comptime body: fn (std.mem.Allocator, *mock.Server) anyerror!void) !void {
    var server = try mock.Server.init(testing.allocator, opts);
    defer server.deinit();
    const thr = try server.spawn();
    if (body(testing.allocator, &server)) |_| {
        try server.join(thr);
    } else |err| {
        try server.join(thr);
        return err;
    }
}

test "the HTTP transport runs the handshake, lists the tools and calls one" {
    try withMock(.{}, struct {
        fn body(alloc: std.mem.Allocator, server: *mock.Server) !void {
            const url = try server.urlAlloc(alloc, "/mcp");
            defer alloc.free(url);

            const c = try Client.start(alloc, .{ .name = "mock", .command = "", .url = url }, .{});
            defer c.close();

            // The handshake named the server and the protocol.
            try testing.expectEqualStrings("mcp-http-mock", c.server_name.?);
            try testing.expectEqualStrings("2025-06-18", c.protocol.?);
            try testing.expectEqualStrings("mock-session", c.session_id.?);

            const listed = try c.listTools(alloc);
            switch (listed) {
                .tools => |tools| {
                    defer client.freeTools(alloc, tools);
                    try testing.expectEqual(@as(usize, 2), tools.len);
                    try testing.expectEqualStrings("echo", tools[0].name);
                    try testing.expectEqualStrings("now", tools[1].name);
                    try testing.expect(tools[0].input_schema.len > 0);
                },
                .rpc_error => return error.TestUnexpectedResult,
            }

            const outcome = try c.callTool(alloc, "echo", null, .{});
            switch (outcome) {
                .ok => |res| {
                    defer res.deinit(alloc);
                    try testing.expect(!res.is_error);
                    try testing.expectEqualStrings("hello from the mock", res.text);
                },
                .rpc_error => return error.TestUnexpectedResult,
            }
        }
    }.body);
}

test "the HTTP transport sends the bearer token from the token file" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "token", .data = "file-token\n" });
    const dir = try iog.realpathAlloc(testing.allocator, tmp.dir, ".");
    defer testing.allocator.free(dir);
    const path = try std.fs.path.join(testing.allocator, &.{ dir, "token" });
    defer testing.allocator.free(path);

    var server = try mock.Server.init(testing.allocator, .{ .token = "file-token" });
    defer server.deinit();
    const thr = try server.spawn();
    defer server.join(thr) catch {};

    const url = try server.urlAlloc(testing.allocator, "/mcp");
    defer testing.allocator.free(url);
    const c = try Client.start(testing.allocator, .{
        .name = "mock",
        .command = "",
        .url = url,
        .token_file = path,
    }, .{});
    defer c.close();

    // Every request carries the token and the session id.
    try testing.expect(server.requestCount() >= 1);
    for (0..server.requestCount()) |i| {
        const head = server.headAt(i);
        try testing.expect(std.mem.indexOf(u8, head, "Authorization: Bearer file-token") != null);
    }
    try testing.expect(std.mem.indexOf(u8, server.headAt(1), "Mcp-Session-Id: mock-session") != null);
}

test "the HTTP transport reads an event stream answer" {
    try withMock(.{ .sse = true }, struct {
        fn body(alloc: std.mem.Allocator, server: *mock.Server) !void {
            const url = try server.urlAlloc(alloc, "/mcp");
            defer alloc.free(url);
            const c = try Client.start(alloc, .{ .name = "mock", .command = "", .url = url }, .{});
            defer c.close();

            const listed = try c.listTools(alloc);
            switch (listed) {
                .tools => |tools| {
                    defer client.freeTools(alloc, tools);
                    try testing.expectEqual(@as(usize, 2), tools.len);
                    try testing.expectEqualStrings("echo", tools[0].name);
                },
                .rpc_error => return error.TestUnexpectedResult,
            }
        }
    }.body);
}

test "the HTTP transport fails closed when the server refuses the request" {
    try withMock(.{ .refuse = "401 Unauthorized" }, struct {
        fn body(alloc: std.mem.Allocator, server: *mock.Server) !void {
            const url = try server.urlAlloc(alloc, "/mcp");
            defer alloc.free(url);
            try testing.expectError(error.HttpStatus, Client.start(alloc, .{ .name = "mock", .command = "", .url = url }, .{}));
            // The refusal was seen by the server.
            try testing.expectEqual(@as(usize, 1), server.requestCount());
        }
    }.body);
}

test "the HTTP transport fails closed on a protocol version it does not speak" {
    try withMock(.{ .protocol = "1999-01-01" }, struct {
        fn body(alloc: std.mem.Allocator, server: *mock.Server) !void {
            const url = try server.urlAlloc(alloc, "/mcp");
            defer alloc.free(url);
            try testing.expectError(error.UnsupportedProtocolVersion, Client.start(alloc, .{ .name = "mock", .command = "", .url = url }, .{}));
        }
    }.body);
}

test "the HTTP transport fails closed when the token file is missing" {
    try withMock(.{ .token = "file-token" }, struct {
        fn body(alloc: std.mem.Allocator, server: *mock.Server) !void {
            const url = try server.urlAlloc(alloc, "/mcp");
            defer alloc.free(url);
            var tmp = testing.tmpDir(.{});
            defer tmp.cleanup();
            const dir = try iog.realpathAlloc(alloc, tmp.dir, ".");
            defer alloc.free(dir);
            const path = try std.fs.path.join(alloc, &.{ dir, "no-such-token" });
            defer alloc.free(path);
            try testing.expectError(error.TokenFileNotFound, Client.start(alloc, .{
                .name = "mock",
                .command = "",
                .url = url,
                .token_file = path,
            }, .{}));
        }
    }.body);
}

test "headerValue finds a header and ignores the case" {
    const raw = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nMcp-Session-Id: abc123\r\n\r\n";
    try testing.expectEqualStrings("abc123", headerValue(raw, "mcp-session-id").?);
    try testing.expectEqualStrings("abc123", headerValue(raw, "Mcp-Session-Id").?);
    try testing.expectEqualStrings("application/json", headerValue(raw, "content-type").?);
    try testing.expect(headerValue(raw, "missing") == null);
}

test "finishToken trims and accepts visible ASCII" {
    const token = try finishToken(testing.allocator, "  s3cret\r\n");
    defer testing.allocator.free(token);
    try testing.expectEqualStrings("s3cret", token);
}

test "finishToken refuses a token that could inject a header" {
    try testing.expectError(error.InvalidToken, finishToken(testing.allocator, "a\r\nX-Evil: 1"));
    try testing.expectError(error.InvalidToken, finishToken(testing.allocator, "   "));
    try testing.expectError(error.InvalidToken, finishToken(testing.allocator, "tok en"));
}

test "resolveToken reads a token file" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "token", .data = "file-token\n" });
    const dir = try iog.realpathAlloc(testing.allocator, tmp.dir, ".");
    defer testing.allocator.free(dir);
    const path = try std.fs.path.join(testing.allocator, &.{ dir, "token" });
    defer testing.allocator.free(path);

    const token = try resolveToken(testing.allocator, .{ .name = "s", .command = "", .url = "http://x/mcp", .token_file = path }, .{});
    defer testing.allocator.free(token.?);
    try testing.expectEqualStrings("file-token", token.?);
}

test "resolveToken fails closed on a missing token file" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try iog.realpathAlloc(testing.allocator, tmp.dir, ".");
    defer testing.allocator.free(dir);
    const path = try std.fs.path.join(testing.allocator, &.{ dir, "no-such-token" });
    defer testing.allocator.free(path);

    try testing.expectError(error.TokenFileNotFound, resolveToken(testing.allocator, .{ .name = "s", .command = "", .url = "http://x/mcp", .token_file = path }, .{}));
}

test "resolveToken refuses a relative token path" {
    try testing.expectError(error.TokenFileNotAbsolute, resolveToken(testing.allocator, .{ .name = "s", .command = "", .url = "http://x/mcp", .token_file = "relative/token" }, .{}));
}

test "resolveToken reads a token from the environment" {
    var env = std.process.Environ.Map.init(testing.allocator);
    defer env.deinit();
    try env.put("PZ_MCP_TOKEN", "env-token");

    const token = try resolveToken(testing.allocator, .{ .name = "s", .command = "", .url = "http://x/mcp", .token_env = "PZ_MCP_TOKEN" }, .{ .parent_env = &env });
    defer testing.allocator.free(token.?);
    try testing.expectEqualStrings("env-token", token.?);
}

test "resolveToken fails closed on a missing environment variable" {
    var env = std.process.Environ.Map.init(testing.allocator);
    defer env.deinit();
    try testing.expectError(error.TokenNotFound, resolveToken(testing.allocator, .{ .name = "s", .command = "", .url = "http://x/mcp", .token_env = "PZ_MCP_TOKEN" }, .{ .parent_env = &env }));
}

test "a server without a url is not an HTTP server" {
    try testing.expectError(error.NotHttpServer, Client.start(testing.allocator, .{ .name = "s", .command = "c" }, .{}));
}

test "a real HTTP MCP server is reachable when the environment names one" {
    // The endpoint comes from the environment, so the test is skipped where
    // there is none: PZ_TEST_MCP_HTTP_URL names the endpoint,
    // PZ_TEST_MCP_HTTP_TOKEN the name of the environment variable that holds
    // the bearer token, and PZ_TEST_MCP_HTTP_TOKEN_FILE the file that holds
    // it. The file form is the one to use for a credential that is refreshed
    // out of band: an environment variable is only a snapshot of it.
    const alloc = testing.allocator;
    var env = try iog.environMap(alloc);
    defer env.deinit();
    const endpoint = env.get("PZ_TEST_MCP_HTTP_URL") orelse return error.SkipZigTest;
    const token = env.get("PZ_TEST_MCP_HTTP_TOKEN");
    const token_file = env.get("PZ_TEST_MCP_HTTP_TOKEN_FILE");

    var cfg = config.ServerConfig{ .name = "live", .command = "", .url = endpoint };
    if (token != null) cfg.token_env = "PZ_TEST_MCP_HTTP_TOKEN";
    if (token_file != null) cfg.token_file = token_file;

    const c = try Client.start(alloc, cfg, .{ .parent_env = &env });
    defer c.close();
    std.debug.print("mcp http live test reached {s} ({s})\n", .{ c.server_name orelse "?", c.protocol orelse "?" });

    const listed = try c.listTools(alloc);
    switch (listed) {
        .tools => |tools| {
            defer client.freeTools(alloc, tools);
            try testing.expect(tools.len >= 1);
            std.debug.print("mcp http live test saw {d} tools\n", .{tools.len});
            for (tools) |tool| {
                std.debug.print("  {s}\n", .{tool.name});
            }
        },
        .rpc_error => return error.TestUnexpectedResult,
    }
}
