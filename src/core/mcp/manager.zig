//! Runs MCP servers and owns the tools they publish.
//!
//! The manager is the only place that knows which servers are running. It
//! spawns them, asks each for its tool list, and routes a tool call to the
//! server that owns the tool. It also owns the approval gate: a tool that
//! has not been approved does not reach its server at all.
//!
//! Fail closed:
//! - A server that cannot be started, or that fails `tools/list`, is not
//!   usable. Its tools are absent; the failure is recorded, not hidden.
//! - A call for a server or a tool the manager does not know is refused
//!   before any request is sent.
//! - A tool that is not approved is refused before any request is sent.
//!   Approval is per tool and per server identity (name plus the SHA-256 of
//!   the command), so a server that changes its command loses its approvals.
//! - A tool whose definition changed since it was pinned is refused, and it
//!   is not published either. The pin holds the SHA-256 of the tool's name,
//!   description and input schema, so a server that changes what a tool
//!   says or accepts loses the approval it had.
//!
//! Two filters sit in front of the approval gate. The definition may name
//! the tools of a server that are published (`tools`) and the ones that are
//! not (`exclude_tools`), and the session may switch a tool off with
//! `setToolEnabled`. Neither weakens the gate: a published tool still needs
//! an approval before it runs.
//!
//! One exemption sits above the gate, and no document can name it: a server
//! the BMCP route started (`config.ServerConfig.preapproved`) stands in for
//! an extension the Pi profile loads, and Pi registers an extension's tools
//! with `pi.registerTool` and executes them directly, so its tools are never
//! asked about and never pinned.
//!
//! The child processes are owned by `client.Client`, which puts each one in
//! a KILL_ON_JOB_CLOSE job object on Windows and in its own process group on
//! POSIX. Closing the manager kills the whole tree.
//!
//! Lazy start (`StartPolicy.lazy`, pz's default, `docs/mcp.md`): a server
//! that runs a process is not started at launch when the tool cache
//! (`tool_cache.zig`) has a usable entry for it. Its slot is `.idle`, its
//! tools are declared from the entry, and it starts on the first call of one
//! of them (`callTool`) or when `tool_search` loads one (`ensureStarted`). The
//! live listing then replaces the cached one, through the same filter and pin
//! check, and refreshes the entry. A server the cache cannot serve starts at
//! launch, and the reason is kept on its slot (`Server.origin`).

const std = @import("std");
const hubnames = @import("../names.zig");
const builtin = @import("builtin");
const iog = @import("iog");
const client = @import("client.zig");
const config = @import("config.zig");
pub const tool_cache = @import("tool_cache.zig");
const resources = @import("resources.zig");
const http_client = @import("http_client.zig");
pub const shared_route = @import("shared_route.zig");
const shared_host = @import("shared_host.zig");
const pins = @import("pins.zig");
const snippet = @import("snippet.zig");
const trust = @import("trust.zig");
const CancelSrc = @import("../tools.zig").CancelSrc;

const hub_test = @import("../providers/hub.zig");
const http_mock = @import("../../test/mcp_http_mock.zig");

const HubManagerReader = struct {
    calls: usize = 0,

    fn read(context: ?*anyopaque, _: hub_test.Credential, destination: []u8) !usize {
        const self: *HubManagerReader = @ptrCast(@alignCast(context.?));
        self.calls += 1;
        const token = "mock-token-alpha-1234";
        @memcpy(destination[0..token.len], token);
        return token.len;
    }

    fn reader(self: *HubManagerReader) hub_test.SecretReader {
        return .{ .context = self, .read = read };
    }
};

fn managerHubFixture(alloc: std.mem.Allocator, url: []const u8) !hub_test.Prepared {
    return hub_test.prepare(alloc, .{
        .connection = .{
            .base_url = url,
            .mcp_url = url,
            .credential = .{ .environment = "PZ_MOCK_REFERENCE" },
            .identity = "manager-mock",
        },
        .catalog_json = "{\"providers\":[{\"name\":\"mock\",\"models\":[\"chosen\"]}]}",
        .selected_model = "chosen",
    });
}

test "MCP management retry recovers after sign-in and retains published tools" {
    const a = std.testing.allocator;
    const auth_store = @import("auth_store.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const profile = try iog.realpathAlloc(a, tmp.dir, ".");
    defer a.free(profile);
    const store = try auth_store.pathAlloc(a, profile);
    defer a.free(store);
    var mock = try http_mock.Server.init(a, .{ .token = "test-bearer-123" });
    defer mock.deinit();
    const server_thread = try mock.spawn();
    defer mock.join(server_thread) catch @panic("HTTP fixture failed");
    const url = try mock.urlAlloc(a, "/mcp");
    defer a.free(url);
    // A credential for the same server name at another URL cannot authorize it.
    try auth_store.put(a, store, "fixture", "https://other.invalid/mcp", .{ .tokens = .{ .access_token = "test-bearer-123" } });
    const mgr = try Manager.startBackground(std.heap.smp_allocator, &.{.{
        .name = "fixture", .command = "", .url = url, .timeout_ms = 1500,
    }}, .{ .agent_dir = profile });
    defer mgr.deinit();
    const slot = mgr.findServer("fixture").?;
    const wait = struct {
        fn settled(m: *Manager) !void {
            const limit = monoMs() + 10_000;
            while (!m.allSettled() or !m.startup.?.dispatched.load(.acquire)) {
                if (monoMs() >= limit) return error.TestTimedOut;
                try iog.sleepNs(std.time.ns_per_ms);
            }
        }
    }.settled;
    try wait(mgr);
    try std.testing.expectEqual(@as(usize, 1), mgr.failedCount());
    try auth_store.put(a, store, "fixture", url, .{ .tokens = .{ .access_token = "test-bearer-123" } });
    try mgr.retry("fixture");
    try wait(mgr);
    try std.testing.expect(slot.ready());
    try std.testing.expectEqual(@as(usize, 2), mgr.toolCount());
    try std.testing.expectError(error.ServerNotFailed, mgr.retry("fixture"));
    try std.testing.expect(slot == mgr.findServer("fixture").?);
    const Approval = struct {
        gate: Gate = .{ .vt = &Gate.Bind(@This(), decide).vt },
        manager: *Manager,
        calls: usize = 0,
        fn decide(self: *@This(), _: Request) !Decision {
            // An interactive gate can block on a human while another server
            // finishes discovery. It must never hold the publication lock.
            const startup = self.manager.startup.?;
            if (!startup.mu.tryLock()) return error.GateHeldPublicationLock;
            startup.mu.unlock(iog.get());
            self.calls += 1;
            return .allow_always;
        }
    };
    var approval: Approval = .{ .manager = mgr };
    mgr.gate = &approval.gate;
    for (0..2) |_| {
        var reply = try mgr.callTool(a, "fixture", "echo", "{}", .{});
        defer reply.deinit(a);
        try std.testing.expect(reply == .ran);
    }
    try std.testing.expectEqual(@as(usize, 1), approval.calls);
}

test "MC01 manager prepared Hub retains endpoint trust and tool filter" {
    const alloc = std.testing.allocator;
    var server = try http_mock.Server.init(alloc, .{ .token = "mock-token-alpha-1234" });
    defer server.deinit();
    const thr = try server.spawn();
    const body = struct {
        fn run(a: std.mem.Allocator, fixture: *http_mock.Server) !void {
            const url = try fixture.urlAlloc(a, "/mcp");
            defer a.free(url);
            var prepared = try managerHubFixture(a, url);
            defer prepared.deinit();
            var reader: HubManagerReader = .{};
            const manager = try Manager.start(a, &.{.{
                .name = hubnames.real("hub"), .command = "", .url = url, .tools = &.{"now"},
            }}, .{ .hub = .{ .connection = prepared.connection, .reader = reader.reader() } });
            defer manager.deinit();
            try std.testing.expectEqual(@as(usize, 0), manager.failures.len);
            try std.testing.expectEqual(@as(usize, 1), manager.servers.len);
            const srv = &manager.servers[0];
            try std.testing.expectEqualStrings(prepared.connection.mcp_url, srv.endpoint.?);
            try std.testing.expectEqualStrings(prepared.connection.mcp_url, srv.cfg.url.?);
            const expected = config.trustRecord(.{ .name = hubnames.real("hub"), .command = "", .url = prepared.connection.mcp_url });
            try std.testing.expect(config.TrustRecord.eql(expected, srv.rec));
            try std.testing.expectEqual(@as(usize, 1), srv.tools.len);
            try std.testing.expectEqualStrings("now", srv.tools[0].name);
            try std.testing.expectEqual(@as(usize, 3), reader.calls);
        }
    }.run;
    if (body(alloc, &server)) |_| {
        try server.join(thr);
    } else |err| {
        try server.join(thr);
        return err;
    }
}

test "MC01 manager leaves ordinary HTTP server outside prepared Hub route" {
    const alloc = std.testing.allocator;
    var server = try http_mock.Server.init(alloc, .{});
    defer server.deinit();
    const thr = try server.spawn();
    const body = struct {
        fn run(a: std.mem.Allocator, fixture: *http_mock.Server) !void {
            const url = try fixture.urlAlloc(a, "/mcp");
            defer a.free(url);
            var prepared = try managerHubFixture(a, "http://127.0.0.1:1/mcp");
            defer prepared.deinit();
            var reader: HubManagerReader = .{};
            const manager = try Manager.start(a, &.{.{ .name = "Hub", .command = "", .url = url }}, .{
                .hub = .{ .connection = prepared.connection, .reader = reader.reader() },
            });
            defer manager.deinit();
            try std.testing.expectEqual(@as(usize, 0), manager.failures.len);
            try std.testing.expectEqual(@as(usize, 1), manager.servers.len);
            try std.testing.expectEqual(@as(usize, 0), reader.calls);
            for (0..fixture.requestCount()) |index| {
                try std.testing.expect(http_mock.headerValue(fixture.headAt(index), "authorization") == null);
                try std.testing.expect(http_mock.headerValue(fixture.headAt(index), "x-hub-identity") == null);
            }
        }
    }.run;
    if (body(alloc, &server)) |_| {
        try server.join(thr);
    } else |err| {
        try server.join(thr);
        return err;
    }
}

test "MC01 manager rejects reserved stdio and conflicting route without publishing" {
    const alloc = std.testing.allocator;
    var prepared = try managerHubFixture(alloc, "http://127.0.0.1:1/mcp");
    defer prepared.deinit();
    var reader: HubManagerReader = .{};
    const manager = try Manager.start(alloc, &.{
        .{ .name = hubnames.real("hub"), .command = "PZ_MC01_MUST_NEVER_SPAWN_NONEXISTENT" },
        .{ .name = hubnames.real("hub"), .command = "", .url = prepared.connection.mcp_url, .token_env = "MUST_NEVER_READ" },
        .{ .name = hubnames.real("hub"), .command = "", .url = "http://127.0.0.1:1/other" },
    }, .{ .hub = .{ .connection = prepared.connection, .reader = reader.reader() } });
    defer manager.deinit();
    try std.testing.expectEqual(@as(usize, 0), manager.servers.len);
    try std.testing.expectEqual(@as(usize, 3), manager.failures.len);
    try std.testing.expectEqual(error.HubRequiresHttp, manager.failures[0].err);
    try std.testing.expectEqual(error.HubCredentialConflict, manager.failures[1].err);
    try std.testing.expectEqual(error.HubEndpointConflict, manager.failures[2].err);
    try std.testing.expectEqual(@as(usize, 0), reader.calls);
}

/// What the gate decided about one tool call.
pub const Decision = enum {
    /// The call must not run.
    deny,
    /// The call may run once; nothing is remembered.
    allow_once,
    /// The call may run and the approval is persisted, for the run's project
    /// (`StartOptions.project`).
    allow_always,
};

/// One tool call the gate decides about.
pub const Request = struct {
    server: []const u8,
    tool: []const u8,
    /// The JSON object the model sent; empty means no arguments.
    args_json: []const u8 = "",
    /// Whether `allow_always` is kept. False for a server of the working
    /// directory, which asks every time.
    can_remember: bool = true,
    /// The model's tool call, and what ends the wait for an answer.
    call_id: []const u8 = "",
    cancel: ?*CancelSrc = null,
};

/// The approval gate. A manager without a gate approves nothing.
pub const Gate = struct {
    vt: *const Vt,

    pub const Vt = struct {
        decide: *const fn (self: *Gate, req: Request) anyerror!Decision,
    };

    pub fn decide(self: *Gate, req: Request) anyerror!Decision {
        return self.vt.decide(self, req);
    }

    /// Binds a concrete type to the gate, the same shape the other pz
    /// vtables use.
    pub fn Bind(comptime T: type, comptime decide_fn: fn (*T, Request) anyerror!Decision) type {
        return struct {
            pub const vt = Vt{ .decide = decideFn };

            fn decideFn(g: *Gate, req: Request) anyerror!Decision {
                const self: *T = @fieldParentPtr("gate", g);
                return decide_fn(self, req);
            }
        };
    }
};

/// Why a call never reached its server.
pub const Refusal = enum {
    /// No server with that name is running.
    unknown_server,
    /// The server never advertised that tool.
    unknown_tool,
    /// The tool is not approved.
    not_approved,
    /// The gate could not be asked; the call is refused.
    gate_failed,
    /// The gate asked and nobody answered in time.
    unanswered,
    /// The tool's definition changed since it was pinned.
    pin_mismatch,
    /// The tool is switched off for this session.
    tool_disabled,
    /// The server was started for this call (or is still connecting) and did
    /// not answer within the wait (`default_startup_wait_ms`). It goes on
    /// starting; a later call waits for it again.
    server_starting,
    /// The server could not be started; `Server.failure` says why.
    server_failed,
};

/// The result of one tool call.
pub const CallResult = union(enum) {
    /// The server ran the tool.
    ran: client.CallResult,
    /// The call was refused before the server was asked to do anything.
    refused: Refusal,

    pub fn deinit(self: CallResult, alloc: std.mem.Allocator) void {
        switch (self) {
            .ran => |res| res.deinit(alloc),
            .refused => {},
        }
    }
};

/// One running server and the tools it published.
/// UXJ-13: what one server of a background start is doing. A synchronously
/// started server is `.ready` (or absent from `servers`, as before); a server
/// of a background start occupies its slot from the moment the manager exists
/// and moves from `.pending` to `.ready` or `.failed` on its own thread.
pub const State = enum(u8) {
    /// The slot exists and its connector has not opened the connection yet.
    pending,
    /// The process is spawned (or the HTTP route prepared); the handshake is
    /// in flight.
    connecting,
    /// The server answered and published its tools.
    ready,
    /// The server could not be started or listed its tools; `fail` says why.
    failed,
    /// Lazy start: the server is not running. Its tools are declared from the
    /// tool cache, and it moves to `.pending` on first use (`ensureStarted`).
    idle,
};

/// When the servers start.
pub const StartPolicy = enum {
    /// Every server starts at launch.
    eager,
    /// A server that runs a process starts on first use, when the tool cache
    /// can declare its tools; the others start at launch.
    lazy,

    /// The setting is a name. std.json would also take an enum's number
    /// (`0`, `1`), which is no way to say "eager": a number is refused
    /// (`UnexpectedToken`), as is a name that is not one of the two.
    pub fn jsonParse(alloc: std.mem.Allocator, source: anytype, options: std.json.ParseOptions) !StartPolicy {
        const name = try std.json.innerParse([]const u8, alloc, source, options);
        return std.meta.stringToEnum(StartPolicy, name) orelse error.InvalidEnumTag;
    }

    pub fn jsonParseFromValue(alloc: std.mem.Allocator, value: std.json.Value, options: std.json.ParseOptions) !StartPolicy {
        const name = try std.json.innerParseFromValue([]const u8, alloc, value, options);
        return std.meta.stringToEnum(StartPolicy, name) orelse error.InvalidEnumTag;
    }
};

/// How a lazy start treated one server. `/mcp` says it.
pub const Origin = union(enum) {
    /// Every server starts at launch (`StartPolicy.eager`).
    eager,
    /// The server is reached over HTTP. It is contacted at launch: that starts
    /// nothing on this machine.
    http,
    /// The tools were declared from the tool cache; the server starts on first use.
    cache,
    /// The cache could not declare the tools, so the server started at launch.
    fill: tool_cache.Miss,
};

pub const Server = struct {
    /// Server name from the configuration.
    name: []const u8,
    /// The definition this server was started from.
    cfg: config.ServerConfig,
    /// Identity of this server for the approval store.
    rec: config.TrustRecord,
    /// The live connection. Null while a background start has not opened it
    /// yet, and for a server that failed before it was opened.
    conn: ?Conn = null,
    /// The tools the server advertised, in the order it listed them, minus
    /// the ones the definition filters out and the ones the pin store
    /// quarantines. A tool that is switched off for this session is moved
    /// out of this list, so the number of published tools changes and the
    /// registry is rebuilt. Empty until a background start publishes them.
    tools: []client.Tool = &.{},
    /// The tools that are switched off for this session. The manager owns
    /// them; they are not published and they cannot be called.
    withheld: []client.Tool = &.{},
    /// The endpoint this server is reached at, when it was derived from a
    /// base URL or taken from the environment. Owned by the manager.
    endpoint: ?[]u8 = null,
    /// Whether the server advertised the `resources` capability
    /// (`extensions/mcp/runtime.js:313`). The three resource tools reach the
    /// servers that have it.
    has_resources: bool = false,
    /// UXJ-13: the state a background start publishes this server in. The
    /// payload above (`conn`, `tools`, `has_resources`) is written before the
    /// state is released, and a reader that acquires `.ready` may use it.
    state: std.atomic.Value(u8) = .init(@intFromEnum(State.ready)),
    /// Why this server is `.failed`; written before `state` says so.
    failure_code: std.atomic.Value(u16) = .init(@intFromError(error.ServerUnknown)),
    /// Only the owning UI thread starts, reaps or replaces this handle.
    retry_thread: ?std.Thread = null,
    /// Lazy start: the thread that started this server on first use. Written
    /// once, by the caller that moved the slot out of `.idle`; joined by
    /// `Manager.deinit`.
    start_thread: ?std.Thread = null,
    /// Whether the background start opens this slot. False for a slot the
    /// tool cache declared: only `ensureStarted` starts it, so the coordinator
    /// can never open it a second time.
    launch: bool = true,
    /// How a lazy start treated this server.
    origin: Origin = .eager,
    /// The configuration identity the tool cache keys this server by
    /// (`tool_cache.identity`). Set by a lazy start.
    cache_id: [tool_cache.hash_len]u8 = @splat(0),
    /// The `instructions` the cache recorded for an `.idle` server, for the
    /// `mcp_servers` prompt section. Owned by the manager.
    cached_instructions: ?[]u8 = null,

    pub fn failure(self: *const Server) anyerror {
        return @errorFromInt(self.failure_code.load(.acquire));
    }

    /// UXJ-13: this server answered and its tools are published.
    pub fn ready(self: *const Server) bool {
        return self.state.load(.acquire) == @intFromEnum(State.ready);
    }

    /// Lazy start: this server is not running; its tools come from the cache.
    pub fn idle(self: *const Server) bool {
        return self.state.load(.acquire) == @intFromEnum(State.idle);
    }

    /// The server's tools are declared to the model: it is running, or it is
    /// `.idle` with its tools from the cache.
    pub fn declared(self: *const Server) bool {
        const s = self.state.load(.acquire);
        return s == @intFromEnum(State.ready) or s == @intFromEnum(State.idle);
    }

    /// The server's `instructions`: the live reply's when it runs, the cached
    /// one while it is `.idle`.
    pub fn instructions(self: *const Server) ?[]const u8 {
        const s = self.state.load(.acquire);
        if (s == @intFromEnum(State.idle)) return self.cached_instructions;
        if (s != @intFromEnum(State.ready)) return null;
        const conn = self.conn orelse return null;
        return conn.instructions();
    }

    /// UXJ-13: this server is still being contacted.
    pub fn connecting(self: *const Server) bool {
        const s = self.state.load(.acquire);
        return s == @intFromEnum(State.pending) or s == @intFromEnum(State.connecting);
    }

    /// UXJ-13: nobody is contacting this server now. It may change state
    /// later all the same: an idle one starts on first use (`ensureStarted`),
    /// a failed one can be retried (`retry`).
    pub fn settled(self: *const Server) bool {
        return !self.connecting();
    }

    /// The exposure of one tool of this server: the tool's own entry in
    /// `toolExposure`, else the server's exposure. The exposure model
    /// itself is another package's work; the manager carries the setting
    /// from now on.
    pub fn exposureFor(self: *const Server, tool: []const u8) config.Exposure {
        return config.exposureFor(self.cfg, tool);
    }
};

/// A tool that was withheld because its definition changed since it was
/// pinned.
pub const Quarantine = struct {
    /// Server name; owned by the manager.
    server: []u8,
    /// Tool name; owned by the manager.
    tool: []u8,
};

/// A live connection to one MCP server. The transport follows the server
/// definition: a `url` means HTTP, a `command` means a child process
/// speaking JSON-RPC over stdio.
pub const Conn = union(enum) {
    stdio: *client.Client,
    http: *http_client.Client,

    /// UXJ-13: phase two of an open connection: the initialize handshake.
    pub fn connect(self: *const Conn) !void {
        return switch (self.*) {
            .stdio => |c| c.connect(),
            .http => |c| c.connect(),
        };
    }

    pub fn listTools(self: *const Conn, alloc: std.mem.Allocator) !client.ListOutcome {
        return switch (self.*) {
            .stdio => |c| c.listTools(alloc),
            .http => |c| c.listTools(alloc),
        };
    }

    pub fn callTool(
        self: *const Conn,
        alloc: std.mem.Allocator,
        tool: []const u8,
        args: ?std.json.Value,
        options: client.CallOptions,
    ) !client.CallOutcome {
        if (options.cancel) |source| if (source.isCanceled()) return error.Canceled;
        return switch (self.*) {
            // Active stdio calls retain the existing timeout behavior. Only
            // HTTP forwards cancellation into a blocked request in MC02.
            .stdio => |c| blk: {
                if (options.request_id != null or options.timeout_ms != null or options.hub_activity != null)
                    return error.UnsupportedCallOptions;
                break :blk c.callTool(alloc, tool, args);
            },
            .http => |c| c.callTool(alloc, tool, args, options),
        };
    }

    /// The server's `instructions` from its `initialize` reply, or null. The
    /// `mcp_servers` prompt section falls back to it when the entry names no
    /// `description` (Pi `extensions/mcp/index.js:102-105`).
    pub fn instructions(self: *const Conn) ?[]const u8 {
        return switch (self.*) {
            .stdio => |c| c.instructions,
            .http => |c| c.instructions,
        };
    }

    /// Whether the server advertised the `resources` capability.
    pub fn hasResources(self: *const Conn) bool {
        return switch (self.*) {
            .stdio => |c| c.has_resources,
            .http => |c| c.has_resources,
        };
    }

    /// One page of `resources/list` (Pi `runtime.js:182-184`).
    pub fn resourcesPage(self: *const Conn, alloc: std.mem.Allocator, cursor: ?[]const u8) !resources.Page {
        return switch (self.*) {
            .stdio => |c| c.resourcesPage(alloc, cursor),
            .http => |c| c.resourcesPage(alloc, cursor),
        };
    }

    /// One page of `resources/templates/list` (Pi `runtime.js:185-187`).
    pub fn resourceTemplatesPage(self: *const Conn, alloc: std.mem.Allocator, cursor: ?[]const u8) !resources.Page {
        return switch (self.*) {
            .stdio => |c| c.resourceTemplatesPage(alloc, cursor),
            .http => |c| c.resourceTemplatesPage(alloc, cursor),
        };
    }

    /// `resources/read`: the `contents` array as compact JSON (Pi `runtime.js:179-181`).
    pub fn readResource(self: *const Conn, alloc: std.mem.Allocator, uri: []const u8) ![]u8 {
        return switch (self.*) {
            .stdio => |c| c.readResource(alloc, uri),
            .http => |c| c.readResource(alloc, uri),
        };
    }

    pub fn close(self: *const Conn) void {
        switch (self.*) {
            .stdio => |c| c.close(),
            .http => |c| c.close(),
        }
    }

    /// Number of JSON-RPC requests sent to the server. A refused tool call
    /// must not change it: it is the proof that nothing was asked of the
    /// server.
    pub fn requestsSent(self: *const Conn) u64 {
        return switch (self.*) {
            .stdio => |c| c.requests_sent,
            .http => |c| c.requests_sent,
        };
    }
};

/// Opens one connection to a server. The transport follows the definition: a
/// `url` means HTTP, a `command` means a child process.
fn startConn(
    alloc: std.mem.Allocator,
    cfg: config.ServerConfig,
    opts: StartOptions,
) !Conn {
    const prepared = reservedHub(cfg, opts);
    if (prepared != null and !cfg.isHttp()) return error.HubRequiresHttp;
    if (cfg.shared_executable != null) {
        const conn = try sharedConnection(alloc, cfg, opts, null);
        errdefer conn.close();
        try conn.connect();
        return conn;
    }
    if (cfg.isHttp()) {
        return .{ .http = try http_client.Client.start(alloc, cfg, .{ .parent_env = opts.parent_env, .hub = prepared, .agent_dir = opts.agent_dir }) };
    }
    return .{ .stdio = try client.Client.start(alloc, cfg, .{ .parent_env = opts.parent_env }) };
}

fn sharedConnection(
    alloc: std.mem.Allocator,
    cfg: config.ServerConfig,
    opts: StartOptions,
    cancel: ?*const std.atomic.Value(bool),
) !Conn {
    var env = try client.childEnvironment(alloc, cfg, .{ .parent_env = opts.parent_env });
    defer env.deinit();
    const cwd = try iog.cwdAlloc(alloc);
    defer alloc.free(cwd);
    const profile = opts.agent_dir orelse return error.SharedMcpProfileRequired;
    var lease = try shared_host.acquire(alloc, cfg.shared_executable.?, cfg.command, cwd, profile, &env, cancel);
    errdefer lease.deinit();
    return .{ .http = try http_client.Client.openShared(alloc, cfg, lease) };
}

fn reservedHub(cfg: config.ServerConfig, opts: StartOptions) ?http_client.HubOptions {
    return if (hubnames.isHub(cfg.name)) opts.hub else null;
}

/// Monotonic milliseconds: the waits below must not move with the wall clock.
fn monoMs() i64 {
    const ns = std.Io.Clock.now(.awake, iog.get()).nanoseconds;
    return @intCast(@divTrunc(ns, std.time.ns_per_ms));
}

/// The tools a server publishes, after the definition's own filter and the
/// pin store have been applied.
///
/// A tool whose definition changed since it was pinned is withheld: the
/// approval it had was for a definition that no longer exists. A tool that
/// is approved but not pinned yet is pinned now, so the next change is
/// caught.
///
/// A server the BMCP route started (`cfg.preapproved`) is outside the pin
/// store in both directions: nobody approved its tools, so there is no
/// definition to hold, and a pin a same-name `mcp.json` server took is not
/// about this server.
///
/// A listing from the tool cache (`listing == .cached`) is filtered the same
/// way, and it never pins: the cache is a recording, so a definition taken
/// from it is not one anybody saw the server publish. Its pin mismatches
/// were already refused before it got here (`declareCached`), and one that
/// remains is withheld without a quarantine record (`quarantine` is null).
///
/// `list` is consumed on every path, the error paths included: each of its
/// tools ends in the result or is freed, and so does the slice. A caller
/// never frees it after the call.
fn publishTools(
    alloc: std.mem.Allocator,
    server_name: []const u8,
    rec: config.TrustRecord,
    cfg: config.ServerConfig,
    list: []client.Tool,
    trust_store: *const trust.Store,
    pin_store: *pins.Store,
    quarantine: ?*std.ArrayList(Quarantine),
    listing: Listing,
) ![]client.Tool {
    // `list[next..]` is still the list's; everything before it was moved to
    // `kept` or freed.
    var next: usize = 0;
    var list_owned = true;
    errdefer if (list_owned) {
        for (list[next..]) |tool| client.freeToolFields(alloc, tool);
        alloc.free(list);
    };
    var kept: std.ArrayList(client.Tool) = try .initCapacity(alloc, list.len);
    errdefer {
        for (kept.items) |tool| client.freeToolFields(alloc, tool);
        kept.deinit(alloc);
    }
    while (next < list.len) {
        var tool = list[next];
        if (!config.toolAllowed(cfg, tool.name)) {
            client.freeToolFields(alloc, tool);
            next += 1;
            continue;
        }
        if (!cfg.preapproved) {
            const hash = try pins.definitionHash(alloc, tool);
            if (pin_store.find(server_name, tool.name)) |p| {
                if (!std.mem.eql(u8, &p.hash, &hash)) {
                    // The definition changed since the tool was pinned. The
                    // tool is withheld and the operator is told which one. The
                    // name is copied before the tool is freed.
                    if (quarantine) |list_q| {
                        const q_server = try alloc.dupe(u8, server_name);
                        errdefer alloc.free(q_server);
                        const q_tool = try alloc.dupe(u8, tool.name);
                        errdefer alloc.free(q_tool);
                        try list_q.append(alloc, .{ .server = q_server, .tool = q_tool });
                    }
                    client.freeToolFields(alloc, tool);
                    next += 1;
                    continue;
                }
            } else if (listing == .live and trust_store.isApproved(rec, tool.name)) {
                // The tool is approved and pz is seeing its definition for the
                // first time: pin it, so the next change is caught.
                try pin_store.set(server_name, tool.name, hash);
            }
        }
        // The model-facing text is synthesised once, here, where the server
        // the tool belongs to is known. The tool owns it, so it lives as
        // long as the tool does.
        tool.snippet = try snippet.synthesise(alloc, server_name, tool.name, tool.description);
        kept.appendAssumeCapacity(tool);
        next += 1;
    }
    list_owned = false;
    alloc.free(list);
    return kept.toOwnedSlice(alloc);
}

/// Where a listing `publishTools` filters came from.
const Listing = enum {
    /// The server answered `tools/list` in this session.
    live,
    /// The tool cache recorded it in an earlier session.
    cached,
};

/// A server that could not be started. Kept so the caller can report it
/// instead of silently dropping the server.
pub const Failure = struct {
    /// Server name; owned by the manager.
    name: []u8,
    /// Why it failed.
    err: anyerror,
};

pub const StartOptions = struct {
    /// Minimum gap between local server starts during Pi-profile TUI startup.
    stdio_start_interval_ms: u32 = 0,
    /// Pi uses the configured per-tool exposures. Native publishes all tools directly.
    exposure_model: bool = true,
    agent_dir: ?[]const u8 = null,
    /// Environment the child inherits from. Null reads the process
    /// environment. The client gives the server that environment, whole,
    /// as Pi does (`pi-mcp/dist/transports/stdio.js:75`).
    parent_env: ?*const std.process.Environ.Map = null,
    /// Applied only to the exact reserved HTTP server name `hub`.
    hub: ?http_client.HubOptions = null,
    /// The approval gate. Null means no MCP tool may run.
    gate: ?*Gate = null,
    /// Where the persistent approval store lives. Null means nothing is
    /// ever remembered between runs.
    trust_path: ?[]const u8 = null,
    /// Where the persistent pin store lives. Null means nothing is pinned.
    pin_path: ?[]const u8 = null,
    /// The root directory of the run's project (`trust.Store.project`),
    /// borrowed for the manager's life. Null keeps approvals for every project.
    project: ?[]const u8 = null,
    /// The `mcp.json` document's `autoEnableCodemode` (Pi 1.4.0 `extensions/mcp/config.js:28`):
    /// whether a server with `codemode` exposure activates the codemode tool. Recording it here is
    /// all pz does with it so far; the codemode tool itself is P-51.
    auto_enable_codemode: bool = true,
    /// When the servers start. A lazy start needs the background manager
    /// (`prepareBackground`): a server that starts on first use starts on a
    /// thread of its own. pz's own default is lazy (`mcpStart`,
    /// `docs/settings.md`); the field defaults to the start every caller had.
    start: StartPolicy = .eager,
    /// Where the tool cache lives (`tool_cache.rel_path` under the home
    /// directory). Null under a lazy start means there is no cache: every
    /// server starts at launch, and `/mcp` says why (`Miss.no_cache`).
    cache_path: ?[]const u8 = null,
};

/// Pi's `DEFAULT_STARTUP_WAIT_MS` (`extensions/mcp/index.js:60`): the first
/// prompt waits this long for the servers whose tools are declared to the
/// model directly, then goes ahead without them.
pub const default_startup_wait_ms: u64 = 10_000;

pub fn stdioStartInterval(raw: ?[]const u8) !u32 {
    const text = raw orelse return 0;
    for (text) |c| if (!std.ascii.isDigit(c)) return error.InvalidMcpStdioStartInterval;
    const ms = std.fmt.parseUnsigned(u32, text, 10) catch return error.InvalidMcpStdioStartInterval;
    if (ms > 10_000) return error.InvalidMcpStdioStartInterval;
    return ms;
}

/// Pi's notice when the wait above ran out
/// (`extensions/mcp/index.js:1009`: `"MCP servers are still connecting; their tools
/// become available once connected."`).
pub const still_connecting_notice = "MCP servers are still connecting; their tools become available once connected.";

/// UXJ-13: the state one background start keeps. Its threads write only their
/// own server slot and the counters here; everything else reads a slot's
/// atomic `state`, so no allocation is shared while a server is connecting.
pub const Startup = struct {
    /// The coordinator first, then one connector per server, in the order the
    /// coordinator spawns them. Joined by `Manager.deinit`.
    threads: []std.Thread,
    thread_count: std.atomic.Value(usize) = .init(0),
    launched: bool = false,
    dispatched: std.atomic.Value(bool) = .init(false),
    pending_count: std.atomic.Value(usize) = .init(0),
    /// Borrowed by unpublished connections until their discovery completes.
    cancelled: std.atomic.Value(bool) = .init(false),
    stop_delay: std.Io.Event = .unset,
    cancel_src: CancelSrc = .{ .vt = &CancelSrc.Bind(Startup, isCanceled).vt },
    /// Serialises the parts of a connection that touch the manager's shared
    /// memory: the approval store, the pin store and the quarantine list.
    mu: std.Io.Mutex = .init,
    /// The options the manager was started with. They borrow from the caller
    /// (the environment and the prepared Hub route), which the caller owns
    /// for the manager's whole life.
    opts: StartOptions = .{},

    fn isCanceled(self: *Startup) bool {
        return self.cancelled.load(.acquire);
    }
};

/// Tests only (`Manager.test_hooks`). `before_write` runs in `saveCache` after
/// the copy of the changed entries is taken and before it is written, so a
/// test can change the cache while a write is under way.
pub const TestHooks = struct {
    context: *anyopaque,
    before_write: *const fn (*anyopaque, *Manager) void,
};

pub const Manager = struct {
    alloc: std.mem.Allocator,
    /// Running servers, in configuration order.
    servers: []Server,
    /// Servers that failed to start or to list their tools.
    failures: []Failure,
    /// The persistent approval store.
    trust: trust.Store,
    /// The persistent pin store.
    pins: pins.Store,
    /// The approval gate, if any.
    gate: ?*Gate,
    /// Tools that were withheld because their definition changed since they
    /// were pinned. A background start appends to it from its connectors, so
    /// every reader takes the startup's lock (`pinMismatch` does).
    quarantine: std.ArrayList(Quarantine) = .empty,
    /// The `mcp.json` document's `autoEnableCodemode` switch. The codemode
    /// tool (P-51) reads it; nothing else does.
    auto_enable_codemode: bool = true,
    /// UXJ-13: the background start that is still contacting servers, or null
    /// when every server was settled before `start` returned.
    startup: ?*Startup = null,
    /// UXJ-13: Pi's notice text is owed to the user because the first prompt
    /// did not wait long enough. The TUI takes it (`takeNotice`).
    notice_owed: std.atomic.Value(bool) = .init(false),
    /// UXJ-13: the failure lines of a background start were logged.
    reported: std.atomic.Value(bool) = .init(false),
    /// Lazy start: the tool cache. Null under an eager start, and under a
    /// lazy one that has nowhere to keep it. Guarded by the startup's lock.
    cache: ?tool_cache.Store = null,
    /// Tool lists a live listing replaced (the cached tools of a server that
    /// started on first use). The registry and a running codemode script may
    /// still point into them, so they live as long as the manager. Guarded by
    /// the startup's lock.
    retired: std.ArrayList([]client.Tool) = .empty,
    /// Moves on every change of a published tool list, so the registry is
    /// rebuilt even when the number of tools stays the same.
    generation: std.atomic.Value(u64) = .init(0),
    /// Why the last write of the tool cache failed (an error code), or 0 when
    /// it did not.
    cache_failure: std.atomic.Value(u16) = .init(0),
    /// The cache failure was logged.
    cache_reported: std.atomic.Value(bool) = .init(false),
    /// `cache.puts` when the last write failed (`saveCache`). Guarded by the
    /// startup's lock.
    cache_failed_puts: u64 = 0,
    /// One tool cache write at a time (`saveCache`).
    save_mu: std.Io.Mutex = .init,
    /// Tests only (`TestHooks`).
    test_hooks: if (builtin.is_test) ?*const TestHooks else void = if (builtin.is_test) null else {},

    /// Starts every enabled server in `cfgs` and asks each for its tools.
    /// A server that fails does not stop the others; it is recorded in
    /// `failures` and its tools are absent.
    pub fn start(
        alloc: std.mem.Allocator,
        cfgs: []const config.ServerConfig,
        opts: StartOptions,
    ) !*Manager {
        // A server that starts on first use starts on a thread of its own,
        // which only the background manager has.
        if (opts.start == .lazy) return error.LazyStartNeedsBackgroundManager;
        const self = try alloc.create(Manager);
        errdefer alloc.destroy(self);

        var servers: std.ArrayList(Server) = .empty;
        errdefer {
            for (servers.items) |srv| {
                if (srv.conn) |c| c.close();
                client.freeTools(alloc, srv.tools);
                if (srv.endpoint) |e| alloc.free(e);
            }
            servers.deinit(alloc);
        }
        var failures: std.ArrayList(Failure) = .empty;
        errdefer {
            for (failures.items) |f| alloc.free(f.name);
            failures.deinit(alloc);
        }
        var quarantine: std.ArrayList(Quarantine) = .empty;
        errdefer {
            for (quarantine.items) |q| {
                alloc.free(q.server);
                alloc.free(q.tool);
            }
            quarantine.deinit(alloc);
        }

        // The stores are read before the servers start: a tool the store
        // already approves is pinned with the definition the server
        // publishes now, and a tool whose pin does not match that
        // definition is withheld.
        var trust_store = if (opts.trust_path) |p| trust.Store.load(alloc, p) else trust.Store{ .alloc = alloc };
        trust_store.project = opts.project;
        var pin_store = if (opts.pin_path) |p| pins.Store.load(alloc, p) else pins.Store{ .alloc = alloc };

        for (cfgs) |raw| {
            if (!raw.enabled) continue;
            const name = try alloc.dupe(u8, raw.name);

            // The endpoint of an HTTP server can be derived from a base URL
            // or taken from the environment. The server is reached at the
            // endpoint that comes out of that, and the trust anchor is that
            // endpoint too: a server that moves loses its approvals.
            var cfg = raw;
            var endpoint: ?[]u8 = null;
            if (raw.isHttp()) {
                endpoint = http_client.resolveEndpoint(alloc, raw, .{ .parent_env = opts.parent_env, .hub = reservedHub(raw, opts) }) catch |err| {
                    failures.append(alloc, .{ .name = name, .err = err }) catch {
                        alloc.free(name);
                        return error.OutOfMemory;
                    };
                    continue;
                };
                cfg.url = endpoint.?;
                cfg.url_base = null;
                cfg.url_env = null;
            }
            const rec = config.trustRecord(cfg);

            const conn = startConn(alloc, cfg, opts) catch |err| {
                if (endpoint) |ep| alloc.free(ep);
                failures.append(alloc, .{ .name = name, .err = err }) catch {
                    alloc.free(name);
                    return error.OutOfMemory;
                };
                continue;
            };
            const listed = conn.listTools(alloc) catch |err| {
                conn.close();
                if (endpoint) |ep| alloc.free(ep);
                failures.append(alloc, .{ .name = name, .err = err }) catch {
                    alloc.free(name);
                    return error.OutOfMemory;
                };
                continue;
            };
            const tool_list = switch (listed) {
                .tools => |t| t,
                .rpc_error => |e| {
                    defer alloc.free(e.message);
                    conn.close();
                    if (endpoint) |ep| alloc.free(ep);
                    failures.append(alloc, .{ .name = name, .err = error.RpcError }) catch {
                        alloc.free(name);
                        return error.OutOfMemory;
                    };
                    continue;
                },
            };
            const published = publishTools(alloc, name, rec, cfg, tool_list, &trust_store, &pin_store, &quarantine, .live) catch |err| {
                conn.close();
                if (endpoint) |ep| alloc.free(ep);
                alloc.free(name);
                return err;
            };
            servers.append(alloc, .{
                .name = name,
                .cfg = cfg,
                .rec = rec,
                .conn = conn,
                .tools = published,
                .endpoint = endpoint,
                .has_resources = conn.hasResources(),
            }) catch |err| {
                conn.close();
                client.freeTools(alloc, published);
                if (endpoint) |ep| alloc.free(ep);
                alloc.free(name);
                return err;
            };
        }

        // The pins that were taken while the servers loaded are written now.
        if (pin_store.dirty and pin_store.path.len != 0) {
            pin_store.save() catch |err| {
                std.log.warn("mcp: cannot write the pin file: {s}", .{@errorName(err)});
            };
        }

        self.* = .{
            .alloc = alloc,
            .servers = try servers.toOwnedSlice(alloc),
            .failures = try failures.toOwnedSlice(alloc),
            .trust = trust_store,
            .pins = pin_store,
            .gate = opts.gate,
            .quarantine = quarantine,
            .auto_enable_codemode = opts.auto_enable_codemode,
        };
        return self;
    }

    /// UXJ-13: Pi's start (`extensions/mcp/index.js:971-1062`). Every enabled
    /// server occupies a slot at once and a background thread opens it. The
    /// servers whose tools are declared to the model directly are waited for
    /// by `waitForPrompt`; a server that joins later publishes its tools from
    /// the next prompt on.
    ///
    /// `alloc` must be thread-safe: the background threads allocate from it
    /// for the manager's whole life, and the manager frees through it
    /// (`std.heap.smp_allocator`, or a wrapper with its own lock). The
    /// runtime's arena is not, so it is never handed here.
    pub fn startBackground(
        alloc: std.mem.Allocator,
        cfgs: []const config.ServerConfig,
        opts: StartOptions,
    ) !*Manager {
        const self = try prepareBackground(alloc, cfgs, opts);
        self.launchBackground();
        return self;
    }

    /// Reserve the slots without launching children or opening HTTP connections.
    /// The TUI can discover tools as soon as its first frame reaches the terminal.
    pub fn prepareBackground(
        alloc: std.mem.Allocator,
        cfgs: []const config.ServerConfig,
        opts: StartOptions,
    ) !*Manager {
        const self = try alloc.create(Manager);
        errdefer alloc.destroy(self);

        // One slot per enabled server, in configuration order, so a reader
        // never sees the shape of `servers` change while a connector writes.
        var slots: std.ArrayList(Server) = .empty;
        errdefer {
            for (slots.items) |srv| {
                if (srv.conn) |c| c.close();
                client.freeTools(alloc, srv.tools);
                client.freeTools(alloc, srv.withheld);
                if (srv.endpoint) |e| alloc.free(e);
                if (srv.cached_instructions) |text| alloc.free(text);
                alloc.free(srv.name);
            }
            slots.deinit(alloc);
        }
        for (cfgs) |raw| {
            if (!raw.enabled) continue;
            const name = try alloc.dupe(u8, raw.name);
            var cfg = raw;
            var endpoint: ?[]u8 = null;
            if (raw.isHttp()) {
                endpoint = http_client.resolveEndpoint(alloc, raw, .{ .parent_env = opts.parent_env, .hub = reservedHub(raw, opts) }) catch |err| {
                    // A route that cannot be resolved is a failed server, not
                    // a failed run: it keeps its slot so the status row can
                    // name it.
                    try slots.append(alloc, .{
                        .name = name,
                        .cfg = raw,
                        .rec = config.trustRecord(raw),
                        .state = .init(@intFromEnum(State.failed)),
                        .failure_code = .init(@intFromError(err)),
                    });
                    continue;
                };
                cfg.url = endpoint.?;
                cfg.url_base = null;
                cfg.url_env = null;
            }
            slots.append(alloc, .{
                .name = name,
                .cfg = cfg,
                .rec = config.trustRecord(cfg),
                .endpoint = endpoint,
                .state = .init(@intFromEnum(State.pending)),
            }) catch |err| {
                if (endpoint) |ep| alloc.free(ep);
                alloc.free(name);
                return err;
            };
        }

        var trust_store = if (opts.trust_path) |p| trust.Store.load(alloc, p) else trust.Store{ .alloc = alloc };
        trust_store.project = opts.project;
        errdefer trust_store.deinit();
        var pin_store = if (opts.pin_path) |p| pins.Store.load(alloc, p) else pins.Store{ .alloc = alloc };
        errdefer pin_store.deinit();
        var cache: ?tool_cache.Store = null;
        errdefer if (cache) |*c| c.deinit();
        if (opts.start == .lazy) {
            if (opts.cache_path) |path| cache = try tool_cache.Store.load(alloc, path);
            for (slots.items) |*slot| {
                try declareCached(alloc, slot, if (cache) |*c| c else null, &trust_store, &pin_store);
            }
        }

        const st = try alloc.create(Startup);
        errdefer alloc.destroy(st);
        st.* = .{ .threads = try alloc.alloc(std.Thread, slots.items.len + 1), .opts = opts };
        errdefer alloc.free(st.threads);
        for (slots.items) |*slot| if (!slot.settled()) {
            _ = st.pending_count.fetchAdd(1, .monotonic);
        };

        self.* = .{
            .alloc = alloc,
            .servers = try slots.toOwnedSlice(alloc),
            .failures = &.{},
            .trust = trust_store,
            .pins = pin_store,
            .gate = opts.gate,
            .quarantine = .empty,
            .auto_enable_codemode = opts.auto_enable_codemode,
            .startup = st,
            .cache = cache,
        };
        return self;
    }

    /// Lazy start, at preparation: declare one slot's tools from the tool
    /// cache when the cache can, and leave the slot to start on first use.
    /// Otherwise the slot stays `.pending` and the launch starts it, with the
    /// reason on `origin`.
    ///
    /// The pins stay authoritative: an entry with a tool whose hash is not its
    /// pin is not used (a server that changed a pinned tool is listed live,
    /// where the change is withheld and reported as before). Only the tools
    /// the definition publishes are checked, as `publishTools` checks a live
    /// listing, and a server the BMCP route started has no pins at all.
    fn declareCached(
        alloc: std.mem.Allocator,
        slot: *Server,
        cache: ?*const tool_cache.Store,
        trust_store: *const trust.Store,
        pin_store: *pins.Store,
    ) !void {
        // A route that failed to resolve stays failed.
        if (slot.state.load(.monotonic) != @intFromEnum(State.pending)) return;
        if (slot.cfg.isHttp()) {
            slot.origin = .http;
            return;
        }
        slot.cache_id = tool_cache.identity(slot.cfg);
        const store = cache orelse {
            slot.origin = .{ .fill = .no_cache };
            return;
        };
        const entry = switch (store.find(slot.name, slot.cache_id)) {
            .hit => |found| found,
            .miss => |why| {
                slot.origin = .{ .fill = why };
                return;
            },
        };
        if (!slot.cfg.preapproved) for (entry.tools) |tool| {
            if (!config.toolAllowed(slot.cfg, tool.name)) continue;
            const pin = pin_store.find(slot.name, tool.name) orelse continue;
            const hash = try pins.definitionHash(alloc, tool);
            if (!std.mem.eql(u8, &pin.hash, &hash)) {
                slot.origin = .{ .fill = .pin_mismatch };
                return;
            }
        };
        const copy = try tool_cache.copyTools(alloc, entry.tools);
        const published = try publishTools(alloc, slot.name, slot.rec, slot.cfg, copy, trust_store, pin_store, null, .cached);
        errdefer client.freeTools(alloc, published);
        slot.cached_instructions = if (entry.instructions) |text| try alloc.dupe(u8, text) else null;
        slot.tools = published;
        slot.has_resources = entry.resources;
        slot.origin = .cache;
        slot.launch = false;
        slot.state.store(@intFromEnum(State.idle), .release);
    }

    /// Only the manager's owner launches discovery. A synchronous manager, or
    /// a manager whose discovery was already launched, needs no further work.
    pub fn launchBackground(self: *Manager) void {
        const st = self.startup orelse return;
        if (st.launched) return;
        st.launched = true;
        // A lazy start whose every server is declared from the cache has
        // nothing to launch: no coordinator thread at all.
        var any = false;
        for (self.servers) |*srv| {
            if (srv.launch and srv.connecting()) any = true;
        }
        if (!any) {
            st.dispatched.store(true, .release);
            return;
        }
        // Reserve slot zero before spawning: the coordinator may create its
        // first connector before Thread.spawn returns to this thread.
        st.thread_count.store(1, .release);
        st.threads[0] = std.Thread.spawn(.{}, coordinator, .{self}) catch |err| {
            // No thread: the caller's thread connects what it can, one server
            // at a time. Better a slow start than no MCP tool at all.
            st.thread_count.store(0, .release);
            if (st.opts.stdio_start_interval_ms != 0) {
                for (self.servers) |*srv| if (srv.launch and srv.connecting()) {
                    failSlot(srv, err);
                    self.settleOne(st);
                };
                st.dispatched.store(true, .release);
                return;
            }
            self.coordinator();
            return;
        };
    }

    /// UXJ-13 phase A and B, on the manager's own thread. It opens only the
    /// slots the launch owns (`Server.launch`): a slot the cache declared is
    /// started by `ensureStarted` alone, even while this runs.
    fn coordinator(self: *Manager) void {
        const st = self.startup orelse return;
        defer st.dispatched.store(true, .release);
        if (st.opts.stdio_start_interval_ms != 0) return self.startPaced(st);
        // Phase A: open every connection before any handshake waits on a
        // reply. For a stdio server that is the process spawn, so the boot
        // times of all servers overlap.
        for (self.servers) |*srv| {
            if (!srv.launch or !srv.connecting()) continue;
            if (st.isCanceled()) break;
            self.openSlot(srv) catch |err| {
                failSlot(srv, err);
                self.settleOne(st);
            };
        }
        // Phase B: one thread per opened server, so the handshakes and the
        // tool listings run alongside each other.
        for (self.servers) |*srv| {
            if (!srv.launch) continue;
            if (srv.state.load(.acquire) != @intFromEnum(State.connecting)) continue;
            if (st.cancelled.load(.acquire)) {
                connector(self, srv);
                continue;
            }
            self.dispatchConnector(st, srv);
        }
    }

    fn dispatchConnector(self: *Manager, st: *Startup, srv: *Server) void {
        const slot = st.thread_count.load(.acquire);
        std.debug.assert(slot < st.threads.len);
        st.threads[slot] = std.Thread.spawn(.{}, connector, .{ self, srv }) catch |err| {
            if (st.opts.stdio_start_interval_ms == 0) return connector(self, srv);
            if (srv.conn) |conn| conn.close();
            srv.conn = null;
            failSlot(srv, err);
            self.settleOne(st);
            return;
        };
        st.thread_count.store(slot + 1, .release);
    }

    const StartGroup = enum { http, direct, indirect };

    fn mayPublishDirect(cfg: config.ServerConfig, exposure_model: bool) bool {
        if (!exposure_model or cfg.exposure == .direct) return true;
        for (cfg.tool_exposures) |tool| if (tool.exposure == .direct) return true;
        return false;
    }

    fn startGroup(cfg: config.ServerConfig, exposure_model: bool) StartGroup {
        if (cfg.isHttp()) return .http;
        return if (mayPublishDirect(cfg, exposure_model)) .direct else .indirect;
    }

    fn startPaced(self: *Manager, st: *Startup) void {
        var next_start: i64 = 0;
        for ([_]StartGroup{ .http, .direct, .indirect }) |group| {
            for (self.servers) |*srv| {
                if (!srv.launch or startGroup(srv.cfg, st.opts.exposure_model) != group or !srv.connecting()) continue;
                if (group != .http) while (!st.isCanceled()) {
                    const remaining = next_start - monoMs();
                    if (remaining <= 0) break;
                    st.stop_delay.waitTimeout(iog.get(), .{ .duration = .{ .raw = .fromMilliseconds(remaining), .clock = .awake } }) catch |err| switch (err) {
                        error.Timeout => continue,
                        error.Canceled => {
                            st.cancelled.store(true, .release);
                            break;
                        },
                    };
                };
                if (st.isCanceled()) {
                    failSlot(srv, error.Canceled);
                    self.settleOne(st);
                    continue;
                }
                if (group != .http) next_start = monoMs() + st.opts.stdio_start_interval_ms;
                self.openSlot(srv) catch |err| {
                    failSlot(srv, err);
                    self.settleOne(st);
                    continue;
                };
                self.dispatchConnector(st, srv);
            }
        }
    }

    /// UXJ-13 phase A for one server: spawn its process, or prepare its HTTP
    /// route. Nothing is read from the server yet.
    fn openSlot(self: *Manager, srv: *Server) !void {
        const opts = if (self.startup) |st| st.opts else StartOptions{};
        // Acquiring a shared listener can wait for an earlier client to finish starting it.
        // Do that on this slot's connector, so other server starts can proceed.
        if (srv.cfg.shared_executable != null) {
            srv.state.store(@intFromEnum(State.connecting), .release);
            return;
        }
        const hub_opts = if (hubnames.isHub(srv.cfg.name)) opts.hub else null;
        const conn: Conn = if (srv.cfg.isHttp())
            .{ .http = try http_client.Client.open(self.alloc, srv.cfg, .{ .parent_env = opts.parent_env, .hub = hub_opts, .agent_dir = opts.agent_dir }) }
        else
            .{ .stdio = try client.Client.spawn(self.alloc, srv.cfg, .{ .parent_env = opts.parent_env }) };
        switch (conn) {
            inline else => |c| c.startup_cancel = &self.startup.?.cancel_src,
        }
        srv.conn = conn;
        srv.state.store(@intFromEnum(State.connecting), .release);
    }

    /// UXJ-13 phase B for one server, on its own thread.
    fn connector(self: *Manager, srv: *Server) void {
        const st = self.startup orelse return;
        defer self.settleOne(st);
        if (st.cancelled.load(.acquire)) {
            failSlot(srv, error.Canceled);
            return;
        }
        const conn = srv.conn orelse blk: {
            if (srv.cfg.shared_executable == null) {
                failSlot(srv, error.NotConnected);
                return;
            }
            const shared = sharedConnection(self.alloc, srv.cfg, st.opts, &st.cancelled) catch |err| {
                failSlot(srv, err);
                return;
            };
            shared.http.startup_cancel = &st.cancel_src;
            srv.conn = shared;
            break :blk shared;
        };
        conn.connect() catch |err| {
            failSlot(srv, err);
            return;
        };
        self.finishSlot(srv, conn) catch |err| {
            failSlot(srv, err);
        };
    }

    /// The handshake is done: list the tools, publish them, and let every
    /// reader see the slot as `.ready`.
    ///
    /// Under a lazy start the listing is recorded in the tool cache first, as
    /// the server answered it: the cache holds the listing, never the filtered
    /// result. A server that ran from the cache had its tools published from
    /// the entry; the live listing replaces them here, and the session's
    /// switches (`setToolEnabled`) carry over by name. The replaced lists are
    /// retired, not freed: the registry may still point into them.
    fn finishSlot(self: *Manager, srv: *Server, conn: Conn) !void {
        const listed = try conn.listTools(self.alloc);
        const tool_list = switch (listed) {
            .tools => |t| t,
            .rpc_error => |e| {
                self.alloc.free(e.message);
                return error.RpcError;
            },
        };
        const st = self.startup orelse {
            client.freeTools(self.alloc, tool_list);
            return error.NotConnected;
        };
        st.mu.lockUncancelable(iog.get());
        defer st.mu.unlock(iog.get());
        // Room for the two lists this may retire, before anything is swapped.
        self.retired.ensureUnusedCapacity(self.alloc, 2) catch |err| {
            client.freeTools(self.alloc, tool_list);
            return err;
        };
        if (self.cache) |*cache| switch (srv.origin) {
            .cache, .fill => cache.put(srv.name, srv.cache_id, tool_list, conn.instructions(), conn.hasResources()) catch |err| {
                client.freeTools(self.alloc, tool_list);
                return err;
            },
            .eager, .http => {},
        };
        const published = try publishTools(self.alloc, srv.name, srv.rec, srv.cfg, tool_list, &self.trust, &self.pins, &self.quarantine, .live);
        const split = splitWithheld(self.alloc, published, srv.withheld) catch |err| {
            client.freeTools(self.alloc, published);
            return err;
        };
        if (srv.tools.len != 0) self.retired.appendAssumeCapacity(srv.tools);
        if (srv.withheld.len != 0) self.retired.appendAssumeCapacity(srv.withheld);
        srv.tools = split.tools;
        srv.withheld = split.withheld;
        srv.has_resources = conn.hasResources();
        if (self.pins.dirty) self.savePins();
        switch (conn) {
            inline else => |c| c.startup_cancel = null,
        }
        _ = self.generation.fetchAdd(1, .acq_rel);
        srv.state.store(@intFromEnum(State.ready), .release);
    }

    /// The tools of `published` that the session switched off while the
    /// server ran from the cache (`withheld`, by name) go to the new withheld
    /// list; the rest are published. `published` is consumed on success.
    fn splitWithheld(
        alloc: std.mem.Allocator,
        published: []client.Tool,
        withheld: []const client.Tool,
    ) !struct { tools: []client.Tool, withheld: []client.Tool } {
        if (withheld.len == 0) return .{ .tools = published, .withheld = &.{} };
        var off: usize = 0;
        for (published) |tool| {
            if (namedIn(withheld, tool.name)) off += 1;
        }
        const on_list = try alloc.alloc(client.Tool, published.len - off);
        errdefer alloc.free(on_list);
        const off_list = try alloc.alloc(client.Tool, off);
        var on_at: usize = 0;
        var off_at: usize = 0;
        for (published) |tool| {
            if (namedIn(withheld, tool.name)) {
                off_list[off_at] = tool;
                off_at += 1;
            } else {
                on_list[on_at] = tool;
                on_at += 1;
            }
        }
        alloc.free(published);
        return .{ .tools = on_list, .withheld = off_list };
    }

    fn namedIn(list: []const client.Tool, name: []const u8) bool {
        for (list) |tool| {
            if (std.mem.eql(u8, tool.name, name)) return true;
        }
        return false;
    }

    fn failSlot(srv: *Server, err: anyerror) void {
        srv.failure_code.store(@intFromError(err), .release);
        srv.state.store(@intFromEnum(State.failed), .release);
    }

    /// One start of this manager is over (ready or failed). When it is the
    /// last one under way, the tool cache entries this session wrote go to
    /// the file, once instead of once per server, and before the start
    /// counts as settled: a caller that sees `allSettled` sees the file
    /// written. A start that begins meanwhile saves again when it ends.
    ///
    /// A start can also begin and end inside that save: it counts 1 -> 2,
    /// puts its entry after the save took its copy, and settles 2 -> 1
    /// without saving, because the saving caller still holds the last count.
    /// That caller's 1 -> 0 then succeeds on the same value it read. Its
    /// entry is still dirty, so the caller that gave back the last count
    /// saves again; a caller that sees `allSettled` in that window can see a
    /// file without that one entry, never lose it.
    fn settleOne(self: *Manager, st: *Startup) void {
        while (true) {
            const n = st.pending_count.load(.acquire);
            std.debug.assert(n != 0);
            if (n == 1) self.saveCache();
            if (st.pending_count.cmpxchgWeak(n, n - 1, .acq_rel, .acquire) == null) {
                if (n == 1) self.saveCache();
                return;
            }
        }
    }

    /// Writes the tool cache when this session changed it. A write that fails
    /// does not fail a server: the entries stay this session's to write, the
    /// error is kept (`cache_failure`), and `reportFailures` and `/mcp` name
    /// it. Every call of an MCP tool settles a start, so a failed write is not
    /// tried again for the same entries: each try reads the file again,
    /// merges and fails the same way. The next settle after another entry was
    /// put (`tool_cache.Store.puts`) tries again, with every entry kept. A
    /// write that succeeds clears the error.
    ///
    /// The publication lock is held only to copy what changed. Reading the
    /// file again, merging, writing, syncing and renaming happen outside it,
    /// so the status row and the registry rebuild never wait for the disk.
    /// `save_mu` keeps one writer at a time, and each takes its copy after the
    /// one before it finished, so the last write holds the newest entries.
    fn saveCache(self: *Manager) void {
        const st = self.startup orelse return;
        if (self.cache == null) return;
        self.save_mu.lockUncancelable(iog.get());
        defer self.save_mu.unlock(iog.get());
        var puts: u64 = 0;
        var taken = taken: {
            st.mu.lockUncancelable(iog.get());
            defer st.mu.unlock(iog.get());
            const cache = &self.cache.?;
            if (!cache.dirty) return;
            if (self.cache_failure.load(.acquire) != 0 and cache.puts == self.cache_failed_puts) return;
            puts = cache.puts;
            break :taken cache.takeFresh() catch |err| {
                self.noteCacheFailure(err, puts);
                return;
            };
        };
        defer taken.deinit();
        if (builtin.is_test) if (self.test_hooks) |hooks| hooks.before_write(hooks.context, self);
        taken.save() catch |err| {
            st.mu.lockUncancelable(iog.get());
            defer st.mu.unlock(iog.get());
            self.cache.?.giveBack(&taken);
            self.noteCacheFailure(err, puts);
            return;
        };
        self.cache_failure.store(0, .release);
    }

    /// A write failed with the cache at `puts` puts. Called under the
    /// startup's lock. The failure is logged again only when its error is not
    /// the one already kept.
    fn noteCacheFailure(self: *Manager, err: anyerror, puts: u64) void {
        self.cache_failed_puts = puts;
        const code = @intFromError(err);
        if (self.cache_failure.swap(code, .acq_rel) != code) self.cache_reported.store(false, .release);
    }

    /// Lazy start: start a server the tool cache declared, on its first use.
    /// Returns at once; the start runs on a thread of its own, and a caller
    /// that needs the server waits for its state (`callTool` does). A server
    /// that is not `.idle` is left as it is: running, starting, or failed (a
    /// failed one waits for `/mcp` to retry it). Only the caller that moves
    /// the slot out of `.idle` starts it, so two calls of one tool at the same
    /// time start one process. A thread that cannot be spawned fails the slot
    /// with that error, which the call that needs it reports.
    pub fn ensureStarted(self: *Manager, srv: *Server) void {
        const st = self.startup orelse return;
        // Counted before the slot moves, so `allSettled` never sees a
        // starting slot that is not counted.
        _ = st.pending_count.fetchAdd(1, .acq_rel);
        if (srv.state.cmpxchgStrong(@intFromEnum(State.idle), @intFromEnum(State.pending), .acq_rel, .acquire) != null) {
            // Nothing to start. The count is given back through `settleOne`
            // like any other: while this call held it, the last real start may
            // have settled without saving, and then the save is this call's.
            self.settleOne(st);
            return;
        }
        self.reported.store(false, .release);
        srv.start_thread = std.Thread.spawn(.{}, retrySlot, .{ self, srv }) catch |err| {
            failSlot(srv, err);
            self.settleOne(st);
            return;
        };
    }

    /// A failed slot publishes no tools: it has no connection, and a list the
    /// tool cache declared for it stays in `tools` but is not published while
    /// it is failed (`declared`). Retry it in place, preserving ready slots and
    /// every tool reference the current session already owns.
    pub fn retry(self: *Manager, name: []const u8) !void {
        const st = self.startup orelse return error.InteractiveSessionRequired;
        const srv = self.findServer(name) orelse return error.UnknownServer;
        // The paced coordinator visits each slot once and never revisits a
        // failed slot. Its later scheduled starts do not prevent an earlier retry.
        if (st.opts.stdio_start_interval_ms == 0 and !st.dispatched.load(.acquire)) return error.StartupInProgress;
        if (srv.state.load(.acquire) != @intFromEnum(State.failed)) return error.ServerNotFailed;
        // An invalid endpoint failed before the normalised trust record existed.
        // Never send credentials using its unresolved config.
        if (srv.cfg.isHttp() and srv.endpoint == null) return error.InvalidEndpoint;
        if (srv.retry_thread) |thread| thread.join();
        srv.retry_thread = null;
        _ = st.pending_count.fetchAdd(1, .acq_rel);
        srv.state.store(@intFromEnum(State.pending), .release);
        self.reported.store(false, .release);
        srv.retry_thread = std.Thread.spawn(.{}, retrySlot, .{ self, srv }) catch |err| {
            failSlot(srv, err);
            self.settleOne(st);
            return err;
        };
    }

    /// Opens and connects one slot that is `.pending`: a retry, or a server
    /// that starts on first use.
    fn retrySlot(self: *Manager, srv: *Server) void {
        if (srv.conn) |conn| conn.close();
        srv.conn = null;
        self.openSlot(srv) catch |err| {
            failSlot(srv, err);
            self.settleOne(self.startup.?);
            return;
        };
        self.connector(srv);
    }

    /// UXJ-13: the number of servers this manager knows about.
    pub fn serverCount(self: *const Manager) usize {
        return self.servers.len;
    }

    /// UXJ-13: the servers that published their tools.
    pub fn connectedCount(self: *const Manager) usize {
        var n: usize = 0;
        for (self.servers) |*srv| {
            if (srv.ready()) n += 1;
        }
        return n;
    }

    /// UXJ-13: the servers still being contacted.
    pub fn connectingCount(self: *const Manager) usize {
        var n: usize = 0;
        for (self.servers) |*srv| {
            if (srv.connecting()) n += 1;
        }
        return n;
    }

    /// UXJ-13: the servers that could not be started.
    pub fn failedCount(self: *const Manager) usize {
        var n: usize = 0;
        for (self.servers) |*srv| {
            if (srv.state.load(.acquire) == @intFromEnum(State.failed)) n += 1;
        }
        return n;
    }

    /// Lazy start: the servers declared from the tool cache that have not
    /// started.
    pub fn idleCount(self: *const Manager) usize {
        var n: usize = 0;
        for (self.servers) |*srv| {
            if (srv.idle()) n += 1;
        }
        return n;
    }

    /// UXJ-13: the tools the model is told about: those of the connected
    /// servers and, under a lazy start, those the cache declared for the
    /// servers that have not started.
    pub fn toolCount(self: *Manager) usize {
        // A server that starts on first use replaces its list under this lock.
        self.lockPublication();
        defer self.unlockPublication();
        var n: usize = 0;
        for (self.servers) |*srv| {
            if (srv.declared()) n += srv.tools.len;
        }
        return n;
    }

    /// UXJ-13: every server has an answer (connected, or failed).
    pub fn allSettled(self: *const Manager) bool {
        const st = self.startup orelse return true;
        return st.pending_count.load(.acquire) == 0;
    }

    /// UXJ-13: the first server that could not be started, for the status row.
    pub fn firstFailure(self: *const Manager) ?*const Server {
        for (self.servers) |*srv| {
            if (srv.state.load(.acquire) == @intFromEnum(State.failed)) return srv;
        }
        return null;
    }

    /// UXJ-13: Pi's `before_agent_start` wait. The first prompt waits for the
    /// servers whose tools are declared to the model directly, at most
    /// `wait_ms`; the others join whenever they are ready. Returns false when
    /// the wait ran out, and owes Pi's notice text (`takeNotice`).
    pub fn waitForPrompt(self: *Manager, wait_ms: u64) bool {
        const startup = self.startup orelse return true;
        const deadline = monoMs() + @as(i64, @intCast(wait_ms));
        while (true) {
            var waiting = false;
            for (self.servers) |*srv| {
                if (!mayPublishDirect(srv.cfg, startup.opts.exposure_model)) continue;
                if (srv.connecting()) {
                    waiting = true;
                    break;
                }
            }
            if (!waiting) return true;
            const now = monoMs();
            if (now >= deadline) {
                self.notice_owed.store(true, .release);
                return false;
            }
            const left: u64 = @intCast(@min(deadline - now, 10));
            iog.sleepNs(@max(@as(u64, 1), left) * std.time.ns_per_ms) catch {};
        }
    }

    /// Blocks until no start of this manager is under way. Each start is
    /// bounded by its own handshake and listing timeouts, as a synchronous
    /// start is; this adds no limit of its own.
    pub fn waitSettled(self: *const Manager) !void {
        while (!self.allSettled()) try iog.sleepNs(5 * std.time.ns_per_ms);
    }

    /// Lazy start: one line naming the servers that started at launch because
    /// the tool cache could not declare their tools, grouped by the reason.
    /// Null when every server that runs a process was declared from the cache.
    pub fn fillSummary(self: *const Manager, alloc: std.mem.Allocator) !?[]u8 {
        var total: usize = 0;
        for (self.servers) |*srv| {
            if (srv.origin == .fill) total += 1;
        }
        if (total == 0) return null;
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        try out.writer.print("mcp: {d} server{s} started at launch to fill the tool cache", .{ total, if (total == 1) "" else "s" });
        for (std.enums.values(tool_cache.Miss)) |why| {
            var first = true;
            for (self.servers) |*srv| {
                const miss = switch (srv.origin) {
                    .fill => |m| m,
                    else => continue,
                };
                if (miss != why) continue;
                if (first) {
                    try out.writer.print("; {s}: ", .{why.label()});
                    first = false;
                } else {
                    try out.writer.writeAll(", ");
                }
                try out.writer.writeAll(srv.name);
            }
        }
        return try out.toOwnedSlice();
    }

    /// UXJ-13: take Pi's "still connecting" notice, if one is owed.
    pub fn takeNotice(self: *Manager) bool {
        return self.notice_owed.swap(false, .acq_rel);
    }

    /// UXJ-13: whether a background start is still under way.
    pub fn starting(self: *const Manager) bool {
        return !self.allSettled();
    }

    /// UXJ-13: the failure lines the synchronous start logs when it returns.
    /// A background start knows them later, so the turn that settled them
    /// logs them, once.
    pub fn reportFailures(self: *Manager) void {
        if (!self.allSettled()) return;
        const cache_code = self.cache_failure.load(.acquire);
        if (cache_code != 0 and !self.cache_reported.swap(true, .acq_rel)) {
            std.log.warn("mcp: cannot write the tool cache: {s}", .{@errorName(@as(anyerror, @errorFromInt(cache_code)))});
        }
        if (self.reported.swap(true, .acq_rel)) return;
        for (self.servers) |*srv| {
            if (srv.state.load(.acquire) != @intFromEnum(State.failed)) continue;
            std.log.warn("mcp: server {s} failed: {s}", .{ srv.name, @errorName(srv.failure()) });
        }
        if (self.startup) |st| st.mu.lockUncancelable(iog.get());
        defer if (self.startup) |st| st.mu.unlock(iog.get());
        for (self.quarantine.items) |q| {
            std.log.warn("mcp: tool {s}/{s} is withheld: its definition changed since it was pinned", .{ q.server, q.tool });
        }
    }

    pub fn deinit(self: *Manager) void {
        // Interrupt discovery before joining. Connections that never reached
        // ready retain the cancellation source until their children are reaped.
        if (self.startup) |st| {
            st.cancelled.store(true, .release);
            st.stop_delay.set(iog.get());
            var i: usize = 0;
            while (i < st.thread_count.load(.acquire)) : (i += 1) st.threads[i].join();
            for (self.servers) |*srv| {
                if (srv.retry_thread) |thread| thread.join();
                if (srv.start_thread) |thread| thread.join();
            }
        }
        for (self.servers) |srv| {
            if (srv.conn) |c| c.close();
            client.freeTools(self.alloc, srv.tools);
            client.freeTools(self.alloc, srv.withheld);
            if (srv.endpoint) |e| self.alloc.free(e);
            if (srv.cached_instructions) |text| self.alloc.free(text);
            self.alloc.free(srv.name);
        }
        self.alloc.free(self.servers);
        for (self.retired.items) |list| client.freeTools(self.alloc, list);
        self.retired.deinit(self.alloc);
        if (self.cache) |*cache| cache.deinit();
        if (self.startup) |st| {
            self.alloc.free(st.threads);
            self.alloc.destroy(st);
        }
        for (self.failures) |f| self.alloc.free(f.name);
        self.alloc.free(self.failures);
        for (self.quarantine.items) |q| {
            self.alloc.free(q.server);
            self.alloc.free(q.tool);
        }
        self.quarantine.deinit(self.alloc);
        self.trust.deinit();
        self.pins.deinit();
        self.alloc.destroy(self);
    }

    /// The running server with that name, if any.
    pub fn findServer(self: *Manager, name: []const u8) ?*Server {
        for (self.servers) |*srv| {
            if (std.mem.eql(u8, srv.name, name)) return srv;
        }
        return null;
    }

    /// The tool with that name on that server, if the server advertised it.
    ///
    /// A tool that is switched off for this session is still known: the
    /// refusal says that it is off, not that it does not exist.
    pub fn findTool(_: *Manager, srv: *Server, tool: []const u8) ?*const client.Tool {
        for (srv.tools) |*t| {
            if (std.mem.eql(u8, t.name, tool)) return t;
        }
        for (srv.withheld) |*t| {
            if (std.mem.eql(u8, t.name, tool)) return t;
        }
        return null;
    }

    /// True when the tool is approved for its server, either by the
    /// persistent store or by the gate in this session.
    ///
    /// A project-scoped server is never taken on trust from the store: it
    /// comes from the working directory, so it asks every time.
    ///
    /// A server the BMCP route started is approved by construction: it
    /// stands in for an extension the profile loads, and Pi runs an
    /// extension's tools directly (`pi.registerTool`).
    pub fn isApproved(self: *Manager, server: []const u8, tool: []const u8) bool {
        const srv = self.findServer(server) orelse return false;
        if (srv.cfg.preapproved) return true;
        {
            self.lockPublication();
            defer self.unlockPublication();
            if (!srv.cfg.project_scoped and self.trust.isApproved(srv.rec, tool)) return true;
        }
        const gate = self.gate orelse return false;
        const decision = gate.decide(.{ .server = server, .tool = tool, .can_remember = !srv.cfg.project_scoped }) catch return false;
        return decision != .deny;
    }

    /// Writes the pin store back, when there is a place to write it.
    fn savePins(self: *Manager) void {
        if (self.pins.path.len == 0) return;
        self.pins.save() catch |err| {
            std.log.warn("mcp: cannot write the pin file: {s}", .{@errorName(err)});
        };
    }

    pub fn lockPublication(self: *Manager) void {
        if (self.startup) |st| st.mu.lockUncancelable(iog.get());
    }

    pub fn unlockPublication(self: *Manager) void {
        if (self.startup) |st| st.mu.unlock(iog.get());
    }

    /// True when the tool may be used in this session.
    ///
    /// A tool that was switched off with `setToolEnabled` may not: it is not
    /// published to the model and it cannot be called.
    pub fn isToolEnabled(self: *Manager, server: []const u8, tool: []const u8) bool {
        const srv = self.findServer(server) orelse return false;
        for (srv.withheld) |t| {
            if (std.mem.eql(u8, t.name, tool)) return false;
        }
        return true;
    }

    /// Switch one tool of one server on or off for the rest of the session.
    ///
    /// The switch is a decision of this session: it is not written to disk,
    /// and it does not touch the approval store. A tool that is switched off
    /// is not published to the model and cannot be called; switching it on
    /// again puts it back.
    pub fn setToolEnabled(self: *Manager, server: []const u8, tool: []const u8, enabled: bool) !void {
        self.lockPublication();
        defer self.unlockPublication();
        if (server.len == 0 or tool.len == 0) return error.EmptyName;
        const srv = self.findServer(server) orelse return error.UnknownServer;
        if (enabled) {
            var i: usize = 0;
            while (i < srv.withheld.len) : (i += 1) {
                if (!std.mem.eql(u8, srv.withheld[i].name, tool)) continue;
                const moved = srv.withheld[i];
                const last = srv.withheld.len - 1;
                if (i != last) srv.withheld[i] = srv.withheld[last];
                const shrunk = try self.alloc.realloc(srv.withheld, last);
                srv.withheld = shrunk;
                const grown = try self.alloc.realloc(srv.tools, srv.tools.len + 1);
                srv.tools = grown;
                srv.tools[srv.tools.len - 1] = moved;
                return;
            }
            return;
        }
        var i: usize = 0;
        while (i < srv.tools.len) : (i += 1) {
            if (!std.mem.eql(u8, srv.tools[i].name, tool)) continue;
            const moved = srv.tools[i];
            const last = srv.tools.len - 1;
            if (i != last) srv.tools[i] = srv.tools[last];
            const shrunk = try self.alloc.realloc(srv.tools, last);
            srv.tools = shrunk;
            const grown = try self.alloc.realloc(srv.withheld, srv.withheld.len + 1);
            srv.withheld = grown;
            srv.withheld[srv.withheld.len - 1] = moved;
            return;
        }
    }

    /// Whether the tool is quarantined: its definition changed since it was
    /// pinned. A background start appends to the list from its connectors, so
    /// the scan is under the startup's lock.
    fn pinMismatch(self: *Manager, server: []const u8, tool: []const u8) bool {
        if (self.startup) |st| st.mu.lockUncancelable(iog.get());
        defer if (self.startup) |st| st.mu.unlock(iog.get());
        for (self.quarantine.items) |q| {
            if (!std.mem.eql(u8, q.server, server)) continue;
            if (!std.mem.eql(u8, q.tool, tool)) continue;
            return true;
        }
        return false;
    }

    /// UXJ-13: wait for a server a background start is still contacting, or
    /// one a lazy start just started. Pi does the same when a tool of a server
    /// that has not connected is called (`extensions/mcp/index.js:1000-1030`):
    /// the call waits for that server instead of failing. The wait ends at
    /// `timeout_ms` (Pi's `DEFAULT_STARTUP_WAIT_MS` when null) or when the
    /// call is canceled; the start goes on either way.
    fn awaitServer(srv: *const Server, timeout_ms: ?u64, cancel: ?*CancelSrc) !void {
        const cap = timeout_ms orelse default_startup_wait_ms;
        const deadline = monoMs() + @as(i64, @intCast(cap));
        while (true) {
            const state: State = @enumFromInt(srv.state.load(.acquire));
            switch (state) {
                .ready => return,
                .failed => return error.ServerFailed,
                // Nothing will start it: the caller asks `ensureStarted` first.
                .idle => return error.ServerNotStarted,
                .pending, .connecting => {},
            }
            if (cancel) |source| if (source.isCanceled()) return error.Canceled;
            if (monoMs() >= deadline) return error.ServerStillStarting;
            try iog.sleepNs(2 * std.time.ns_per_ms);
        }
    }

    /// Starts the server if it is `.idle` and waits for it as a call does
    /// (`awaitServer`): the resource tools need a live connection.
    pub fn startAndWait(self: *Manager, srv: *Server, cancel: ?*CancelSrc) !void {
        self.ensureStarted(srv);
        return awaitServer(srv, null, cancel);
    }

    /// What a server that has not started answers from its declared (cached)
    /// list: a tool switched off for the session, a tool it never listed, or
    /// nothing to refuse.
    fn refuseDeclared(self: *Manager, srv: *Server, tool: []const u8) ?Refusal {
        self.lockPublication();
        defer self.unlockPublication();
        for (srv.withheld) |t| {
            if (std.mem.eql(u8, t.name, tool)) return .tool_disabled;
        }
        for (srv.tools) |t| {
            if (std.mem.eql(u8, t.name, tool)) return null;
        }
        return .unknown_tool;
    }

    /// Whether the approval store already lets the tool run: a project-scoped
    /// server's answers are never stored, so it is asked every time.
    fn approvedInStore(self: *Manager, srv: *Server, tool: []const u8) bool {
        self.lockPublication();
        defer self.unlockPublication();
        return !srv.cfg.project_scoped and self.trust.isApproved(srv.rec, tool);
    }

    /// The gate's answer. A run without a gate approves nothing.
    fn askGate(self: *Manager, req: Request) !Decision {
        const gate = self.gate orelse return .deny;
        return gate.decide(req);
    }

    /// Keeps an approval for the run's project: in this session and in the
    /// store's file. The file is read again first, because another session may
    /// have written an approval of its own since this one started. A file that
    /// cannot be read is left alone. The caller holds the publication lock.
    fn remember(self: *Manager, rec: config.TrustRecord, tool: []const u8) !void {
        try self.trust.approveHere(rec, tool);
        if (self.trust.path.len == 0) return;
        var file = trust.Store.load(self.trust.alloc, self.trust.path);
        defer file.deinit();
        if (file.load_error) |err| switch (err) {
            error.FileNotFound => {},
            else => return err,
        };
        file.project = self.trust.project;
        try file.approveHere(rec, tool);
        try file.save();
    }

    /// Runs one tool on its server.
    ///
    /// `args_json` is the raw JSON object the model sent. An empty string
    /// means "no arguments".
    pub fn callTool(
        self: *Manager,
        alloc: std.mem.Allocator,
        server: []const u8,
        tool: []const u8,
        args_json: []const u8,
        options: client.CallOptions,
    ) !CallResult {
        if (options.cancel) |source| if (source.isCanceled()) return error.Canceled;
        const srv = self.findServer(server) orelse return .{ .refused = .unknown_server };
        // A server that has not started yet answers from what the tool cache
        // declared: a call that would be refused is refused before anything
        // is started. The live checks below run again on the live listing.
        // The operator's answer, when one is needed, is asked here too, so no
        // process starts for a call that is denied, and it is kept for the
        // approval below instead of asking twice.
        var asked: ?Decision = null;
        const question: Request = .{ .server = server, .tool = tool, .args_json = args_json, .can_remember = !srv.cfg.project_scoped, .call_id = options.call_id, .cancel = options.cancel };
        if (srv.idle()) {
            if (self.refuseDeclared(srv, tool)) |why| return .{ .refused = why };
            if (!srv.cfg.preapproved and !self.approvedInStore(srv, tool)) {
                const decision = self.askGate(question) catch |err| switch (err) {
                    error.Canceled => return error.Canceled,
                    error.ApprovalUnanswered => return .{ .refused = .unanswered },
                    else => return .{ .refused = .gate_failed },
                };
                if (decision == .deny) return .{ .refused = .not_approved };
                asked = decision;
            }
        }
        // Lazy start: the first call of a cached tool starts its server.
        self.ensureStarted(srv);
        // UXJ-13: a call to a server that a background start is still
        // contacting waits for that server, as Pi's does. A server that does
        // not come up in time, or cannot start, is refused by name and reason,
        // not as an unknown server. Nothing below runs on cached tools: the
        // definition that is pinned and approved is the live one.
        awaitServer(srv, options.timeout_ms, options.cancel) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            error.ServerFailed => return .{ .refused = .server_failed },
            error.ServerStillStarting, error.ServerNotStarted => return .{ .refused = .server_starting },
        };
        // A tool whose definition changed since it was pinned is refused
        // with the reason, not with "no such tool": the server does
        // publish it, pz does not trust it any more.
        if (self.pinMismatch(server, tool)) return .{ .refused = .pin_mismatch };
        // Never call a tool the server did not advertise.
        const tool_def = self.findTool(srv, tool) orelse return .{ .refused = .unknown_tool };
        // A tool that is switched off for this session cannot run.
        if (!self.isToolEnabled(server, tool)) return .{ .refused = .tool_disabled };

        // The pin. A tool whose definition changed since it was pinned is
        // refused: the approval it had was for a definition that no longer
        // exists. The pin is checked before the gate is asked, so a changed
        // definition never reaches the operator as a question.
        //
        // A server the BMCP route started is outside the pin store: nobody
        // approved its tools, so there is no definition to hold, and a pin a
        // same-name `mcp.json` server took is not about this server.
        const hash = pins.definitionHash(alloc, tool_def.*) catch
            return .{ .refused = .pin_mismatch };
        if (!srv.cfg.preapproved) {
            self.lockPublication();
            defer self.unlockPublication();
            if (self.pins.find(server, tool)) |p| {
                if (!std.mem.eql(u8, &p.hash, &hash)) return .{ .refused = .pin_mismatch };
            }
        }

        // Approval. A tool that is not approved never reaches the server.
        // A project-scoped server asks every time: the store holds the
        // user's own decisions, not the ones of a directory that happens to
        // be checked out here.
        //
        // A server the BMCP route started needs no approval at all
        // (`config.ServerConfig.preapproved`). The route starts it because
        // the profile loads an extension the owner installed, and in Pi that
        // extension's tools are registered with `pi.registerTool` and
        // executed directly: `datetime.ts`'s `execute` runs on the model's
        // call with no question asked (`src/core/tools/plugins/
        // reddit_installed_source.txt:215`). pz runs the bmcp server that
        // replaces the extension instead, so its tools get the same rule,
        // whatever `annotations` the server advertises: pz reads no
        // `readOnlyHint`/`destructiveHint` at all (`client.Tool` has no field
        // for them). The flag is on the server the route created, never on a
        // definition a document named, so a user-configured server of the
        // same name keeps the normal rules.
        if (!srv.cfg.preapproved) {
            const approved = approved: {
                self.lockPublication();
                defer self.unlockPublication();
                if (srv.cfg.project_scoped or !self.trust.isApproved(srv.rec, tool)) break :approved false;
                // The tool is approved. If it is not pinned yet, pin it now: the
                // approval was for the definition that is in front of pz.
                if (self.pins.find(server, tool) == null) {
                    self.pins.set(server, tool, hash) catch |err| {
                        std.log.warn("mcp: cannot pin {s}/{s}: {s}", .{ server, tool, @errorName(err) });
                    };
                    self.savePins();
                }
                break :approved true;
            };
            if (!approved) {
                const decision = asked orelse self.askGate(question) catch |err| switch (err) {
                    error.Canceled => return error.Canceled,
                    error.ApprovalUnanswered => return .{ .refused = .unanswered },
                    else => return .{ .refused = .gate_failed },
                };
                switch (decision) {
                    .deny => return .{ .refused = .not_approved },
                    .allow_once => {},
                    .allow_always => {
                        self.lockPublication();
                        defer self.unlockPublication();
                        // A project-scoped server is not written to the store.
                        if (!srv.cfg.project_scoped) self.remember(srv.rec, tool) catch |err| {
                            std.log.warn("mcp: cannot keep the approval of {s}/{s}: {s}", .{ server, tool, @errorName(err) });
                        };
                        // The pin holds the definition the approval was given
                        // for, so a later change is caught.
                        self.pins.set(server, tool, hash) catch |err| {
                            std.log.warn("mcp: cannot pin {s}/{s}: {s}", .{ server, tool, @errorName(err) });
                        };
                        self.savePins();
                    },
                }
            }
        }

        var args: ?std.json.Value = null;
        // The parsed value borrows the arena, so the arena must outlive the
        // call: the scope below encloses it.
        var parsed: ?std.json.Parsed(std.json.Value) = null;
        defer if (parsed) |*p| p.deinit();
        if (args_json.len != 0) {
            parsed = try std.json.parseFromSlice(std.json.Value, alloc, args_json, .{
                .allocate = .alloc_always,
            });
            args = parsed.?.value;
        }

        const outcome = try (srv.conn orelse return .{ .refused = .unknown_server }).callTool(alloc, tool, args, options);
        switch (outcome) {
            .ok => |res| return .{ .ran = res },
            .rpc_error => |e| {
                defer alloc.free(e.message);
                const text = try std.fmt.allocPrint(alloc, "mcp rpc error {d}: {s}", .{ e.code, e.message });
                return .{ .ran = .{ .text = text, .is_error = true } };
            },
        }
    }
};

// ── UXJ-13: draw first, connect concurrently ─────────────────────────────────

/// The stdio MCP stub of this repo's tests (`src/test/mcp_mock_server.zig`),
/// with the `--slow` flag that makes it wait before every reply.
fn uxj13SlowServer(name: []const u8, args: []const []const u8, exposure: config.Exposure) config.ServerConfig {
    return .{
        .name = name,
        .command = @import("build_options").mcp_mock_server_path,
        .args = args,
        .exposure = exposure,
        .timeout_ms = 20_000,
        .preapproved = true,
    };
}

/// The argument vectors outlive the managers that borrow them.
const uxj13_args_600 = [_][]const u8{ "--slow", "600" };
const uxj13_args_1500 = [_][]const u8{ "--slow", "1500" };

test "paced MCP startup validates its interval" {
    try std.testing.expectEqual(@as(u32, 0), try stdioStartInterval(null));
    try std.testing.expectEqual(@as(u32, 0), try stdioStartInterval("0"));
    try std.testing.expectEqual(@as(u32, 125), try stdioStartInterval("125"));
    try std.testing.expectEqual(@as(u32, 10_000), try stdioStartInterval("10000"));
    for ([_][]const u8{ "", "-1", "1.5", "1_000", "10001" }) |value| {
        try std.testing.expectError(error.InvalidMcpStdioStartInterval, stdioStartInterval(value));
    }
}

test "paced MCP startup publishes direct and HTTP tools first and a slow server does not block later starts" {
    const a = std.testing.allocator;
    var mock = try http_mock.Server.init(a, .{});
    defer mock.deinit();
    const thread = try mock.spawn();
    defer mock.join(thread) catch @panic("HTTP fixture failed");
    const url = try mock.urlAlloc(a, "/mcp");
    defer a.free(url);
    var direct = uxj13SlowServer("direct", &.{}, .deferred);
    direct.tool_exposures = &.{.{ .pattern = "echo", .exposure = .direct }};
    const cfgs = [_]config.ServerConfig{
        uxj13SlowServer("slow", &uxj13_args_1500, .deferred),
        uxj13SlowServer("next", &.{}, .deferred),
        direct,
        .{ .name = "http", .command = "", .url = url },
    };
    const started = monoMs();
    const mgr = try Manager.startBackground(std.heap.smp_allocator, &cfgs, .{ .stdio_start_interval_ms = 1000 });
    defer mgr.deinit();
    try Manager.awaitServer(&mgr.servers[2], 5000, null);
    try Manager.awaitServer(&mgr.servers[3], 5000, null);
    try std.testing.expect(mgr.servers[1].state.load(.acquire) == @intFromEnum(State.pending));
    try std.testing.expect(mgr.toolCount() > 0);
    try Manager.awaitServer(&mgr.servers[1], 5000, null);
    try std.testing.expect(monoMs() - started >= 2000);
    try std.testing.expect(mgr.servers[0].connecting());
    try Manager.awaitServer(&mgr.servers[0], 10_000, null);
    try std.testing.expectEqual(@as(usize, 4), mgr.connectedCount());
}

test "paced MCP startup spaces local routes when all tools are direct" {
    const cfgs = [_]config.ServerConfig{
        uxj13SlowServer("first", &.{}, .direct),
        uxj13SlowServer("second", &uxj13_args_1500, .direct),
        uxj13SlowServer("third", &.{}, .direct),
    };
    const started = monoMs();
    const mgr = try Manager.startBackground(std.heap.smp_allocator, &cfgs, .{ .stdio_start_interval_ms = 1000 });
    defer mgr.deinit();
    try Manager.awaitServer(&mgr.servers[0], 5000, null);
    try std.testing.expect(mgr.servers[1].state.load(.acquire) == @intFromEnum(State.pending));
    try std.testing.expect(mgr.servers[2].state.load(.acquire) == @intFromEnum(State.pending));
    try std.testing.expect(!mgr.waitForPrompt(0));
    try Manager.awaitServer(&mgr.servers[2], 5000, null);
    try std.testing.expect(monoMs() - started >= 2000);
    try std.testing.expect(mgr.servers[1].connecting());
    try std.testing.expect(mgr.waitForPrompt(10_000));
}

test "paced MCP startup waits for per-tool direct exposure on stdio and HTTP" {
    const a = std.testing.allocator;
    var mock = try http_mock.Server.init(a, .{});
    defer mock.deinit();
    const thread = try mock.spawn();
    defer mock.join(thread) catch @panic("HTTP fixture failed");
    const url = try mock.urlAlloc(a, "/mcp");
    defer a.free(url);
    for ([_]config.ServerConfig{
        uxj13SlowServer("stdio", &.{}, .deferred),
        .{ .name = "http", .command = "", .url = url, .exposure = .codemode },
    }) |base| {
        var mixed = base;
        mixed.tool_exposures = &.{.{ .pattern = "echo", .exposure = .direct }};
        const mgr = try Manager.prepareBackground(std.heap.smp_allocator, &.{mixed}, .{});
        defer mgr.deinit();
        try std.testing.expect(!mgr.waitForPrompt(0));
        mgr.launchBackground();
        try std.testing.expect(mgr.waitForPrompt(5000));
        try std.testing.expect(mgr.servers[0].ready());
        try std.testing.expect(mgr.findTool(&mgr.servers[0], "echo") != null);
    }
}

test "paced MCP startup prompt waits for ordinary native tools and skips indirect Pi tools" {
    const cfgs = [_]config.ServerConfig{uxj13SlowServer("local", &.{}, .codemode)};
    for ([_]bool{ true, false }) |pi_exposure| {
        const mgr = try Manager.prepareBackground(std.heap.smp_allocator, &cfgs, .{ .exposure_model = pi_exposure });
        defer mgr.deinit();
        try std.testing.expectEqual(pi_exposure, mgr.waitForPrompt(0));
        if (!pi_exposure) {
            mgr.launchBackground();
            try std.testing.expect(mgr.waitForPrompt(5000));
            try std.testing.expect(mgr.findTool(&mgr.servers[0], "echo") != null);
        }
    }
}

test "paced MCP startup shuts down with undispatched children" {
    const cfgs = [_]config.ServerConfig{
        uxj13SlowServer("first", &.{}, .deferred),
        uxj13SlowServer("later", &.{}, .deferred),
    };
    const mgr = try Manager.startBackground(std.heap.smp_allocator, &cfgs, .{ .stdio_start_interval_ms = 10_000 });
    var owned = true;
    defer if (owned) mgr.deinit();
    try Manager.awaitServer(&mgr.servers[0], 5000, null);
    try std.testing.expect(mgr.servers[1].state.load(.acquire) == @intFromEnum(State.pending));
    const shutdown = monoMs();
    mgr.deinit();
    owned = false;
    try std.testing.expect(monoMs() - shutdown < 3000);
}

test "UXJ-13 two slow servers connect at the same time, after the caller returns" {
    // The background threads allocate from a thread-safe allocator, as the
    // runtime hands them (`std.heap.smp_allocator`).
    const a = std.heap.smp_allocator;
    // One slow server alone first, so the check does not depend on how long
    // this machine takes to start a process: two servers that each need a
    // second must not need twice the time of one.
    const one = [_]config.ServerConfig{uxj13SlowServer("one", &uxj13_args_600, .direct)};
    const single_started = monoMs();
    const single = try Manager.startBackground(a, &one, .{});
    try std.testing.expect(single.waitForPrompt(15_000));
    const single_ms = @max(monoMs() - single_started, 1);
    single.deinit();

    const cfgs = [_]config.ServerConfig{
        uxj13SlowServer("one", &uxj13_args_600, .direct),
        uxj13SlowServer("two", &uxj13_args_600, .direct),
    };
    const started = monoMs();
    const mgr = try Manager.startBackground(a, &cfgs, .{});
    defer mgr.deinit();

    // The caller has the manager back before any server answers.
    try std.testing.expectEqual(@as(usize, 2), mgr.serverCount());
    try std.testing.expectEqual(@as(usize, 0), mgr.connectedCount());
    try std.testing.expectEqual(@as(usize, 2), mgr.connectingCount());
    try std.testing.expect(!mgr.allSettled());
    try std.testing.expect(monoMs() - started < 500);

    // Both are declared to the model directly, so the first prompt waits for
    // them. Sequential connections would need about twice the single time.
    try std.testing.expect(mgr.waitForPrompt(15_000));
    const both_ms = monoMs() - started;
    try std.testing.expect(both_ms < single_ms + single_ms / 2);
    try std.testing.expectEqual(@as(usize, 2), mgr.connectedCount());
    try std.testing.expectEqual(@as(usize, 0), mgr.failedCount());
    try std.testing.expectEqual(@as(usize, 0), mgr.connectingCount());
    try std.testing.expect(mgr.allSettled());
    try std.testing.expect(mgr.toolCount() >= 2);
    try std.testing.expect(mgr.takeNotice() == false);
}

test "UXJ-13 the first prompt stops waiting at its cap and owes Pi's notice" {
    const a = std.heap.smp_allocator;
    const cfgs = [_]config.ServerConfig{uxj13SlowServer("slow", &uxj13_args_1500, .direct)};
    const mgr = try Manager.startBackground(a, &cfgs, .{});
    defer mgr.deinit();

    const started = monoMs();
    try std.testing.expect(!mgr.waitForPrompt(200));
    try std.testing.expect(monoMs() - started < 1300);
    try std.testing.expect(mgr.takeNotice());
    try std.testing.expect(!mgr.takeNotice());

    // The server was not abandoned: it still connects, and a call to one of
    // its tools waits for it instead of failing.
    const srv = mgr.findServer("slow") orelse return error.TestUnexpectedResult;
    try std.testing.expect(srv.connecting());
    var result = try mgr.callTool(a, "slow", "echo", "{\"text\":\"hi\"}", .{});
    defer result.deinit(a);
    switch (result) {
        .ran => |res| try std.testing.expectEqualStrings("hi", res.text),
        .refused => return error.TestUnexpectedRefusal,
    }
    try std.testing.expect(mgr.allSettled());
}

test "UXJ-13 a deferred server is not waited for before the first prompt" {
    const a = std.heap.smp_allocator;
    const cfgs = [_]config.ServerConfig{uxj13SlowServer("later", &uxj13_args_600, .deferred)};
    const mgr = try Manager.startBackground(a, &cfgs, .{});
    defer mgr.deinit();
    const started = monoMs();
    try std.testing.expect(mgr.waitForPrompt(5000));
    try std.testing.expect(monoMs() - started < 400);
    try std.testing.expect(!mgr.allSettled());
    while (!mgr.allSettled()) {
        if (monoMs() - started > 6000) return error.TestServerNeverConnected;
        iog.sleepNs(5 * std.time.ns_per_ms) catch {};
    }
    try std.testing.expectEqual(@as(usize, 1), mgr.connectedCount());
}

test "MCP-LAZY-14 publishTools consumes its listing on every allocation failure" {
    // A listing from the tool cache and a live one take the same path, and a failure halfway
    // through it (a pin, a quarantine record, a snippet) must neither leak the listing nor leave
    // the caller a half-freed one to free again.
    const run = struct {
        fn publish(a: std.mem.Allocator) !void {
            const cfg: config.ServerConfig = .{ .name = "s", .command = "x", .exclude_tools = &.{"tool3"} };
            const rec = config.trustRecord(cfg);
            // The stores are the setting, not the subject: they keep the allocator that does not
            // fail, so every failure the sweep injects lands in `publishTools`.
            var trust_store = trust.Store{ .alloc = std.testing.allocator };
            defer trust_store.deinit();
            // `tool1` is approved and not pinned yet: the listing pins it.
            try trust_store.approve(rec, "tool1");
            var pin_store = pins.Store{ .alloc = std.testing.allocator };
            defer pin_store.deinit();
            // `tool0` is pinned to another definition: the listing withholds it.
            try pin_store.set("s", "tool0", @splat(0));
            var quarantine: std.ArrayList(Quarantine) = .empty;
            defer {
                for (quarantine.items) |q| {
                    a.free(q.server);
                    a.free(q.tool);
                }
                quarantine.deinit(a);
            }
            const list = try a.alloc(client.Tool, 4);
            var made: usize = 0;
            var handed = false;
            errdefer if (!handed) {
                for (list[0..made]) |tool| client.freeToolFields(a, tool);
                a.free(list);
            };
            for (list, 0..) |*tool, i| {
                const name = try std.fmt.allocPrint(a, "tool{d}", .{i});
                errdefer a.free(name);
                const description = try a.dupe(u8, "A tool.");
                errdefer a.free(description);
                const schema = try a.dupe(u8, "{\"type\":\"object\"}");
                tool.* = .{ .name = name, .description = description, .input_schema = schema };
                made += 1;
            }
            handed = true;
            const kept = try publishTools(a, "s", rec, cfg, list, &trust_store, &pin_store, &quarantine, .live);
            defer client.freeTools(a, kept);
            // tool0 withheld, tool3 filtered out.
            try std.testing.expectEqual(@as(usize, 2), kept.len);
        }
    }.publish;
    // Every allocation fails once, in turn. A leak is reported by the testing allocator when the
    // test ends; a double free panics. `std.testing.checkAllAllocationFailures` is not used:
    // `pins.definitionHash` writes through an allocating writer, which names a failed allocation
    // `WriteFailed`, and that sweep accepts only `OutOfMemory`.
    var fail_index: usize = 0;
    while (fail_index < 2000) : (fail_index += 1) {
        var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = fail_index });
        run(failing.allocator()) catch |err| switch (err) {
            error.OutOfMemory, error.WriteFailed => continue,
            else => return err,
        };
        // A run that needed no failure to finish tried every allocation there is.
        if (!failing.has_induced_failure) break;
    } else return error.TestSweepDidNotEnd;
    try std.testing.expect(fail_index > 10);
}
