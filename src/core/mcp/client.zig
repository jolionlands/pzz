//! MCP client over stdio. Spawns one server, speaks newline-delimited
//! JSON-RPC 2.0 (framing in jsonrpc.zig, definitions in config.zig), and runs
//! the initialize handshake, paginated tools/list, tools/call and an orderly
//! shutdown.
//!
//! Independent of the agent loop: nothing here registers tools or asks for
//! approval. A later slice wires listTools and callTool into the agent.
//!
//! Safety:
//! - The child gets the whole parent environment, then the values its own
//!   definition carries on top of it. That is Pi's rule for a stdio MCP
//!   server (`pi-mcp/dist/transports/stdio.js:75`), so a server reads the
//!   variables the user set.
//! - Each request has a deadline (`ServerConfig.timeout_ms`). A request that
//!   times out is cancelled with notifications/cancelled and returns
//!   error.Timeout. Replies with ids nobody is waiting for are ignored.
//! - The connection is safe to use from several threads at once: a tool batch
//!   runs in parallel (`agent-loop.js:369-379`), so two calls can reach one
//!   server at the same time. The id counter, the read buffer and the
//!   requests in flight are under one lock, and every reply is matched by
//!   its id and handed to the thread that waits for it — the multiplexing
//!   the MCP SDK does, and the rule Pi's own client follows.
//! - EOF on the server's stdout fails the pending request at once with
//!   error.ServerExited instead of waiting for the deadline.
//! - Malformed lines are skipped and counted in `malformed_lines`. Unterminated
//!   data beyond `max_line_bytes` fails the session with error.LineTooLong.
//! - The child tree dies with the client: a KILL_ON_JOB_CLOSE job object on
//!   Windows (assigned when the host allows it), SIGKILL to the process
//!   group on POSIX. The direct child is killed and reaped either way.
//! - Stderr is discarded so server logs never reach the terminal UI.

const builtin = @import("builtin");
const std = @import("std");
const hub_result = @import("../hub/result.zig");
const iog = @import("iog");
const jsonrpc = @import("jsonrpc.zig");
const config = @import("config.zig");
const config_value = @import("config_value.zig");
const resources = @import("resources.zig");
const event_loop = @import("../event_loop.zig");
const tools_call = @import("../tools.zig");

const win = std.os.windows;
const testing = std.testing;

/// Protocol revision the client asks for first.
pub const protocol_version = "2025-06-18";
/// Revisions accepted in the initialize reply. Anything else fails closed.
pub const supported_versions = [_][]const u8{ "2025-06-18", "2025-03-26", "2024-11-05" };
pub const client_name = "pz";
pub const client_version = "0.1.8";

/// Largest unterminated line accepted from the server.
pub const max_line_bytes: usize = 16 * 1024 * 1024;
/// Upper bound on tools/list pages, so a server cannot page forever.
pub const max_list_pages: usize = 256;
/// Time the server gets to exit after its stdin closes, before the tree is killed.
const shutdown_grace_ms: i64 = 2000;
/// Event-loop slice while waiting for a reply.
const poll_ms: i64 = 10;
const poll_ns: u64 = 10 * std.time.ns_per_ms;
const err_method_not_found: i64 = -32601;

// Win32 externs not present in std.os.windows (referenced only on Windows).
const WAIT_TIMEOUT: win.DWORD = 0x00000102;
const INFINITE: win.DWORD = 0xFFFFFFFF;
const JOB_OBJECT_BASIC_LIMIT_CLASS: win.DWORD = 2;
const JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE: u32 = 0x00002000;

const JobBasicLimitInformation = extern struct {
    PerProcessUserTimeLimit: i64,
    PerJobUserTimeLimit: i64,
    LimitFlags: u32,
    MinimumWorkingSetSize: usize,
    MaximumWorkingSetSize: usize,
    ActiveProcessLimit: u32,
    Affinity: usize,
    PriorityClass: u32,
    SchedulingClass: u32,
};

extern "kernel32" fn WaitForSingleObject(hHandle: win.HANDLE, dwMilliseconds: win.DWORD) callconv(.winapi) win.DWORD;
extern "kernel32" fn TerminateProcess(hProcess: win.HANDLE, uExitCode: win.UINT) callconv(.winapi) c_int;
extern "kernel32" fn CreateJobObjectW(lpJobAttributes: ?*anyopaque, lpName: ?[*:0]const u16) callconv(.winapi) ?win.HANDLE;
extern "kernel32" fn SetInformationJobObject(hJob: win.HANDLE, cls: win.DWORD, info: *anyopaque, len: win.DWORD) callconv(.winapi) c_int;
extern "kernel32" fn AssignProcessToJobObject(hJob: win.HANDLE, hProcess: win.HANDLE) callconv(.winapi) c_int;
extern "kernel32" fn TerminateJobObject(hJob: win.HANDLE, uExitCode: win.UINT) callconv(.winapi) c_int;

/// A JSON-RPC error response. `message` is owned by the caller's allocator.
pub const RpcError = struct {
    code: i64,
    message: []u8,
};

/// Request-local options. Callers retain ownership until the call returns.
pub const CallOptions = struct {
    cancel: ?*tools_call.CancelSrc = null,
    timeout_ms: ?u64 = null,
    request_id: ?[]const u8 = null,
    hub_activity: ?std.json.Value = null,
    /// The model's tool call this is for, which an approval question names.
    call_id: []const u8 = "",
};

/// Result of tools/call. All non-null slices are independently owned.
/// Generic `text` joins parts with '\n' and represents nontext as "[<type>]".
/// Prepared workflow mode leaves text interpretation to its adapter via raw content.
pub const CallResult = struct {
    is_error: bool,
    text: []u8,
    details_json: ?[]u8 = null,
    content_json: ?[]u8 = null,

    pub fn deinit(self: CallResult, alloc: std.mem.Allocator) void {
        alloc.free(self.text);
        if (self.details_json) |bytes| alloc.free(bytes);
        if (self.content_json) |bytes| alloc.free(bytes);
    }
};

/// `ok` covers a completed call, including a tool that reports its own failure
/// through `is_error`. `rpc_error` is a JSON-RPC error response.
pub const CallOutcome = union(enum) {
    ok: CallResult,
    rpc_error: RpcError,

    pub fn deinit(self: CallOutcome, alloc: std.mem.Allocator) void {
        switch (self) {
            .ok => |r| r.deinit(alloc),
            .rpc_error => |e| alloc.free(e.message),
        }
    }
};

/// One tool from tools/list. All fields are owned by the caller's allocator.
pub const Tool = struct {
    name: []u8,
    description: []u8,
    /// Compact JSON text of the tool's inputSchema ("{}" when absent).
    input_schema: []u8,
    /// The model-facing text pz synthesises for the tool. It is empty until
    /// the manager fills it in: the manager is what knows the server the
    /// tool belongs to.
    snippet: []u8 = "",
};

pub const ListOutcome = union(enum) {
    tools: []Tool,
    rpc_error: RpcError,

    pub fn deinit(self: ListOutcome, alloc: std.mem.Allocator) void {
        switch (self) {
            .tools => |tools| freeTools(alloc, tools),
            .rpc_error => |e| alloc.free(e.message),
        }
    }
};

/// Frees a slice returned in ListOutcome.tools.
pub fn freeTools(alloc: std.mem.Allocator, tools: []Tool) void {
    for (tools) |tool| freeToolFields(alloc, tool);
    alloc.free(tools);
}

pub fn freeToolFields(alloc: std.mem.Allocator, tool: Tool) void {
    alloc.free(tool.name);
    alloc.free(tool.description);
    alloc.free(tool.input_schema);
    // The snippet is empty until the manager fills it in; freeing an empty
    // slice is a no-op.
    alloc.free(tool.snippet);
}

pub const Options = struct {
    /// Source for the allowlisted and configured variables. Null reads the
    /// process environment.
    parent_env: ?*const std.process.Environ.Map = null,
};

/// One request in flight. The thread that sent it waits here for its reply;
/// the thread that reads the reply fills the waiter in.
const Waiter = struct {
    /// The reply arrived.
    done: bool = false,
    /// The reply, owned by the client's allocator.
    reply: ?jsonrpc.Parsed = null,
};

pub const Client = struct {
    alloc: std.mem.Allocator,
    startup_cancel: ?*tools_call.CancelSrc = null,
    timeout_ms: u64,
    child: ?std.process.Child = null,
    /// True once the child has been waited on, so it is not waited on twice.
    reaped: bool = false,
    stdin: ?std.Io.File = null,
    stdout: ?std.Io.File = null,
    el: ?event_loop.EventLoop = null,
    /// Windows: KILL_ON_JOB_CLOSE job object owning the child tree.
    job: ?*anyopaque = null,
    /// Bytes read from stdout that do not yet form a complete line.
    line: std.ArrayList(u8) = .empty,
    next_id: i64 = 1,
    exited: bool = false,
    /// Guards the connection's shared state: the request id counter, the read
    /// buffer and the requests in flight.
    ///
    /// A tool batch runs in parallel (`agent-loop.js:369-379`), so two calls
    /// can reach one server at the same time. The MCP SDK's client — the one
    /// Pi uses (`pi-mcp`) — multiplexes them over one connection, and so does
    /// this one: every reply is matched by its id and handed to the thread
    /// that waits for it.
    mu: std.Io.Mutex = .init,
    /// The requests in flight, by id: the waiter of the thread that sent it.
    pending: std.AutoHashMapUnmanaged(i64, *Waiter) = .empty,
    /// Lines from the server that were not valid JSON-RPC and were skipped.
    malformed_lines: u64 = 0,
    /// Number of JSON-RPC requests sent to the server. A refused tool call
    /// must not change this: it is the proof that nothing was asked of the
    /// server.
    requests_sent: u64 = 0,
    /// serverInfo.name from the initialize reply, owned by `alloc`.
    server_name: ?[]u8 = null,
    /// The server's `instructions` from the initialize reply, owned by `alloc`. The
    /// `mcp_servers` prompt section's summary falls back to it (Pi
    /// `extensions/mcp/index.js:102-105`).
    instructions: ?[]u8 = null,
    /// `client.serverCapabilities?.resources !== undefined` (`extensions/mcp/runtime.js:313`):
    /// whether the server has resources, which is what makes the resource tools reach it.
    has_resources: bool = false,

    /// Spawn the server and run the initialize handshake. The returned client
    /// must be closed. On any error the child is killed and reaped first.
    pub fn start(alloc: std.mem.Allocator, server: config.ServerConfig, opts: Options) !*Client {
        const self = try spawn(alloc, server, opts);
        errdefer self.close();
        try self.connect();
        return self;
    }

    /// UXJ-13 phase one: spawn the child process and write nothing to it. The
    /// caller starts every server's process first and only then waits on the
    /// handshakes (`connect`), so the boot times overlap. The returned client
    /// must be closed.
    pub fn spawn(alloc: std.mem.Allocator, server: config.ServerConfig, opts: Options) !*Client {
        if (!server.enabled) return error.ServerDisabled;
        const self = try alloc.create(Client);
        self.* = .{ .alloc = alloc, .timeout_ms = server.timeout_ms };
        errdefer self.close();
        try self.spawnChild(server, opts);
        return self;
    }

    /// UXJ-13 phase two: the initialize handshake, on any thread.
    pub fn connect(self: *Client) !void {
        try self.handshake();
    }

    /// Lists every tool, following nextCursor page by page.
    pub fn listTools(self: *Client, alloc: std.mem.Allocator) !ListOutcome {
        var arena = std.heap.ArenaAllocator.init(self.alloc);
        defer arena.deinit();
        const aa = arena.allocator();

        var tools = std.ArrayList(Tool).empty;
        errdefer {
            for (tools.items) |tool| freeToolFields(alloc, tool);
            tools.deinit(alloc);
        }
        var cursor: ?[]const u8 = null;
        var pages: usize = 0;
        while (true) {
            if (pages == max_list_pages) return error.TooManyPages;
            pages += 1;
            const params: ?std.json.Value = if (cursor) |c| try toValue(aa, .{ .cursor = c }) else null;
            var reply = try self.request("tools/list", params);
            defer reply.deinit();
            const result = switch (reply.message.response.payload) {
                .result => |v| v,
                .err => |e| {
                    const message = try alloc.dupe(u8, e.message);
                    for (tools.items) |tool| freeToolFields(alloc, tool);
                    tools.deinit(alloc);
                    return ListOutcome{ .rpc_error = .{ .code = e.code, .message = message } };
                },
            };
            const list = objectField(result, "tools") orelse return error.MalformedResponse;
            if (list != .array) return error.MalformedResponse;
            for (list.array.items) |item| {
                const tool = try parseTool(alloc, item);
                tools.append(alloc, tool) catch |err| {
                    freeToolFields(alloc, tool);
                    return err;
                };
            }
            const next = stringField(result, "nextCursor") orelse break;
            if (next.len == 0) break;
            cursor = try aa.dupe(u8, next);
        }
        return ListOutcome{ .tools = try tools.toOwnedSlice(alloc) };
    }

    /// `resources/list` for one page: `cursor` continues a listing, null lists the first page.
    /// Pi `resourcesPage` (`extensions/mcp/runtime.js:182-184`).
    pub fn resourcesPage(self: *Client, alloc: std.mem.Allocator, cursor: ?[]const u8) !resources.Page {
        return self.page(alloc, "resources/list", resources.resources_key, cursor);
    }

    /// `resources/templates/list` for one page. Pi `resourceTemplatesPage` (`runtime.js:185-187`)
    /// answers an empty listing when the server has no templates at all.
    pub fn resourceTemplatesPage(self: *Client, alloc: std.mem.Allocator, cursor: ?[]const u8) !resources.Page {
        return self.page(alloc, "resources/templates/list", resources.resource_templates_key, cursor);
    }

    /// `resources/read` (`runtime.js:179-181`): the `contents` array as compact JSON.
    pub fn readResource(self: *Client, alloc: std.mem.Allocator, uri: []const u8) ![]u8 {
        var arena = std.heap.ArenaAllocator.init(self.alloc);
        defer arena.deinit();
        const aa = arena.allocator();
        var reply = try self.request("resources/read", try resources.readParams(aa, uri));
        defer reply.deinit();
        return switch (reply.message.response.payload) {
            .result => |v| resources.contentsJson(alloc, v),
            .err => error.RpcError,
        };
    }

    /// One paged listing request. A JSON-RPC error is `error.RpcError`; the caller names the
    /// server.
    fn page(self: *Client, alloc: std.mem.Allocator, method: []const u8, list_key: []const u8, cursor: ?[]const u8) !resources.Page {
        var arena = std.heap.ArenaAllocator.init(self.alloc);
        defer arena.deinit();
        const aa = arena.allocator();
        var reply = try self.request(method, try resources.pageParams(aa, cursor));
        defer reply.deinit();
        return switch (reply.message.response.payload) {
            .result => |v| resources.pageJson(alloc, v, list_key),
            .err => error.RpcError,
        };
    }

    /// tools/call with the configured per-request deadline. `arguments` should
    /// be a JSON object; null sends an empty object.
    pub fn callTool(self: *Client, alloc: std.mem.Allocator, name: []const u8, arguments: ?std.json.Value) !CallOutcome {        var arena = std.heap.ArenaAllocator.init(self.alloc);
        defer arena.deinit();
        const aa = arena.allocator();

        const args: std.json.Value = if (arguments) |a| a else try toValue(aa, EmptyObject{});
        const params = try toValue(aa, .{ .name = name, .arguments = args });
        var reply = try self.request("tools/call", params);
        defer reply.deinit();
        switch (reply.message.response.payload) {
            .result => |v| return CallOutcome{ .ok = try parseCallResult(alloc, v, .generic) },
            .err => |e| return CallOutcome{ .rpc_error = .{ .code = e.code, .message = try alloc.dupe(u8, e.message) } },
        }
    }

    /// Orderly shutdown: close the server's stdin, give it the grace period to
    /// exit, then kill its process tree and reap it. Frees the client, which
    /// must not be used afterwards. Cleanup cannot propagate errors, so kill
    /// and wait failures are ignored.
    pub fn close(self: *Client) void {
        if (self.stdin) |stdin| {
            iog.close(stdin);
            self.stdin = null;
        }
        if (self.child != null) {
            // close() cannot return an error. A failed grace sleep only ends
            // the grace period early, so it is logged and the wait stops.
            const grace_deadline = monoMs() + shutdown_grace_ms;
            const aborted = if (self.startup_cancel) |source| source.isCanceled() else false;
            while (!aborted and !self.pollExit() and monoMs() < grace_deadline) {
                iog.sleepNs(poll_ns) catch |err| {
                    std.log.warn("mcp: grace sleep failed: {}", .{err});
                    break;
                };
            }
            self.killTree();
            self.reapBlocking();
            if (builtin.os.tag == .windows) {
                if (self.child) |child| {
                    win.CloseHandle(child.id.?);
                    win.CloseHandle(child.thread_handle);
                }
            }
        }
        if (self.stdout) |stdout| stdout.close(iog.get());
        if (self.el) |*el| el.deinit();
        if (builtin.os.tag == .windows) {
            if (self.job) |job| win.CloseHandle(job);
        }
        self.line.deinit(self.alloc);
        self.pending.deinit(self.alloc);
        if (self.server_name) |name| self.alloc.free(name);
        if (self.instructions) |text| self.alloc.free(text);
        self.alloc.destroy(self);
    }

    fn spawnChild(self: *Client, server: config.ServerConfig, opts: Options) !void {
        var env = try childEnvironment(self.alloc, server, opts);
        defer env.deinit();

        const argv = try self.alloc.alloc([]const u8, server.args.len + 1);
        defer self.alloc.free(argv);
        argv[0] = server.command;
        @memcpy(argv[1..], server.args);

        var spawn_opts: std.process.SpawnOptions = .{
            .argv = argv,
            .stdin = .pipe,
            .stdout = .pipe,
            .stderr = .ignore,
            // A stdio server communicates through the pipes. Its console APIs
            // must not change the parent TUI's window title or input modes.
            .create_no_window = true,
            .environ_map = &env,
        };
        if (server.cwd) |cwd| spawn_opts.cwd = .{ .path = cwd };
        if (builtin.os.tag != .windows and builtin.os.tag != .wasi) spawn_opts.pgid = 0;

        self.child = try std.process.spawn(iog.get(), spawn_opts);
        self.assignJob();

        const child = &self.child.?;
        self.stdin = child.stdin;
        child.stdin = null;
        const stdout = child.stdout orelse return error.SpawnFailed;
        child.stdout = null;
        self.stdout = stdout;
        if (builtin.os.tag != .windows) try setNonblock(stdout.handle);
        self.el = try event_loop.EventLoop.init();
        try (&self.el.?).register(stdout.handle, .read);
    }

    /// Windows: put the child in a KILL_ON_JOB_CLOSE job so the whole tree
    /// dies with the client.
    ///
    /// The assignment is best effort, the way the background process
    /// manager does it (app/bg.zig): a process that is already in a job -
    /// inside a sandbox, a CI runner, or any job-managed host - cannot be
    /// put in a second one, and refusing to start the server there would
    /// leave the whole MCP surface dead. The direct child is killed and
    /// reaped in any case, so the server itself never outlives the client;
    /// only a grandchild it spawned can outlive it, and only when the job
    /// could not be assigned.
    fn assignJob(self: *Client) void {
        if (builtin.os.tag != .windows) return;
        const job = CreateJobObjectW(null, null) orelse return;
        var info = std.mem.zeroes(JobBasicLimitInformation);
        info.LimitFlags = JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE;
        if (SetInformationJobObject(job, JOB_OBJECT_BASIC_LIMIT_CLASS, &info, @sizeOf(JobBasicLimitInformation)) == 0) {
            win.CloseHandle(job);
            return;
        }
        if (AssignProcessToJobObject(job, self.child.?.id.?) == 0) {
            win.CloseHandle(job);
            return;
        }
        self.job = job;
    }

    fn handshake(self: *Client) !void {
        var arena = std.heap.ArenaAllocator.init(self.alloc);
        defer arena.deinit();
        const aa = arena.allocator();

        const params = try toValue(aa, .{
            .protocolVersion = protocol_version,
            .capabilities = EmptyObject{},
            .clientInfo = .{ .name = client_name, .version = client_version },
        });
        var reply = try self.request("initialize", params);
        defer reply.deinit();
        const result = switch (reply.message.response.payload) {
            .result => |v| v,
            .err => return error.InitializeRejected,
        };
        const version = stringField(result, "protocolVersion") orelse return error.MalformedResponse;
        if (!isSupportedVersion(version)) return error.UnsupportedProtocolVersion;
        if (objectField(result, "serverInfo")) |info| {
            if (stringField(info, "name")) |name| self.server_name = try self.alloc.dupe(u8, name);
        }
        if (stringField(result, "instructions")) |instructions| self.instructions = try self.alloc.dupe(u8, instructions);
        if (objectField(result, "capabilities")) |capabilities| {
            self.has_resources = objectField(capabilities, "resources") != null;
        }
        try self.writeLine(try jsonrpc.buildNotification(aa, "notifications/initialized", null));
    }

    /// Sends one request and waits for its reply. Returns the parsed reply
    /// (caller deinits). Server requests seen meanwhile are answered and
    /// notifications are skipped.
    ///
    /// Several requests may be in flight at once (a tool batch runs in
    /// parallel), so the reply is matched by its id and handed to the thread
    /// that waits for it. The connection's shared state — the id counter, the
    /// read buffer, the requests in flight — is under `mu`.
    fn request(self: *Client, method: []const u8, params: ?std.json.Value) !jsonrpc.Parsed {
        if (self.startup_cancel) |source| if (source.isCanceled()) return error.Canceled;
        // The waiter lives in this frame: the reply is handed to it.
        var waiter = Waiter{};
        self.mu.lockUncancelable(iog.get());
        const id = self.next_id;
        self.next_id += 1;
        {
            // The request's own arena lives as long as the write: its bytes
            // are the child's stdin and nothing reads them afterwards.
            var arena = std.heap.ArenaAllocator.init(self.alloc);
            defer arena.deinit();
            const framed = try jsonrpc.buildRequest(arena.allocator(), .{ .integer = id }, method, params);
            self.requests_sent += 1;
            try self.writeLine(framed);
        }
        try self.pending.put(self.alloc, id, &waiter);
        self.mu.unlock(iog.get());
        defer {
            self.mu.lockUncancelable(iog.get());
            defer self.mu.unlock(iog.get());
            _ = self.pending.remove(id);
        }

        const deadline = monoMs() + @as(i64, @intCast(self.timeout_ms));
        while (true) {
            {
                self.mu.lockUncancelable(iog.get());
                defer self.mu.unlock(iog.get());
                if (waiter.done) return waiter.reply.?;
                if (self.startup_cancel) |source| if (source.isCanceled()) return error.Canceled;
                if (self.exited) return error.ServerExited;
                const now = monoMs();
                if (now >= deadline) {
                    try self.cancel(id);
                    return error.Timeout;
                }
                // Read what arrived and hand every reply to the thread that
                // waits for it: another call of the same batch may be waiting
                // for its own reply, and this thread may be the one that
                // reads it.
                try self.pump(@min(deadline - now, poll_ms));
            }
            // The lock is given back for a moment: the other thread has to
            // be able to send its request and to read the reply that is
            // coming.
            iog.sleepNs(poll_ns) catch {};
        }
    }

    fn consume(self: *Client, n: usize) void {
        const rest = self.line.items.len - n;
        std.mem.copyForwards(u8, self.line.items[0..rest], self.line.items[n..]);
        self.line.shrinkRetainingCapacity(rest);
    }

    /// Waits up to poll_ms for stdout and reads one chunk when it is ready.
    ///
    /// Every complete line is then a message: a reply goes to the thread that
    /// waits for it, a request from the server is answered, a notification is
    /// skipped. The caller holds the lock.
    fn pump(self: *Client, timeout: i64) !void {
        var ev_buf: [event_loop.max_events]event_loop.Event = undefined;
        const events = try (&self.el.?).wait(@intCast(timeout), &ev_buf);
        for (events) |ev| {
            if (ev.fd == self.stdout.?.handle and ev.readable) try self.readOnce();
        }
        while (std.mem.indexOfScalar(u8, self.line.items, '\n')) |nl| {
            const parsed = jsonrpc.parseLine(self.alloc, self.line.items[0..nl]);
            self.consume(nl + 1);
            if (parsed) |msg| {
                var owned = msg;
                switch (owned.message) {
                    .response => |resp| {
                        // The reply belongs to the request that waits for it.
                        if (resp.id == .integer) {
                            if (self.pending.get(resp.id.integer)) |waiter| {
                                waiter.reply = owned;
                                waiter.done = true;
                                continue;
                            }
                        }
                        // Nobody waits for it: that request timed out.
                        owned.deinit();
                    },
                    .request => |req| {
                        try self.answerRequest(req);
                        owned.deinit();
                    },
                    .notification => owned.deinit(),
                }
            } else |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => self.malformed_lines += 1,
            }
        }
    }

    fn readOnce(self: *Client) !void {
        var scratch: [4096]u8 = undefined;
        const n = (&self.el.?).bridgeRead(self.stdout.?.handle, &scratch) catch |err| switch (err) {
            error.WouldBlock => return,
            else => return err,
        };
        if (n == 0) {
            self.exited = true;
            return;
        }
        try self.line.appendSlice(self.alloc, scratch[0..n]);
        if (self.line.items.len > max_line_bytes) return error.LineTooLong;
    }

    fn writeLine(self: *Client, bytes: []const u8) !void {
        const stdin = self.stdin orelse return error.ServerExited;
        iog.fileWriteAll(stdin, bytes) catch return error.WriteFailed;
        iog.fileWriteAll(stdin, "\n") catch return error.WriteFailed;
    }

    /// Server-to-client requests: ping gets an empty result, anything else gets
    /// method-not-found, so the server never waits on the client.
    fn answerRequest(self: *Client, req: jsonrpc.Request) !void {
        var arena = std.heap.ArenaAllocator.init(self.alloc);
        defer arena.deinit();
        const aa = arena.allocator();
        const framed = if (std.mem.eql(u8, req.method, "ping"))
            try jsonrpc.buildResult(aa, req.id, try toValue(aa, EmptyObject{}))
        else
            try jsonrpc.buildError(aa, req.id, err_method_not_found, "method not found", null);
        try self.writeLine(framed);
    }

    /// Tells the server to stop working on a request that timed out.
    fn cancel(self: *Client, id: i64) !void {
        var arena = std.heap.ArenaAllocator.init(self.alloc);
        defer arena.deinit();
        const aa = arena.allocator();
        const params = try toValue(aa, .{ .requestId = id, .reason = "timeout" });
        try self.writeLine(try jsonrpc.buildNotification(aa, "notifications/cancelled", params));
    }

    /// True once the child has exited and been reaped. Never blocks.
    fn pollExit(self: *Client) bool {
        if (self.reaped) return true;
        const id = (self.child orelse return true).id.?;
        if (builtin.os.tag == .windows) {
            if (WaitForSingleObject(id, 0) == WAIT_TIMEOUT) return false;
        } else {
            // 0.17: posix.waitpid is gone; linux.waitpid returns 0 while still running.
            var wstatus: i32 = 0;
            if (std.os.linux.waitpid(id, &wstatus, @intCast(std.c.W.NOHANG)) == 0) return false;
        }
        self.reaped = true;
        return true;
    }

    fn reapBlocking(self: *Client) void {
        if (self.reaped) return;
        const id = (self.child orelse return).id.?;
        if (builtin.os.tag == .windows) {
            _ = WaitForSingleObject(id, INFINITE);
        } else {
            var wstatus: i32 = 0;
            _ = std.os.linux.waitpid(id, &wstatus, 0);
        }
        self.reaped = true;
    }

    /// Kills the whole child tree. A failure means the tree is already gone.
    fn killTree(self: *Client) void {
        const child = self.child orelse return;
        // Both Windows calls are best effort and fail only once the tree has
        // already exited, which is the normal case after a clean shutdown.
        if (builtin.os.tag == .windows) {
            if (self.job) |job| _ = TerminateJobObject(job, 1);
            _ = TerminateProcess(child.id.?, 1);
        } else {
            std.posix.kill(-child.id.?, std.posix.SIG.KILL) catch |err| switch (err) {
                error.ProcessNotFound => {}, // the process group is already gone
                else => std.log.warn("mcp: kill of server group failed: {}", .{err}),
            };
        }
    }
};

/// Builds the child environment: Pi's rule for a stdio MCP server.
///
/// The child gets the whole parent environment, and the values the
/// definition carries on top of it. Pi 1.4.0 does the same: the stdio
/// transport builds `{ ...process.env, ...this.options.env }`
/// (`pi-mcp/dist/transports/stdio.js:75`), and the MCP extension fills
/// `options.env` with the definition's own `env` without ever setting
/// `inheritEnv: false` (`extensions/mcp/runtime.js:51-69`,
/// `createDefaultTransport`).
///
/// The whole environment, not a reduced one: a server the user configured
/// reads the variables the user set — the owner's `MINIMAX_API_KEY`, which
/// `bmcp-minimax` needs and which pz used to drop. A value the definition
/// carries wins over the parent's, in Pi too.
///
/// The route's server (`config.ServerConfig.preapproved`) stands in for
/// extension code, which Pi runs inside its own process with the whole
/// environment, so the same rule is right for it.
pub fn childEnvironment(alloc: std.mem.Allocator, server: config.ServerConfig, opts: Options) !std.process.Environ.Map {
    var owned_parent: ?std.process.Environ.Map = null;
    defer if (owned_parent) |*m| m.deinit();
    const parent: *const std.process.Environ.Map = opts.parent_env orelse blk: {
        owned_parent = try iog.environMap(alloc);
        break :blk &owned_parent.?;
    };
    const values = try resolveEnvValues(alloc, parent, server.env_values);
    defer values.deinit();
    return buildChildEnv(alloc, parent, server.env_names, values.items);
}

fn buildChildEnv(
    alloc: std.mem.Allocator,
    parent: *const std.process.Environ.Map,
    env_names: []const []const u8,
    env_values: []const config.EnvVar,
) !std.process.Environ.Map {
    var out = std.process.Environ.Map.init(alloc);
    errdefer out.deinit();
    // The parent environment, whole: `keys()` and `values()` are parallel
    // views of the same map.
    const keys = parent.keys();
    const values = parent.values();
    for (keys, values) |key, value| try out.put(key, value);
    // The names the definition asks for are in it already; they are copied
    // again so that a name is looked up in the parent, as it was.
    for (env_names) |name| {
        if (parent.get(name)) |value| try out.put(name, value);
    }
    // The definition's own values win over the parent's.
    for (env_values) |v| {
        try out.put(v.name, v.value);
    }
    return out;
}

/// The values of a definition, resolved. The resolved strings are owned by
/// the allocator the values were resolved with.
const ResolvedValues = struct {
    alloc: std.mem.Allocator,
    items: []config.EnvVar,

    fn deinit(self: ResolvedValues) void {
        for (self.items) |v| self.alloc.free(v.value);
        self.alloc.free(self.items);
    }
};

/// The environment a value is resolved against: the environment the server
/// is started with. Pi resolves a value against the environment of its own
/// process (`core/resolve-config-value.js:71-73`), and the server is
/// started with the environment of the pz process.
const ParentEnv = struct {
    map: *const std.process.Environ.Map,

    fn get(ctx: ?*anyopaque, name: []const u8) ?[]const u8 {
        const self: *const ParentEnv = @ptrCast(@alignCast(ctx.?));
        return self.map.get(name);
    }
};

/// Resolves the values a definition carries, the way Pi resolves them when
/// the server starts (`extensions/mcp/runtime.js:60-63`).
///
/// A value that cannot be resolved is an error: the server does not start,
/// and neither does Pi's.
fn resolveEnvValues(
    alloc: std.mem.Allocator,
    parent: *const std.process.Environ.Map,
    values: []const config.EnvVar,
) !ResolvedValues {
    const items = try alloc.alloc(config.EnvVar, values.len);
    var resolved: usize = 0;
    errdefer {
        for (items[0..resolved]) |v| alloc.free(v.value);
        alloc.free(items);
    }
    var ctx = ParentEnv{ .map = parent };
    const lookup: config_value.EnvLookup = .{ .ctx = &ctx, .get = ParentEnv.get };
    for (values, 0..) |v, i| {
        items[i] = .{
            .name = v.name,
            .value = try config_value.resolve(alloc, v.value, lookup, &config_value.runShell, parent),
        };
        resolved += 1;
    }
    return .{ .alloc = alloc, .items = items };
}

const EmptyObject = struct {};

/// Serializes a Zig value to JSON and parses it back as a std.json.Value that
/// lives in `alloc`. Use an arena.
pub fn toValue(alloc: std.mem.Allocator, value: anytype) !std.json.Value {
    const text = try std.json.Stringify.valueAlloc(alloc, value, .{});
    return std.json.parseFromSliceLeaky(std.json.Value, alloc, text, .{});
}

pub fn objectField(v: std.json.Value, key: []const u8) ?std.json.Value {
    if (v != .object) return null;
    return v.object.get(key);
}

pub fn stringField(v: std.json.Value, key: []const u8) ?[]const u8 {
    const f = objectField(v, key) orelse return null;
    return if (f == .string) f.string else null;
}

pub fn isSupportedVersion(version: []const u8) bool {
    for (supported_versions) |supported| {
        if (std.mem.eql(u8, version, supported)) return true;
    }
    return false;
}

pub fn parseTool(alloc: std.mem.Allocator, item: std.json.Value) !Tool {
    const name = stringField(item, "name") orelse return error.MalformedResponse;
    if (name.len == 0) return error.MalformedResponse;
    const description = stringField(item, "description") orelse "";
    const name_owned = try alloc.dupe(u8, name);
    errdefer alloc.free(name_owned);
    const description_owned = try alloc.dupe(u8, description);
    errdefer alloc.free(description_owned);
    const schema_owned = if (objectField(item, "inputSchema")) |schema|
        try std.json.Stringify.valueAlloc(alloc, schema, .{})
    else
        try alloc.dupe(u8, "{}");
    return .{ .name = name_owned, .description = description_owned, .input_schema = schema_owned };
}

pub const ResultMode = enum { generic, hub_workflow };

pub fn parseCallResult(alloc: std.mem.Allocator, result: std.json.Value, mode: ResultMode) !CallResult {
    if (mode == .hub_workflow and (result != .object or !hub_result.bounded(result, 0))) return error.MalformedResponse;
    const content = objectField(result, "content");
    if (mode == .generic and (content == null or content.? != .array)) return error.MalformedResponse;
    var text = std.ArrayList(u8).empty;
    errdefer text.deinit(alloc);
    // Generic interpretation is unchanged. Rich mode retains raw blocks for the adapter.
    if (mode == .generic) {
        for (content.?.array.items, 0..) |part, idx| {
            if (idx > 0) try text.append(alloc, '\n');
            const kind = stringField(part, "type") orelse return error.MalformedResponse;
            if (std.mem.eql(u8, kind, "text")) {
                const body = stringField(part, "text") orelse return error.MalformedResponse;
                try text.appendSlice(alloc, body);
            } else {
                try text.append(alloc, '[');
                try text.appendSlice(alloc, kind);
                try text.append(alloc, ']');
            }
        }
    }
    const is_error = if (objectField(result, "isError")) |flag| switch (flag) {
        .bool => |b| b,
        else => return error.MalformedResponse,
    } else false;
    const content_json = if (content) |value| try std.json.Stringify.valueAlloc(alloc, value, .{}) else null;
    errdefer if (content_json) |bytes| alloc.free(bytes);
    const details_json = if (objectField(result, "structuredContent")) |details|
        try std.json.Stringify.valueAlloc(alloc, details, .{})
    else
        null;
    errdefer if (details_json) |bytes| alloc.free(bytes);
    return .{
        .is_error = is_error,
        .text = try text.toOwnedSlice(alloc),
        .content_json = content_json,
        .details_json = details_json,
    };
}

fn setNonblock(fd: std.posix.fd_t) !void {
    const flags_rc = std.posix.system.fcntl(fd, std.posix.F.GETFL, @as(c_int, 0));
    switch (std.posix.errno(flags_rc)) {
        .SUCCESS => {
            const flags: c_int = @intCast(flags_rc);
            const rc = std.posix.system.fcntl(fd, std.posix.F.SETFL, flags | @as(c_int, @bitCast(std.posix.O{ .NONBLOCK = true })));
            switch (std.posix.errno(rc)) {
                .SUCCESS => {},
                else => |err| return std.posix.unexpectedErrno(err),
            }
        },
        else => |err| return std.posix.unexpectedErrno(err),
    }
}

/// Monotonic milliseconds. Deadlines must not move with the wall clock.
fn monoMs() i64 {
    const ns = std.Io.Clock.now(.awake, iog.get()).nanoseconds;
    return @intCast(@divTrunc(ns, std.time.ns_per_ms));
}

// ── tests ────────────────────────────────────────────────────────────────

fn mockServerPath() []const u8 {
    const build_options = @import("build_options");
    return build_options.mcp_mock_server_path;
}

fn mockServer(args: []const []const u8, timeout_ms: u64) config.ServerConfig {
    return .{
        .name = "mock",
        .command = mockServerPath(),
        .args = args,
        .env_names = &.{"PZ_MCP_TOKEN"},
        .timeout_ms = timeout_ms,
    };
}

/// Parses a JSON object literal for use as tools/call arguments.
fn parseArgs(json: []const u8) !std.json.Parsed(std.json.Value) {
    return std.json.parseFromSlice(std.json.Value, testing.allocator, json, .{});
}

fn expectEnvValue(client: *Client, args_json: []const u8, want: []const u8) !void {
    var args = try parseArgs(args_json);
    defer args.deinit();
    const outcome = try client.callTool(testing.allocator, "env", args.value);
    defer outcome.deinit(testing.allocator);
    switch (outcome) {
        .ok => |r| try testing.expectEqualStrings(want, r.text),
        .rpc_error => return error.TestUnexpectedRpcError,
    }
}

test "handshake: tools/call succeeds only after notifications/initialized" {
    const client = try Client.start(testing.allocator, mockServer(&.{}, 5000), .{});
    defer client.close();
    try testing.expectEqualStrings("mcp-mock", client.server_name.?);

    var args = try parseArgs("{\"text\":\"hi\"}");
    defer args.deinit();
    const outcome = try client.callTool(testing.allocator, "echo", args.value);
    defer outcome.deinit(testing.allocator);
    switch (outcome) {
        .ok => |r| {
            try testing.expect(!r.is_error);
            try testing.expectEqualStrings("hi", r.text);
        },
        .rpc_error => return error.TestUnexpectedRpcError,
    }
}

test "handshake: an unsupported protocol version fails and kills the server" {
    try testing.expectError(
        error.UnsupportedProtocolVersion,
        Client.start(testing.allocator, mockServer(&.{ "--proto", "1999-01-01" }, 5000), .{}),
    );
}

test "a disabled server is not started" {
    var server = mockServer(&.{}, 5000);
    server.enabled = false;
    try testing.expectError(error.ServerDisabled, Client.start(testing.allocator, server, .{}));
}

test "tools/list follows nextCursor across pages" {
    const client = try Client.start(testing.allocator, mockServer(&.{}, 5000), .{});
    defer client.close();
    const outcome = try client.listTools(testing.allocator);
    defer outcome.deinit(testing.allocator);
    const tools = switch (outcome) {
        .tools => |t| t,
        .rpc_error => return error.TestUnexpectedRpcError,
    };
    try testing.expectEqual(@as(usize, 6), tools.len);
    try testing.expectEqualStrings("echo", tools[0].name);
    try testing.expectEqualStrings("env", tools[1].name);
    try testing.expectEqualStrings("fail", tools[2].name);
    try testing.expectEqualStrings("relay", tools[5].name);
    try testing.expect(std.mem.indexOf(u8, tools[0].input_schema, "\"type\":\"object\"") != null);
}

test "tools/call reports a tool-level failure as is_error" {
    const client = try Client.start(testing.allocator, mockServer(&.{}, 5000), .{});
    defer client.close();
    const outcome = try client.callTool(testing.allocator, "fail", null);
    defer outcome.deinit(testing.allocator);
    switch (outcome) {
        .ok => |r| {
            try testing.expect(r.is_error);
            try testing.expectEqualStrings("boom", r.text);
        },
        .rpc_error => return error.TestUnexpectedRpcError,
    }
}

test "tools/call maps a JSON-RPC error response to rpc_error" {
    const client = try Client.start(testing.allocator, mockServer(&.{}, 5000), .{});
    defer client.close();
    const outcome = try client.callTool(testing.allocator, "no-such-tool", null);
    defer outcome.deinit(testing.allocator);
    switch (outcome) {
        .ok => return error.TestUnexpectedOk,
        .rpc_error => |e| try testing.expectEqual(@as(i64, -32602), e.code),
    }
}

test "a request with no reply times out, and the client stays usable" {
    const client = try Client.start(testing.allocator, mockServer(&.{}, 200), .{});
    defer client.close();
    const started = monoMs();
    try testing.expectError(error.Timeout, client.callTool(testing.allocator, "hang", null));
    try testing.expect(monoMs() - started < 5000);

    const outcome = try client.callTool(testing.allocator, "echo", null);
    defer outcome.deinit(testing.allocator);
    try testing.expect(outcome == .ok);
}

test "malformed lines, notifications and stray replies are skipped" {
    const client = try Client.start(testing.allocator, mockServer(&.{"--garbage"}, 5000), .{});
    defer client.close();
    var args = try parseArgs("{\"text\":\"still works\"}");
    defer args.deinit();
    const outcome = try client.callTool(testing.allocator, "echo", args.value);
    defer outcome.deinit(testing.allocator);
    switch (outcome) {
        .ok => |r| try testing.expectEqualStrings("still works", r.text),
        .rpc_error => return error.TestUnexpectedRpcError,
    }
    // Two bad lines were written before each of the two replies; the
    // notification and the stray response are not counted.
    try testing.expectEqual(@as(u64, 4), client.malformed_lines);
}

test "server requests are answered: ping with {} and others with method not found" {
    const client = try Client.start(testing.allocator, mockServer(&.{}, 5000), .{});
    defer client.close();
    const outcome = try client.callTool(testing.allocator, "relay", null);
    defer outcome.deinit(testing.allocator);
    switch (outcome) {
        .ok => |r| {
            try testing.expect(std.mem.indexOf(u8, r.text, "\"id\":78") != null);
            try testing.expect(std.mem.indexOf(u8, r.text, "\"result\":{}") != null);
            try testing.expect(std.mem.indexOf(u8, r.text, "\"id\":77") != null);
            try testing.expect(std.mem.indexOf(u8, r.text, "-32601") != null);
        },
        .rpc_error => return error.TestUnexpectedRpcError,
    }
}

test "a server that exits mid-request fails fast with ServerExited" {
    const client = try Client.start(testing.allocator, mockServer(&.{}, 10_000), .{});
    defer client.close();
    const started = monoMs();
    try testing.expectError(error.ServerExited, client.callTool(testing.allocator, "crash", null));
    try testing.expect(monoMs() - started < 5000);
}

test "MCP-ENV the child env is the whole parent environment" {
    var parent = std.process.Environ.Map.init(testing.allocator);
    defer parent.deinit();
    try parent.put("PATH", "/bin");
    try parent.put("PZ_MCP_TOKEN", "tok-1");
    try parent.put("MINIMAX_API_KEY", "fake-key");
    try parent.put("UNRELATED", "x");

    var env = try buildChildEnv(testing.allocator, &parent, &.{"PZ_MCP_TOKEN"}, &.{});
    defer env.deinit();
    try testing.expectEqualStrings("/bin", env.get("PATH").?);
    try testing.expectEqualStrings("tok-1", env.get("PZ_MCP_TOKEN").?);
    // Pi's rule: the whole parent environment reaches the server, so a
    // variable the user set is there (`pi-mcp/dist/transports/stdio.js:75`).
    try testing.expectEqualStrings("fake-key", env.get("MINIMAX_API_KEY").?);
    try testing.expectEqualStrings("x", env.get("UNRELATED").?);
}

test "MCP-ENV a value the config carries wins over the parent environment" {
    var parent = std.process.Environ.Map.init(testing.allocator);
    defer parent.deinit();
    try parent.put("SYSTEMROOT", "C:/Windows");

    const values = [_]config.EnvVar{.{ .name = "SYSTEMROOT", .value = "D:/Other" }};
    var env = try buildChildEnv(testing.allocator, &parent, &.{}, &values);
    defer env.deinit();
    try testing.expectEqualStrings("D:/Other", env.get("SYSTEMROOT").?);
}

test "MCP-ENV the server process sees a variable of the parent environment" {
    var parent = try iog.environMap(testing.allocator);
    defer parent.deinit();
    try parent.put("PZ_MCP_TOKEN", "tok-1");
    try parent.put("MINIMAX_API_KEY", "fake-key");

    const client = try Client.start(testing.allocator, mockServer(&.{}, 5000), .{ .parent_env = &parent });
    defer client.close();
    try expectEnvValue(client, "{\"name\":\"PZ_MCP_TOKEN\"}", "tok-1");
    try expectEnvValue(client, "{\"name\":\"MINIMAX_API_KEY\"}", "fake-key");
}

test "MCP-ENVX the definition's env value reaches the server expanded" {
    var parent = std.process.Environ.Map.init(testing.allocator);
    defer parent.deinit();
    try parent.put("PZ_MCP_TOKEN", "tok-1");

    var server = mockServer(&.{}, 5000);
    // Pi resolves the value when the server starts
    // (`extensions/mcp/runtime.js:60-63`): `${PZ_MCP_TOKEN}` is the
    // variable's value.
    server.env_values = &.{.{ .name = "PZ_MCP_TOKEN", .value = "${PZ_MCP_TOKEN}-expanded" }};

    const client = try Client.start(testing.allocator, server, .{ .parent_env = &parent });
    defer client.close();
    // The server reads the variable out of its own environment: the value
    // the definition carries, expanded, and not the text of the
    // definition.
    try expectEnvValue(client, "{\"name\":\"PZ_MCP_TOKEN\"}", "tok-1-expanded");
}

test "MCP-ENVX a command in the definition's env value is run" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var parent = std.process.Environ.Map.init(testing.allocator);
    defer parent.deinit();

    var server = mockServer(&.{}, 5000);
    // The whole value is the command (`docs/mcp.md:81`).
    server.env_values = &.{.{ .name = "PZ_MCP_TOKEN", .value = "!printf from-the-command" }};

    const client = try Client.start(testing.allocator, server, .{ .parent_env = &parent });
    defer client.close();
    try expectEnvValue(client, "{\"name\":\"PZ_MCP_TOKEN\"}", "from-the-command");
}

test "MCP-ENVX a value that cannot be resolved stops the server" {
    var parent = std.process.Environ.Map.init(testing.allocator);
    defer parent.deinit();

    var server = mockServer(&.{}, 5000);
    server.env_values = &.{.{ .name = "PZ_MCP_TOKEN", .value = "${PZ_MCP_MISSING}" }};
    // Pi refuses to start a server whose value it cannot resolve
    // (`core/resolve-config-value.js:199-218`), and so does pz.
    try testing.expectError(error.UnsetVariable, Client.start(testing.allocator, server, .{ .parent_env = &parent }));

    var failing = mockServer(&.{}, 5000);
    failing.env_values = &.{.{ .name = "PZ_MCP_TOKEN", .value = "!exit 3" }};
    try testing.expectError(error.CommandFailed, Client.start(testing.allocator, failing, .{ .parent_env = &parent }));
}

test "PANIC-OVF a batch of concurrent tool calls each gets the answer to its own call" {
    // A tool batch runs in parallel (`agent-loop.js:369-379`), so two calls
    // of one batch can reach the same server at the same time. The client
    // matches every reply by its id and hands it to the thread that waits for
    // it, so no call ever gets another call's answer.
    //
    // Before the fix the connection's read buffer and its id counter were
    // used by both threads at once: the buffer was appended to and consumed
    // from concurrently, and the run died with `panic: integer overflow` (or
    // with a call that timed out, waiting for an answer another call had
    // taken).
    const count = 8;
    const Worker = struct {
        client: *Client,
        index: usize,
        /// The answer this call got, if it got one.
        text: [32]u8 = undefined,
        text_len: usize = 0,
        failed: bool = false,

        fn run(self: *@This()) void {
            var arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
            defer arena.deinit();
            const aa = arena.allocator();
            const want = std.fmt.allocPrint(aa, "call-{d}", .{self.index}) catch {
                self.failed = true;
                return;
            };
            const args = toValue(aa, .{ .text = want }) catch {
                self.failed = true;
                return;
            };
            const outcome = self.client.callTool(std.heap.smp_allocator, "echo", args) catch {
                self.failed = true;
                return;
            };
            defer outcome.deinit(std.heap.smp_allocator);
            switch (outcome) {
                .ok => |r| {
                    if (r.text.len > self.text.len) {
                        self.failed = true;
                        return;
                    }
                    @memcpy(self.text[0..r.text.len], r.text);
                    self.text_len = r.text.len;
                },
                .rpc_error => self.failed = true,
            }
        }
    };

    // The client's own allocations come from a thread-safe allocator: the
    // calls run at the same time, and the answer of a call is parsed after
    // the lock is given back.
    const client = try Client.start(std.heap.smp_allocator, mockServer(&.{}, 20000), .{});
    defer client.close();

    var workers: [count]Worker = undefined;
    var threads: [count]std.Thread = undefined;
    for (&workers, 0..) |*worker, index| {
        worker.* = .{ .client = client, .index = index };
        threads[index] = try std.Thread.spawn(.{}, Worker.run, .{worker});
    }
    for (threads) |thread| thread.join();

    for (workers, 0..) |worker, index| {
        try testing.expect(!worker.failed);
        const want = try std.fmt.allocPrint(testing.allocator, "call-{d}", .{index});
        defer testing.allocator.free(want);
        try testing.expectEqualStrings(want, worker.text[0..worker.text_len]);
    }
}
