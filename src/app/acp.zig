//! `pz --mode acp`: pz as an agent of the Agent Client Protocol, version 1 (`docs/acp-mode.md`).
//!
//! Two kinds of process, both pz:
//!
//!  * `serve` is the one the client starts. It speaks JSON-RPC over stdin and stdout, answers
//!    `initialize`, checks every message, and starts a process for each `session/new`.
//!  * `runSession` is that process (`--acp-session`): one session, its turns and its tools. It gets the
//!    client's own `session/new`, `session/prompt`, `session/set_mode` and `session/cancel` lines
//!    and writes the answers and the `session/update` notifications, which `serve` passes on.
//!    It asks the client for permission (`acp_permission.zig`): the id of such a request names
//!    the session, and `serve` gives the client's answer to that one.
//!
//! A session is a process because the protocol lets a connection have several of them, each in
//! the folder its `cwd` names, and a working directory belongs to a process: settings, resources,
//! sessions, tools and agents all read it. So each of them finds the session's folder without
//! knowing about ACP.
//!
//! The pipes carry the end. When the client goes away, `serve` closes the stdin of every session,
//! and so does its own death, however it dies. A session whose stdin ends stops its turn with the
//! tools it runs, and leaves.
const std = @import("std");
const iog = @import("iog");
const core = @import("../core.zig");
const wire = @import("../modes/acp_event.zig");
const permission = @import("acp_permission.zig");
const report = @import("report.zig");
const rpc_images = @import("rpc_images.zig");
const version = @import("cli.zig").version;
const rt = @import("runtime.zig");
const TurnState = @import("turn_state.zig").TurnState;
const RpcInput = @import("rpc_input.zig").RpcInput;

const Value = std.json.Value;

/// A line of a session that is not for the client: why it could not start.
const failed_prefix = "{\"pz\":\"failed\",\"message\":";

/// Another such line: what became of the oldest open `session/set_mode`. The line of an answer
/// belongs to the prompt alone, which can run at the same time.
const mode_prefix = "{\"pz\":\"mode\",\"refused\":";

const line_too_long = "The message is longer than 8 MiB.";

// ---------------------------------------------------------------------------
// one message
// ---------------------------------------------------------------------------

const Method = enum {
    initialize,
    @"session/new",
    @"session/prompt",
    @"session/set_mode",
    @"session/cancel",
};

/// What a line of the client is.
const Message = union(enum) {
    request: struct { id: []const u8, method: []const u8, params: ?Value },
    notification: struct { method: []const u8, params: ?Value },
    /// An answer to a request of pz. `result` is null when it is an error.
    response: struct { id: ?Value, result: ?Value },
    invalid: struct { id: []const u8 = "null", code: wire.Code, text: []const u8 },
};

/// Everything in the result lives in `arena` or in `line`.
fn parseMessage(arena: std.mem.Allocator, line: []const u8) error{OutOfMemory}!Message {
    if (!std.unicode.utf8ValidateSlice(line)) return .{ .invalid = .{ .code = .parse_error, .text = "The message is not UTF-8." } };
    const value = std.json.parseFromSliceLeaky(Value, arena, line, .{ .duplicate_field_behavior = .use_last }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .invalid = .{ .code = .parse_error, .text = "The message is not valid JSON." } },
    };
    if (value != .object) return .{ .invalid = .{ .code = .invalid_request, .text = "A message is one JSON object." } };
    const object = value.object;
    var id: ?[]const u8 = null;
    if (object.get("id")) |raw| switch (raw) {
        .null, .integer, .string => id = try std.json.Stringify.valueAlloc(arena, raw, .{}),
        else => return .{ .invalid = .{ .code = .invalid_request, .text = "An id is a string, an integer or null." } },
    };
    const text = object.get("jsonrpc");
    if (text == null or text.? != .string or !std.mem.eql(u8, text.?.string, "2.0")) {
        return .{ .invalid = .{ .id = id orelse "null", .code = .invalid_request, .text = "jsonrpc must be \"2.0\"." } };
    }
    const method = object.get("method") orelse {
        if (object.contains("error")) return .{ .response = .{ .id = object.get("id"), .result = null } };
        if (object.get("result")) |said| return .{ .response = .{ .id = object.get("id"), .result = said } };
        return .{ .invalid = .{ .id = id orelse "null", .code = .invalid_request, .text = "The message has no method." } };
    };
    if (method != .string) return .{ .invalid = .{ .id = id orelse "null", .code = .invalid_request, .text = "method must be a string." } };
    const params = object.get("params");
    if (id) |known| return .{ .request = .{ .id = known, .method = method.string, .params = params } };
    return .{ .notification = .{ .method = method.string, .params = params } };
}

/// The text of a required field, or null.
fn textField(params: ?Value, name: []const u8) ?[]const u8 {
    const value = params orelse return null;
    if (value != .object) return null;
    const field = value.object.get(name) orelse return null;
    return if (field == .string) field.string else null;
}

/// A field that is absent or null, or an empty list: the client asks for nothing with it.
fn unset(params: Value, name: []const u8) bool {
    const field = params.object.get(name) orelse return true;
    return field == .null or (field == .array and field.array.items.len == 0);
}

const NewSession = struct {
    cwd: []const u8,
    /// The names of the MCP servers the client wants, for the notice that they do not run.
    servers: []const []const u8,
};

/// `NewSessionRequest`, or the reason it is refused.
fn parseNewSession(arena: std.mem.Allocator, params_in: ?Value) error{OutOfMemory}!union(enum) { ok: NewSession, refused: []const u8 } {
    const params = params_in orelse return .{ .refused = "session/new needs params." };
    if (params != .object) return .{ .refused = "params must be an object." };
    const cwd = textField(params, "cwd") orelse return .{ .refused = "cwd must be a string." };
    if (!std.fs.path.isAbsolute(cwd)) return .{ .refused = "cwd must be an absolute path." };
    if (std.mem.indexOfScalar(u8, cwd, 0) != null) return .{ .refused = "cwd is not a path." };
    var dir = std.Io.Dir.openDirAbsolute(iog.get(), cwd, .{}) catch return .{ .refused = "cwd is not a folder pz can open." };
    dir.close(iog.get());
    const list = params.object.get("mcpServers") orelse return .{ .refused = "mcpServers must be an array." };
    if (list != .array) return .{ .refused = "mcpServers must be an array." };
    const names = try arena.alloc([]const u8, list.array.items.len);
    for (list.array.items, names) |server, *name| {
        name.* = textField(server, "name") orelse return .{ .refused = "An MCP server needs a name." };
        // A server without a type is a stdio one. The others need a capability pz does not offer.
        if (server.object.get("type")) |kind| {
            if (kind != .string or !std.mem.eql(u8, kind.string, "stdio")) return .{ .refused = "pz takes only stdio MCP servers." };
        }
        if (textField(server, "command") == null) return .{ .refused = "An MCP server needs a command." };
    }
    // Both need a capability pz does not offer, and a session without them is not the one the
    // client asked for.
    if (!unset(params, "additionalDirectories")) return .{ .refused = "pz does not support additionalDirectories." };
    if (!unset(params, "systemPrompt")) return .{ .refused = "pz does not support systemPrompt." };
    return .{ .ok = .{ .cwd = cwd, .servers = names } };
}

// ---------------------------------------------------------------------------
// the agent the client starts
// ---------------------------------------------------------------------------

pub const Launch = struct {
    /// The program of a session: pz itself.
    exe: []const u8,
    /// pz's own arguments. Every session gets them, so its model, profile and settings are the
    /// ones the client's configuration names.
    args: []const []const u8,
    /// Whether a prompt may hold pictures.
    images: bool,
    /// How long the sessions may take to stop their turns once the client is gone.
    stop_ms: i64 = 10_000,
};

const Session = struct {
    server: *Server,
    child: std.process.Child,
    /// Its input. Only the thread of `serve` uses it. It is not in `child`, whose files `relay`
    /// closes when the process has ended.
    stdin: ?std.Io.File = null,
    thread: std.Thread = undefined,

    // ---- under `server.mu` -------------------------------------------------
    /// Null until the session said it is there.
    sid: ?[]u8 = null,
    /// The id of the request the session works on, as JSON text.
    pending: ?[]u8,
    /// The client stopped that request.
    cancelled: bool = false,
    /// The ids of the `session/set_mode` requests without an answer, the oldest first.
    modes: std.ArrayListUnmanaged([]u8) = .empty,
    /// The MCP servers the client named, as one text. Null when it named none.
    servers: ?[]u8,
    /// Why the session could not start, when it said so.
    failure: ?[]u8 = null,
    /// The process has closed its output: nothing more comes and nobody reads its input.
    over: bool = false,

    fn closeStdin(self: *Session) void {
        const stdin = self.stdin orelse return;
        stdin.close(iog.get());
        self.stdin = null;
    }

    fn deinit(self: *Session) void {
        self.closeStdin();
        const alloc = self.server.alloc;
        for ([_]?[]u8{ self.sid, self.pending, self.servers, self.failure }) |owned| if (owned) |text| alloc.free(text);
        for (self.modes.items) |id| alloc.free(id);
        self.modes.deinit(alloc);
        alloc.destroy(self);
    }

    /// Passes the session's lines on until its output ends, then answers what it left open.
    fn relay(self: *Session) void {
        const server = self.server;
        const io = iog.get();
        var buf: [16 * 1024]u8 = undefined;
        var reader = self.child.stdout.?.readerStreaming(io, &buf);
        var line: std.Io.Writer.Allocating = .init(server.alloc);
        defer line.deinit();
        while (true) {
            line.clearRetainingCapacity();
            const whole = if (reader.interface.streamDelimiter(&line.writer, '\n')) |_| true else |err| switch (err) {
                error.EndOfStream => false,
                error.ReadFailed, error.WriteFailed => {
                    std.log.err("acp: could not read a session: {s}", .{@errorName(err)});
                    break;
                },
            };
            if (!whole) {
                // Half a line is not a message. It is what a process that died was writing.
                if (line.written().len != 0) std.log.warn("acp: a session ended in the middle of a line", .{});
                break;
            }
            reader.interface.toss(1);
            self.forward(line.written()) catch |err| {
                // The client does not read any more, or memory is out. The session is read to
                // its end all the same, or it would wait for its output for ever.
                if (err != error.WriteFailed) std.log.err("acp: a line of a session was lost: {s}", .{@errorName(err)});
                server.clientGone();
            };
        }

        server.mu.lockUncancelable(io);
        self.over = true;
        const pending = self.pending;
        self.pending = null;
        const cancelled = self.cancelled;
        server.cv.broadcast(io);
        server.mu.unlock(io);
        const term = self.child.wait(io) catch |err| failed: {
            std.log.err("acp: could not wait for a session: {s}", .{@errorName(err)});
            break :failed std.process.Child.Term{ .unknown = 0 };
        };
        if (term != .exited or term.exited != 0) std.log.warn("acp: a session {f}", .{term});
        // `over` keeps the other thread from adding one.
        for (self.modes.items) |id| server.fail(id, .internal_error, "The session's process ended. Its stderr says more.", null) catch server.clientGone();
        if (pending) |id| {
            defer server.alloc.free(id);
            (if (cancelled and self.sid != null)
                server.result(id, .{ .stopReason = @tagName(wire.StopReason.cancelled) })
            else
                server.fail(id, .internal_error, self.failure orelse "The session's process ended. Its stderr says more.", null)) catch server.clientGone();
        }
    }

    /// The prefixes are those of `modes/acp_event.zig`, which wrote the line in the other process.
    fn forward(self: *Session, line: []const u8) !void {
        const server = self.server;
        const io = iog.get();
        if (std.mem.startsWith(u8, line, wire.method_prefix)) return server.write(line);
        if (std.mem.startsWith(u8, line, wire.response_prefix)) {
            const Answer = struct { result: ?struct { sessionId: ?[]const u8 = null } = null };
            const starting = self.sid == null;
            const sid: ?[]u8 = if (!starting) null else sid: {
                const said = try std.json.parseFromSlice(Answer, server.alloc, line, .{ .ignore_unknown_fields = true });
                defer said.deinit();
                break :sid try server.alloc.dupe(u8, (said.value.result orelse break :sid null).sessionId orelse break :sid null);
            };
            // The client may send its next request as soon as it reads the answer, so this one
            // is over before the answer goes out.
            server.mu.lockUncancelable(io);
            const pending = self.pending;
            self.pending = null;
            const cancelled = self.cancelled;
            self.cancelled = false;
            if (sid != null) self.sid = sid;
            server.mu.unlock(io);
            defer if (pending) |id| server.alloc.free(id);
            // A cancelled prompt ends as one, also when the turn was quicker than the cancel or
            // ended in an error because of it.
            if (cancelled) return server.result(pending.?, .{ .stopReason = @tagName(wire.StopReason.cancelled) });
            try server.write(line);
            if (sid != null) try self.noticeServers();
            return;
        }
        if (std.mem.startsWith(u8, line, failed_prefix)) {
            const said = try std.json.parseFromSlice(struct { message: []const u8 }, server.alloc, line, .{ .ignore_unknown_fields = true });
            defer said.deinit();
            self.failure = try server.alloc.dupe(u8, said.value.message);
            return;
        }
        if (std.mem.startsWith(u8, line, mode_prefix)) {
            const said = try std.json.parseFromSlice(struct { refused: ?[]const u8 }, server.alloc, line, .{ .ignore_unknown_fields = true });
            defer said.deinit();
            server.mu.lockUncancelable(io);
            const id = if (self.modes.items.len == 0) null else self.modes.orderedRemove(0);
            server.mu.unlock(io);
            const known = id orelse return;
            defer server.alloc.free(known);
            return if (said.value.refused) |why| server.fail(known, .invalid_params, why, null) else server.result(known, struct {}{});
        }
        // Something in the process wrote to stdout. The client gets protocol lines only.
        try iog.stderrWrite(line);
        try iog.stderrWrite("\n");
    }

    /// The MCP servers of `session/new` do not run yet. The protocol has a notice for that; a
    /// client that shows none has it in pz's log.
    fn noticeServers(self: *Session) !void {
        const names = self.servers orelse return;
        std.log.warn("acp: session {s}: pz does not start the client's MCP servers yet: {s}", .{ self.sid.?, names });
        if (!self.server.notices) return;
        const text = try std.fmt.allocPrint(self.server.alloc, "pz does not start the client's MCP servers yet: {s}. Servers in pz's own configuration work.", .{names});
        defer self.server.alloc.free(text);
        try self.server.update(self.sid.?, .{
            .sessionUpdate = "notice",
            .severity = "warning",
            .title = "MCP servers not started",
            .description = text,
        });
    }
};

const Server = struct {
    alloc: std.mem.Allocator,
    launch: Launch,
    input: RpcInput,
    out: *std.Io.Writer,
    /// One message at a time on stdout.
    out_mu: std.Io.Mutex = .init,
    initialized: bool = false,
    /// The client shows `notice` updates.
    notices: bool = false,
    gone: std.atomic.Value(bool) = .init(false),

    mu: std.Io.Mutex = .init,
    cv: std.Io.Condition = .init,
    /// Only the thread of `serve` changes the list.
    sessions: std.ArrayListUnmanaged(*Session) = .empty,

    // ---- output ------------------------------------------------------------

    fn write(self: *Server, line: []const u8) !void {
        const io = iog.get();
        self.out_mu.lockUncancelable(io);
        defer self.out_mu.unlock(io);
        try self.out.writeAll(line);
        try self.out.writeAll("\n");
        try self.out.flush();
    }

    fn result(self: *Server, id: []const u8, value: anytype) !void {
        const io = iog.get();
        self.out_mu.lockUncancelable(io);
        defer self.out_mu.unlock(io);
        try (wire.Wire{ .alloc = self.alloc, .out = self.out }).result(id, value);
    }

    fn fail(self: *Server, id: []const u8, code: wire.Code, message: []const u8, sid: ?[]const u8) !void {
        const io = iog.get();
        self.out_mu.lockUncancelable(io);
        defer self.out_mu.unlock(io);
        try (wire.Wire{ .alloc = self.alloc, .out = self.out }).fail(id, code, message, sid);
    }

    fn update(self: *Server, sid: []const u8, value: anytype) !void {
        const io = iog.get();
        self.out_mu.lockUncancelable(io);
        defer self.out_mu.unlock(io);
        try (wire.Wire{ .alloc = self.alloc, .out = self.out }).update(sid, value);
    }

    /// Nobody reads the output. The loop is waiting for the client's next line, which may never
    /// come, so it is woken.
    fn clientGone(self: *Server) void {
        self.gone.store(true, .release);
        const notifier = self.input.watchdogNotifier();
        notifier.notify_fn(notifier.context);
    }

    // ---- input -------------------------------------------------------------

    fn loop(self: *Server) !void {
        while (!self.gone.load(.acquire)) {
            self.reap();
            const line = try self.input.next();
            if (line.notified) continue;
            if (line.oversized) {
                try self.fail("null", .invalid_request, line_too_long, null);
                continue;
            }
            const raw = line.text orelse return;
            defer self.alloc.free(raw);
            const text = std.mem.trim(u8, raw, " \t\r\n");
            if (text.len == 0) continue;
            var arena = std.heap.ArenaAllocator.init(self.alloc);
            defer arena.deinit();
            try self.handle(arena.allocator(), text);
        }
    }

    fn handle(self: *Server, arena: std.mem.Allocator, line: []const u8) !void {
        switch (try parseMessage(arena, line)) {
            .invalid => |bad| try self.fail(bad.id, bad.code, bad.text, null),
            .response => |said| if (self.asking(said.id)) |session| self.send(session, line) else std.log.warn("acp: the client answered a request pz did not send", .{}),
            .notification => |note| {
                // A notification is never answered, not even an unknown one.
                if (!self.initialized or std.meta.stringToEnum(Method, note.method) != .@"session/cancel") {
                    std.log.info("acp: ignored the notification {s}", .{note.method});
                    return;
                }
                try self.cancel(textField(note.params, "sessionId") orelse return, line);
            },
            .request => |req| {
                const method = std.meta.stringToEnum(Method, req.method);
                if (method == .initialize) return self.initialize(req.id, req.params);
                if (!self.initialized) return self.fail(req.id, .invalid_request, "The connection is not initialized. Send initialize first.", null);
                switch (method orelse {
                    const text = try std.fmt.allocPrint(arena, "pz has no method {s}.", .{req.method});
                    return self.fail(req.id, .method_not_found, text, null);
                }) {
                    .initialize => unreachable,
                    .@"session/new" => try self.newSession(arena, req.id, req.params, line),
                    .@"session/prompt" => try self.prompt(req.id, req.params, line),
                    .@"session/set_mode" => try self.setMode(req.id, req.params, line),
                    .@"session/cancel" => try self.fail(req.id, .invalid_request, "session/cancel is a notification. It has no id.", null),
                }
            },
        }
    }

    fn initialize(self: *Server, id: []const u8, params: ?Value) !void {
        if (self.initialized) return self.fail(id, .invalid_request, "The connection is initialized already.", null);
        const asked = if (params) |value| if (value == .object) value.object.get("protocolVersion") else null else null;
        if (asked == null or asked.? != .integer or asked.?.integer < 0 or asked.?.integer > std.math.maxInt(u16)) {
            return self.fail(id, .invalid_params, "protocolVersion must be an integer from 0 to 65535.", null);
        }
        self.initialized = true;
        self.notices = notices: {
            const caps = params.?.object.get("clientCapabilities") orelse break :notices false;
            if (caps != .object) break :notices false;
            const session = caps.object.get("session") orelse break :notices false;
            if (session != .object) break :notices false;
            break :notices (session.object.get("notices") orelse break :notices false) == .object;
        };
        // pz has one version. A client that asks for another gets this one and decides whether
        // it stays.
        try self.result(id, .{
            .protocolVersion = wire.protocol_version,
            .agentCapabilities = .{
                .loadSession = false,
                .promptCapabilities = .{ .image = self.launch.images, .audio = false, .embeddedContext = false },
                .mcpCapabilities = .{ .http = false, .sse = false },
            },
            .agentInfo = .{ .name = "pz", .title = "pz", .version = version },
            .authMethods = [_]struct {}{},
        });
    }

    fn newSession(self: *Server, arena: std.mem.Allocator, id: []const u8, params: ?Value, line: []const u8) !void {
        const request = switch (try parseNewSession(arena, params)) {
            .refused => |why| return self.fail(id, .invalid_params, why, null),
            .ok => |request| request,
        };
        const session = self.startSession(arena, id, request) catch |err| {
            if (err == error.OutOfMemory) return err;
            return self.fail(id, .internal_error, try report.rpc(arena, "start the session", err), null);
        };
        self.send(session, line);
    }

    fn startSession(self: *Server, arena: std.mem.Allocator, id: []const u8, request: NewSession) !*Session {
        const io = iog.get();
        const argv = try std.mem.concat(arena, []const u8, &.{ &.{ self.launch.exe, "--acp-session" }, self.launch.args });
        try self.sessions.ensureUnusedCapacity(self.alloc, 1);
        const session = try self.alloc.create(Session);
        errdefer self.alloc.destroy(session);
        const pending = try self.alloc.dupe(u8, id);
        errdefer self.alloc.free(pending);
        const servers: ?[]u8 = if (request.servers.len == 0) null else try std.mem.join(self.alloc, ", ", request.servers);
        errdefer if (servers) |text| self.alloc.free(text);
        session.* = .{
            .server = self,
            .pending = pending,
            .servers = servers,
            .child = try std.process.spawn(io, .{
                .argv = argv,
                .cwd = .{ .path = request.cwd },
                .stdin = .pipe,
                .stdout = .pipe,
                .stderr = .inherit,
            }),
        };
        session.stdin = session.child.stdin;
        session.child.stdin = null;
        errdefer session.closeStdin();
        errdefer session.child.kill(io);
        session.thread = try std.Thread.spawn(.{}, Session.relay, .{session});
        self.sessions.appendAssumeCapacity(session);
        return session;
    }

    fn prompt(self: *Server, id: []const u8, params: ?Value, line: []const u8) !void {
        const sid = textField(params, "sessionId") orelse return self.fail(id, .invalid_params, "sessionId must be a string.", null);
        const session = self.find(sid) orelse return self.fail(id, .resource_not_found, "There is no such session.", sid);
        const owned = try self.alloc.dupe(u8, id);
        const io = iog.get();
        self.mu.lockUncancelable(io);
        const over = session.over;
        const busy = session.pending != null;
        if (!over and !busy) {
            session.pending = owned;
            session.cancelled = false;
        }
        self.mu.unlock(io);
        if (over or busy) self.alloc.free(owned);
        if (over) return self.fail(id, .resource_not_found, "The session has ended.", sid);
        if (busy) return self.fail(id, .invalid_request, "A prompt is running in this session. Wait for its answer or cancel it.", null);
        self.send(session, line);
    }

    /// The session's process knows the modes and their limit. It can do so while a prompt runs.
    fn setMode(self: *Server, id: []const u8, params: ?Value, line: []const u8) !void {
        const sid = textField(params, "sessionId") orelse return self.fail(id, .invalid_params, "sessionId must be a string.", null);
        if (textField(params, "modeId") == null) return self.fail(id, .invalid_params, "modeId must be a string.", null);
        const session = self.find(sid) orelse return self.fail(id, .resource_not_found, "There is no such session.", sid);
        const owned = try self.alloc.dupe(u8, id);
        const io = iog.get();
        self.mu.lockUncancelable(io);
        const added = if (session.over) false else if (session.modes.append(self.alloc, owned)) |_| true else |err| {
            self.mu.unlock(io);
            self.alloc.free(owned);
            return err;
        };
        self.mu.unlock(io);
        if (added) return self.send(session, line);
        self.alloc.free(owned);
        return self.fail(id, .resource_not_found, "The session has ended.", sid);
    }

    /// The session that asked the client, by the id of its request.
    fn asking(self: *Server, id: ?Value) ?*Session {
        const name = id orelse return null;
        if (name != .string) return null;
        const session = self.find(name.string[0 .. std.mem.lastIndexOfScalar(u8, name.string, permission.id_mark) orelse return null]) orelse return null;
        const io = iog.get();
        self.mu.lockUncancelable(io);
        defer self.mu.unlock(io);
        return if (session.over) null else session;
    }

    /// Nothing to do for a session that is idle or unknown: the turn the client meant is over.
    fn cancel(self: *Server, sid: []const u8, line: []const u8) !void {
        const session = self.find(sid) orelse return;
        const io = iog.get();
        self.mu.lockUncancelable(io);
        const running = session.pending != null and !session.over;
        if (running) session.cancelled = true;
        self.mu.unlock(io);
        if (running) self.send(session, line);
    }

    fn find(self: *Server, sid: []const u8) ?*Session {
        const io = iog.get();
        self.mu.lockUncancelable(io);
        defer self.mu.unlock(io);
        for (self.sessions.items) |session| {
            if (session.sid) |known| if (std.mem.eql(u8, known, sid)) return session;
        }
        return null;
    }

    /// The client's own line. A session that cannot be written to is ending, and `relay` answers
    /// its request when its output ends.
    fn send(_: *Server, session: *Session, line: []const u8) void {
        const stdin = session.stdin.?;
        iog.fileWriteAll(stdin, line) catch |err| return std.log.warn("acp: a session does not read: {s}", .{@errorName(err)});
        iog.fileWriteAll(stdin, "\n") catch |err| std.log.warn("acp: a session does not read: {s}", .{@errorName(err)});
    }

    // ---- the end -----------------------------------------------------------

    /// Releases the sessions whose process has ended.
    fn reap(self: *Server) void {
        const io = iog.get();
        var i: usize = 0;
        while (i < self.sessions.items.len) {
            const session = self.sessions.items[i];
            self.mu.lockUncancelable(io);
            const over = session.over;
            self.mu.unlock(io);
            if (!over) {
                i += 1;
                continue;
            }
            session.thread.join();
            _ = self.sessions.orderedRemove(i);
            session.deinit();
        }
    }

    /// The end of a session's stdin stops its turn and its tools. One that does not leave in time
    /// is killed.
    fn stop(self: *Server) void {
        const io = iog.get();
        for (self.sessions.items) |session| session.closeStdin();
        if (!self.waitOver(self.launch.stop_ms)) {
            self.mu.lockUncancelable(io);
            for (self.sessions.items) |session| if (!session.over) {
                std.log.warn("acp: a session did not stop in {d} ms and was killed", .{self.launch.stop_ms});
                killNow(&session.child);
            };
            self.mu.unlock(io);
            // Something a session started can still hold its output open. Its thread reads on and
            // uses this server, so there is no way back from here, only out.
            if (!self.waitOver(2_000)) std.process.exit(1);
        }
        self.reap();
        self.sessions.deinit(self.alloc);
    }

    fn waitOver(self: *Server, ms: i64) bool {
        const io = iog.get();
        const deadline = (std.Io.Timeout{ .duration = .{ .raw = .fromMilliseconds(ms), .clock = .awake } }).toDeadline(io);
        self.mu.lockUncancelable(io);
        defer self.mu.unlock(io);
        while (true) {
            for (self.sessions.items) |session| {
                if (!session.over) break;
            } else return true;
            self.cv.waitTimeout(io, &self.mu, deadline) catch return false;
        }
    }
};

/// The reader of the process's output is another thread, which also waits for its end.
fn killNow(child: *std.process.Child) void {
    const id = child.id orelse return;
    if (@import("builtin").os.tag == .windows) {
        _ = std.os.windows.ntdll.NtTerminateProcess(id, @fromBackingInt(@intCast(1)));
    } else std.posix.kill(id, .KILL) catch |err| std.log.err("acp: could not kill a session: {s}", .{@errorName(err)});
}

/// Serves the client until it closes its end or stops reading.
pub fn serve(alloc: std.mem.Allocator, in: *std.Io.Reader, out: *std.Io.Writer, launch: Launch) !void {
    var server: Server = .{
        .alloc = alloc,
        .launch = launch,
        // The 8 MiB line of the Pi protocol: a prompt may hold pictures.
        .input = .{ .alloc = alloc, .in = in, .pi = true },
        .out = out,
    };
    try server.input.start();
    defer server.input.deinit();
    const ended = server.loop();
    server.stop();
    ended catch |err| switch (err) {
        // The client closed its end of stdout first. That is a way to leave too.
        error.WriteFailed => {},
        else => return err,
    };
}

// ---------------------------------------------------------------------------
// one session, in a process of its own
// ---------------------------------------------------------------------------

/// Tells the agent process why this session cannot start, for the answer to `session/new`.
pub fn sayFailed(alloc: std.mem.Allocator, message: []const u8) error{OutOfMemory}!void {
    const line = try std.fmt.allocPrint(alloc, "{s}{f}}}\n", .{ failed_prefix, std.json.fmt(std.mem.trim(u8, message, " \r\n"), .{}) });
    defer alloc.free(line);
    iog.stdoutWrite(line) catch |err| std.log.warn("acp: could not report it to the agent process: {s}", .{@errorName(err)});
}

/// What a prompt's text becomes before the model gets it.
pub const Prepared = union(enum) {
    /// The text of the prompt template or skill the client's text names.
    expanded: []u8,
    as_is,
    refused: []const u8,
};

pub const Run = struct {
    state: *TurnState,
    events: *wire.Writer,
    sid: []const u8,
    model: []const u8,
    provider: []const u8,
    provider_opts: core.providers.Opts,
    system_prompt: ?[]const u8,
    images: bool,
    image_auto_resize: bool,
    max_turns: u16,
    asker: *permission.Asker,
    /// The most `session/set_mode` may give, and why.
    most: core.permission.Mode,
    most_why: []const u8,
    context: *const anyopaque,
    prepare: *const fn (*const anyopaque, std.mem.Allocator, []const u8) anyerror!Prepared,
};

const Prompt = struct {
    text: []const u8,
    images: std.ArrayListUnmanaged(Value) = .empty,
};

/// The content blocks of a prompt as one text and its pictures, or the reason they are refused.
fn parsePrompt(arena: std.mem.Allocator, params: ?Value, images: bool) error{OutOfMemory}!union(enum) { ok: Prompt, refused: []const u8 } {
    const value = params orelse return .{ .refused = "session/prompt needs params." };
    const list = if (value == .object) value.object.get("prompt") else null;
    if (list == null or list.? != .array) return .{ .refused = "prompt must be an array of content blocks." };
    var out: Prompt = .{ .text = "" };
    var text: std.ArrayListUnmanaged(u8) = .empty;
    var after_text = false;
    for (list.?.array.items) |block| {
        const name = textField(block, "type") orelse return .{ .refused = "A content block needs a type." };
        const Block = enum { text, resource_link, image, audio, resource };
        const kind = std.meta.stringToEnum(Block, name) orelse return .{ .refused = "pz does not know a content block of this prompt." };
        switch (kind) {
            .text => {
                const part = textField(block, "text") orelse return .{ .refused = "A text block needs a text." };
                // A client splits its text around a link, and then the spaces are its own. Two
                // texts in a row are two pieces.
                if (after_text and text.items.len != 0 and text.items[text.items.len - 1] != '\n') try text.append(arena, '\n');
                try text.appendSlice(arena, part);
            },
            .resource_link => {
                const label = textField(block, "name") orelse return .{ .refused = "A resource link needs a name." };
                const uri = textField(block, "uri") orelse return .{ .refused = "A resource link needs a uri." };
                try text.print(arena, "[{s}]({s})", .{ label, try linkTarget(arena, uri) });
            },
            .image => {
                if (!images) return .{ .refused = "Pictures need a Pi profile." };
                try out.images.append(arena, block);
            },
            .audio, .resource => return .{ .refused = "pz did not offer audio or embedded resources. Send a resource link." },
        }
        after_text = kind == .text;
    }
    if (std.mem.trim(u8, text.items, " \t\r\n").len == 0 and out.images.items.len == 0) return .{ .refused = "The prompt is empty." };
    out.text = text.items;
    return .{ .ok = out };
}

/// A `file://` link as the path the file tools take. Any other link stays what it is.
fn linkTarget(arena: std.mem.Allocator, uri: []const u8) error{OutOfMemory}![]const u8 {
    const prefix = "file://";
    if (!std.ascii.startsWithIgnoreCase(uri, prefix)) return uri;
    const rest = uri[prefix.len..];
    const slash = std.mem.indexOfScalar(u8, rest, '/') orelse return uri;
    const host = rest[0..slash];
    if (host.len != 0 and !std.ascii.eqlIgnoreCase(host, "localhost")) return uri;
    // A part like `#L10:20` is where in the file, which the model reads as well.
    const path = std.Uri.percentDecodeInPlace(try arena.dupe(u8, rest[slash..]));
    if (!std.unicode.utf8ValidateSlice(path)) return uri;
    // `/C:/x` is `C:/x`.
    if (path.len > 2 and path[2] == ':' and std.ascii.isAlphabetic(path[1])) return path[1..];
    return path;
}

/// One session from its `session/new` line to the end of stdin.
pub fn runSession(alloc: std.mem.Allocator, run: Run) !void {
    const ts = run.state;
    ts.input.report_end = true;
    const first = (try ts.input.next()).text orelse return;
    {
        defer alloc.free(first);
        var arena = std.heap.ArenaAllocator.init(alloc);
        defer arena.deinit();
        // The agent process has checked the line.
        const message = try parseMessage(arena.allocator(), std.mem.trim(u8, first, " \t\r\n"));
        if (message != .request) return error.AcpSessionStart;
        try run.events.wire.result(message.request.id, .{ .sessionId = run.sid, .modes = .{
            .currentModeId = core.permission.name(core.permission.current()),
            .availableModes = modes,
        } });
    }

    var id: ?[]u8 = null;
    defer if (id) |text| alloc.free(text);
    while (true) {
        const line = if (ts.turn.active())
            (ts.input.nextDuringTurn(&ts.turn.done) catch |err| lost: {
                std.log.err("acp: could not read stdin: {s}", .{@errorName(err)});
                break :lost RpcInput.Line{ .text = null, .while_running = true };
            }) orelse {
                try answer(alloc, run, id.?);
                alloc.free(id.?);
                id = null;
                continue;
            }
        else
            try ts.input.next();
        if (line.notified) continue;
        const raw = line.text orelse {
            // The client is gone. Its turn ends with the tools it runs, and not when it is done.
            if (ts.turn.active()) {
                ts.turn.requestStop();
                answer(alloc, run, id.?) catch |err| switch (err) {
                    // The agent process is gone as well.
                    error.WriteFailed => {},
                    else => return err,
                };
            }
            return;
        };
        defer alloc.free(raw);
        var arena = std.heap.ArenaAllocator.init(alloc);
        defer arena.deinit();
        switch (try parseMessage(arena.allocator(), std.mem.trim(u8, raw, " \t\r\n"))) {
            // The agent process sends one only while a prompt runs. One that finds no turn came
            // just after its end.
            .notification => |note| if (std.meta.stringToEnum(Method, note.method) == .@"session/cancel") ts.turn.requestStop(),
            .request => |req| {
                const method = std.meta.stringToEnum(Method, req.method);
                if (method == .@"session/set_mode") {
                    const refused = try setMode(arena.allocator(), textField(req.params, "modeId") orelse return error.AcpUnexpectedRequest, run.most, run.most_why);
                    try run.events.aside(try std.fmt.allocPrint(arena.allocator(), "{s}{f}}}\n", .{ mode_prefix, std.json.fmt(refused, .{}) }));
                    continue;
                }
                if (ts.turn.active() or method != .@"session/prompt") return error.AcpUnexpectedRequest;
                if (try startPrompt(alloc, arena.allocator(), run, req.id, req.params)) id = try alloc.dupe(u8, req.id);
            },
            .response => |said| switch (run.asker.answer(said.id, said.result)) {
                .taken => {},
                .unknown => std.log.info("acp: an answer came for which no question waits", .{}),
                .cancelled => ts.turn.requestStop(),
            },
            .invalid => return error.AcpUnexpectedRequest,
        }
    }
}

const ModeEntry = struct { id: []const u8, name: []const u8, description: []const u8 };

/// The ids are the names `--permission-mode` takes (`docs/permission-modes.md`).
const modes = [_]ModeEntry{
    .{ .id = core.permission.name(.ask), .name = "Ask", .description = "Asks before every call that is not a known read." },
    .{ .id = core.permission.name(.accept_edits), .name = "Accept edits", .description = "Edits files in the session's folder without asking. Asks before commands and everything else." },
    .{ .id = core.permission.name(.full), .name = "Full", .description = "Runs what pz's own policy and settings allow." },
};

/// The mode counts from the next call on, as the loop reads it before each one. What comes back is
/// why it stays what it is.
fn setMode(arena: std.mem.Allocator, wanted: []const u8, most: core.permission.Mode, why: []const u8) !?[]const u8 {
    const mode = core.permission.parse(wanted) orelse return "There is no such mode. The modes are " ++ core.permission.valid_names ++ ".";
    if (core.permission.rank(mode) > core.permission.rank(most)) {
        return try std.fmt.allocPrint(arena, "The mode of this session does not go above \"{s}\": {s}.", .{ core.permission.name(most), why });
    }
    core.permission.setCurrent(mode);
    return null;
}

/// Starts the turn, or answers why there is none.
fn startPrompt(alloc: std.mem.Allocator, arena: std.mem.Allocator, run: Run, id: []const u8, params: ?Value) !bool {
    const out = run.events.wire;
    const prompt = switch (try parsePrompt(arena, params, run.images)) {
        .ok => |prompt| prompt,
        .refused => |why| {
            try out.fail(id, .invalid_params, why, null);
            return false;
        },
    };
    const text = switch (try run.prepare(run.context, arena, prompt.text)) {
        .as_is => prompt.text,
        .expanded => |expanded| expanded,
        .refused => |why| {
            try out.fail(id, .invalid_params, why, null);
            return false;
        },
    };
    var content = rpc_images.prepare(alloc, .{ .array = .fromOwnedSlice(arena, prompt.images.items) }, text, run.image_auto_resize) catch |err| {
        if (err == error.OutOfMemory) return err;
        try out.fail(id, .invalid_params, if (err == error.ImagePayloadTooLarge)
            "A picture is larger than the provider takes."
        else
            "A picture needs a mimeType (png, jpeg, gif or webp) and its data as base64.", null);
        return false;
    };
    defer if (content) |*parts| parts.deinit(alloc);
    const groups = [_]rpc_images.Images{if (content) |parts| parts.images else &.{}};
    run.events.begin();
    run.state.turn.start(.{
        .sid = run.sid,
        .prompt = if (content) |parts| parts.text else text,
        .image_groups = if (content != null) &groups else &.{},
        .model = run.model,
        .provider_label = run.provider,
        .provider_opts = run.provider_opts,
        .system_prompt = run.system_prompt,
    }) catch |err| {
        if (err == error.OutOfMemory) return err;
        try out.fail(id, .internal_error, try report.rpc(arena, "start the prompt", err), null);
        return false;
    };
    return true;
}

/// Waits for the turn and answers its `session/prompt`, after the last update of the turn.
fn answer(alloc: std.mem.Allocator, run: Run, id: []const u8) !void {
    const turn = &run.state.turn;
    const failure: ?anyerror = if (turn.join()) |_| null else |err| err;
    try run.events.end();
    const out = run.events.wire;
    if (turn.stop.load(.acquire)) return out.result(id, .{ .stopReason = @tagName(wire.StopReason.cancelled) });
    if (failure == null and run.events.last_stop != .err) {
        return out.result(id, .{ .stopReason = @tagName(stopReason(run.events, run.max_turns)) });
    }
    // The model's server said what is wrong, or pz did.
    if (run.events.last_error) |text| return out.fail(id, .internal_error, text, null);
    const text = try report.rpc(alloc, "run the prompt", failure orelse error.ProviderStopped);
    defer alloc.free(text);
    try out.fail(id, .internal_error, text, null);
}

fn stopReason(events: *const wire.Writer, max_turns: u16) wire.StopReason {
    return switch (events.last_stop orelse return .end_turn) {
        .done, .err => .end_turn,
        .max_out => .max_tokens,
        .canceled => .cancelled,
        // The loop goes on after a tool call, except at the limit of `--max-turns`.
        .tool => if (max_turns != 0 and events.requests >= max_turns) .max_turn_requests else .end_turn,
    };
}

// ---------------------------------------------------------------------------
// tests (the whole agent over real pipes: `test/acp_run.zig`)
// ---------------------------------------------------------------------------

const testing = std.testing;
const schema = @import("../test/acp_schema.zig");

/// Runs the agent over `input` with a program for the sessions that does not exist.
fn talk(alloc: std.mem.Allocator, input: []const u8) ![]u8 {
    var in: std.Io.Reader = .fixed(input);
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    try serve(alloc, &in, &out.writer, .{ .exe = "/no/such/program", .args = &.{}, .images = true });
    try schema.expectLines(alloc, out.written());
    return out.toOwnedSlice();
}

const hello = "{\"jsonrpc\":\"2.0\",\"id\":0,\"method\":\"initialize\",\"params\":{\"protocolVersion\":1}}\n";

fn expectAfterHello(comptime input: []const u8, comptime want: []const u8) !void {
    const got = try talk(testing.allocator, hello ++ input ++ "\n");
    defer testing.allocator.free(got);
    const first = std.mem.indexOfScalar(u8, got, '\n').? + 1;
    try testing.expectEqualStrings(want ++ if (want.len == 0) "" else "\n", got[first..]);
}

test "PZZ-28 initialize answers version 1 to every version and offers only what works" {
    inline for (.{ "0", "1", "2", "65535" }) |asked| {
        const got = try talk(testing.allocator, "{\"jsonrpc\":\"2.0\",\"id\":\"a\",\"method\":\"initialize\",\"params\":{\"protocolVersion\":" ++ asked ++ ",\"clientCapabilities\":{\"fs\":{\"readTextFile\":true},\"terminal\":true},\"clientInfo\":{\"name\":\"t\",\"version\":\"1\"}}}\r\n");
        defer testing.allocator.free(got);
        try testing.expectEqualStrings("{\"jsonrpc\":\"2.0\",\"id\":\"a\",\"result\":{\"protocolVersion\":1,\"agentCapabilities\":{\"loadSession\":false," ++
            "\"promptCapabilities\":{\"image\":true,\"audio\":false,\"embeddedContext\":false},\"mcpCapabilities\":{\"http\":false,\"sse\":false}}," ++
            "\"agentInfo\":{\"name\":\"pz\",\"title\":\"pz\",\"version\":\"" ++ version ++ "\"},\"authMethods\":[]}}\n", got);
    }
}

test "PZZ-28 a request before initialize, and a second initialize, are invalid requests" {
    const got = try talk(testing.allocator,
        \\{"jsonrpc":"2.0","id":1,"method":"session/new","params":{"cwd":"/","mcpServers":[]}}
        \\{"jsonrpc":"2.0","id":2,"method":"no/such"}
        \\{"jsonrpc":"2.0","method":"session/cancel","params":{"sessionId":"x"}}
        \\{"jsonrpc":"2.0","id":3,"method":"initialize","params":{"protocolVersion":"1"}}
        \\{"jsonrpc":"2.0","id":4,"method":"session/new","params":{}}
        \\
    );
    defer testing.allocator.free(got);
    try testing.expectEqualStrings(
        \\{"jsonrpc":"2.0","id":1,"error":{"code":-32600,"message":"The connection is not initialized. Send initialize first."}}
        \\{"jsonrpc":"2.0","id":2,"error":{"code":-32600,"message":"The connection is not initialized. Send initialize first."}}
        \\{"jsonrpc":"2.0","id":3,"error":{"code":-32602,"message":"protocolVersion must be an integer from 0 to 65535."}}
        \\{"jsonrpc":"2.0","id":4,"error":{"code":-32600,"message":"The connection is not initialized. Send initialize first."}}
        \\
    , got);
    try expectAfterHello(
        \\{"jsonrpc":"2.0","id":5,"method":"initialize","params":{"protocolVersion":1}}
    ,
        \\{"jsonrpc":"2.0","id":5,"error":{"code":-32600,"message":"The connection is initialized already."}}
    );
}

test "PZZ-28 each malformed message gets the protocol's code and the id it came with" {
    try expectAfterHello("{nope", "{\"jsonrpc\":\"2.0\",\"id\":null,\"error\":{\"code\":-32700,\"message\":\"The message is not valid JSON.\"}}");
    try expectAfterHello("\"\xff\"", "{\"jsonrpc\":\"2.0\",\"id\":null,\"error\":{\"code\":-32700,\"message\":\"The message is not UTF-8.\"}}");
    try expectAfterHello("[]", "{\"jsonrpc\":\"2.0\",\"id\":null,\"error\":{\"code\":-32600,\"message\":\"A message is one JSON object.\"}}");
    try expectAfterHello("{\"jsonrpc\":\"2.0\",\"id\":1.5,\"method\":\"x\"}", "{\"jsonrpc\":\"2.0\",\"id\":null,\"error\":{\"code\":-32600,\"message\":\"An id is a string, an integer or null.\"}}");
    try expectAfterHello("{\"id\":7,\"method\":\"x\"}", "{\"jsonrpc\":\"2.0\",\"id\":7,\"error\":{\"code\":-32600,\"message\":\"jsonrpc must be \\\"2.0\\\".\"}}");
    try expectAfterHello("{\"jsonrpc\":\"2.0\",\"id\":\"a\\\"b\"}", "{\"jsonrpc\":\"2.0\",\"id\":\"a\\\"b\",\"error\":{\"code\":-32600,\"message\":\"The message has no method.\"}}");
    try expectAfterHello("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"session/load\",\"params\":{}}", "{\"jsonrpc\":\"2.0\",\"id\":1,\"error\":{\"code\":-32601,\"message\":\"pz has no method session/load.\"}}");
    try expectAfterHello("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"session/cancel\",\"params\":{\"sessionId\":\"x\"}}", "{\"jsonrpc\":\"2.0\",\"id\":1,\"error\":{\"code\":-32600,\"message\":\"session/cancel is a notification. It has no id.\"}}");
}

test "PZZ-28 notifications, answers and empty lines are never answered" {
    try expectAfterHello("{\"jsonrpc\":\"2.0\",\"method\":\"$/cancel_request\",\"params\":{\"requestId\":1}}", "");
    try expectAfterHello("{\"jsonrpc\":\"2.0\",\"method\":\"session/prompt\",\"params\":[]}", "");
    try expectAfterHello("{\"jsonrpc\":\"2.0\",\"method\":\"session/cancel\",\"params\":{\"sessionId\":\"x\"}}", "");
    try expectAfterHello("{\"jsonrpc\":\"2.0\",\"method\":\"session/cancel\"}", "");
    try expectAfterHello("{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{}}", "");
    try expectAfterHello(" \r\n\n", "");
}

test "PZZ-28 session/new refuses a cwd or a server pz cannot use, and an unknown session has its own code" {
    const invalid = struct {
        fn expect(comptime params: []const u8, comptime why: []const u8) !void {
            try expectAfterHello("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"session/new\",\"params\":" ++ params ++ "}", "{\"jsonrpc\":\"2.0\",\"id\":1,\"error\":{\"code\":-32602,\"message\":\"" ++ why ++ "\"}}");
        }
    }.expect;
    try expectAfterHello("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"session/new\"}", "{\"jsonrpc\":\"2.0\",\"id\":1,\"error\":{\"code\":-32602,\"message\":\"session/new needs params.\"}}");
    try invalid("[]", "params must be an object.");
    try invalid("{\"mcpServers\":[]}", "cwd must be a string.");
    try invalid("{\"cwd\":\"src\",\"mcpServers\":[]}", "cwd must be an absolute path.");
    try invalid("{\"cwd\":\"/a\\u0000b\",\"mcpServers\":[]}", "cwd is not a path.");
    try invalid("{\"cwd\":\"/no/such/folder\",\"mcpServers\":[]}", "cwd is not a folder pz can open.");
    try invalid("{\"cwd\":\"/\"}", "mcpServers must be an array.");
    try invalid("{\"cwd\":\"/\",\"mcpServers\":[1]}", "An MCP server needs a name.");
    try invalid("{\"cwd\":\"/\",\"mcpServers\":[{\"type\":\"http\",\"name\":\"a\",\"url\":\"http://x\",\"headers\":[]}]}", "pz takes only stdio MCP servers.");
    try invalid("{\"cwd\":\"/\",\"mcpServers\":[],\"additionalDirectories\":[\"/tmp\"]}", "pz does not support additionalDirectories.");
    try invalid("{\"cwd\":\"/\",\"mcpServers\":[],\"systemPrompt\":{\"text\":\"x\"}}", "pz does not support systemPrompt.");
    try expectAfterHello("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"session/prompt\",\"params\":{\"sessionId\":\"gone\",\"prompt\":[]}}", "{\"jsonrpc\":\"2.0\",\"id\":1,\"error\":{\"code\":-32002,\"message\":\"There is no such session.\",\"data\":{\"sessionId\":\"gone\"}}}");
    try expectAfterHello("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"session/prompt\",\"params\":{\"prompt\":[]}}", "{\"jsonrpc\":\"2.0\",\"id\":1,\"error\":{\"code\":-32602,\"message\":\"sessionId must be a string.\"}}");
}

test "PZZ-28 a session that cannot be started is an internal error, and a line over the limit is refused alone" {
    const got = try talk(testing.allocator, hello ++ "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"session/new\",\"params\":{\"cwd\":\"/\",\"mcpServers\":[]}}\n");
    defer testing.allocator.free(got);
    try testing.expect(std.mem.indexOf(u8, got, "\"id\":1,\"error\":{\"code\":-32603,\"message\":\"start the session failed") != null);

    const long = try testing.allocator.alloc(u8, hello.len + 8 * 1024 * 1024 + 10);
    defer testing.allocator.free(long);
    @memset(long, ' ');
    @memcpy(long[0..hello.len], hello);
    long[long.len - 5] = '\n';
    @memcpy(long[long.len - 4 ..][0..2], "{}");
    const refused = try talk(testing.allocator, long);
    defer testing.allocator.free(refused);
    const first = std.mem.indexOfScalar(u8, refused, '\n').? + 1;
    try testing.expectEqualStrings("{\"jsonrpc\":\"2.0\",\"id\":null,\"error\":{\"code\":-32600,\"message\":\"" ++ line_too_long ++ "\"}}\n" ++
        "{\"jsonrpc\":\"2.0\",\"id\":null,\"error\":{\"code\":-32600,\"message\":\"jsonrpc must be \\\"2.0\\\".\"}}\n", refused[first..]);
}

/// Runs the agent with a shell script for the sessions. It gets the client's lines on stdin.
fn expectFromScript(body: []const u8, input: []const u8, want: []const u8) !void {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    {
        const file = try tmp.dir.createFile(iog.get(), "session", .{ .permissions = .fromMode(0o755) });
        defer file.close(iog.get());
        try iog.fileWriteAll(file, "#!/bin/sh\n");
        try iog.fileWriteAll(file, body);
    }
    const script = try iog.realpathAlloc(alloc, tmp.dir, "session");
    defer alloc.free(script);
    var in: std.Io.Reader = .fixed(input);
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try serve(alloc, &in, &out.writer, .{ .exe = script, .args = &.{}, .images = true, .stop_ms = 200 });
    try schema.expectLines(alloc, out.written());
    const first = std.mem.indexOfScalar(u8, out.written(), '\n').? + 1;
    try testing.expectEqualStrings(want, out.written()[first..]);
}

const script_new = hello ++ "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"session/new\",\"params\":{\"cwd\":\"/\",\"mcpServers\":[]}}\n";

test "PZZ-28 what a session's process prints beside the protocol never reaches the client" {
    try expectFromScript(
        \\read line
        \\echo 'a library says hello'
        \\echo '{"jsonrpc":"2.0","id":1,"result":{"sessionId":"s"}}'
        \\echo '{"level":"info"}'
        \\echo
        \\echo '{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"hi"}}}}'
        \\printf '{"jsonrpc":"2.0","method":"session/upd'
        \\
    , script_new,
        \\{"jsonrpc":"2.0","id":1,"result":{"sessionId":"s"}}
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"hi"}}}}
        \\
    );
}

test "PZZ-28 a session that dies or hangs still gets its request answered" {
    try expectFromScript("read line\nexit 3\n", script_new, "{\"jsonrpc\":\"2.0\",\"id\":1,\"error\":{\"code\":-32603,\"message\":\"The session's process ended. Its stderr says more.\"}}\n");
    try expectFromScript("read line\necho '{\"pz\":\"failed\",\"message\":\"no model\"}'\nexit 1\n", script_new, "{\"jsonrpc\":\"2.0\",\"id\":1,\"error\":{\"code\":-32603,\"message\":\"no model\"}}\n");
    // It neither answers nor leaves when its stdin ends, so it is killed.
    try expectFromScript("exec sleep 300\n", script_new, "{\"jsonrpc\":\"2.0\",\"id\":1,\"error\":{\"code\":-32603,\"message\":\"The session's process ended. Its stderr says more.\"}}\n");
}

test "PZZ-18 set_mode gives no more than the limit, and says why" {
    const before = core.permission.current();
    defer core.permission.setCurrent(before);
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    core.permission.setCurrent(.ask);
    try testing.expectEqualStrings("The mode of this session does not go above \"accept-edits\": a policy locks the command line.", (try setMode(arena, "full", .accept_edits, "a policy locks the command line")).?);
    try testing.expectEqualStrings("There is no such mode. The modes are ask, accept-edits, full.", (try setMode(arena, "accept edits", .full, "")).?);
    try testing.expectEqual(core.permission.Mode.ask, core.permission.current());
    try testing.expect(try setMode(arena, "accept-edits", .accept_edits, "") == null);
    try testing.expectEqual(core.permission.Mode.accept_edits, core.permission.current());
}

/// A client that says its lines at once and leaves after `wait_ns`.
const Leaving = struct {
    reader: std.Io.Reader = .{ .vtable = &.{ .stream = stream }, .buffer = &.{}, .seek = 0, .end = 0 },
    text: []const u8,
    wait_ns: u64,

    fn stream(reader: *std.Io.Reader, out: *std.Io.Writer, limit: std.Io.Limit) std.Io.Reader.StreamError!usize {
        const self: *Leaving = @fieldParentPtr("reader", reader);
        if (self.text.len == 0) {
            iog.sleepNs(self.wait_ns) catch {};
            return error.EndOfStream;
        }
        const n = try out.write(limit.slice(@constCast(self.text)));
        self.text = self.text[n..];
        return n;
    }
};

test "PZZ-18 a session that dies just as the client leaves does not take pz with it" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    // The client leaves a little later each time, so that some of them meet the end of the process.
    for (0..400) |round| {
        var client: Leaving = .{ .text = script_new, .wait_ns = round * 5 * std.time.ns_per_us };
        var out: std.Io.Writer.Allocating = .init(testing.allocator);
        defer out.deinit();
        try serve(testing.allocator, &client.reader, &out.writer, .{ .exe = "/bin/true", .args = &.{}, .images = true });
        try testing.expect(std.mem.endsWith(u8, out.written(), "{\"jsonrpc\":\"2.0\",\"id\":1,\"error\":{\"code\":-32603,\"message\":\"The session's process ended. Its stderr says more.\"}}\n"));
    }
}

fn expectPrompt(params: []const u8, images: bool, want: []const u8) !void {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const value = try std.json.parseFromSliceLeaky(Value, arena, params, .{});
    try testing.expectEqualStrings(want, switch (try parsePrompt(arena, value, images)) {
        .ok => |prompt| try std.fmt.allocPrint(arena, "{d} {s}", .{ prompt.images.items.len, prompt.text }),
        .refused => |why| why,
    });
}

test "PZZ-28 a prompt's blocks are one text with the links as paths" {
    try expectPrompt(
        \\{"prompt":[{"type":"text","text":"look at "},{"type":"resource_link","name":"a b.zig","uri":"file:///src/a%20b.zig"},{"type":"text","text":" and "},{"type":"resource_link","name":"docs","uri":"https://x.test/a%20b"}]}
    , false, "0 look at [a b.zig](/src/a b.zig) and [docs](https://x.test/a%20b)");
    try expectPrompt(
        \\{"prompt":[{"type":"text","text":"one"},{"type":"text","text":"two"},{"type":"image","mimeType":"image/png","data":"AA=="}]}
    , true, "1 one\ntwo");
    try expectPrompt("{\"prompt\":[{\"type\":\"image\",\"mimeType\":\"image/png\",\"data\":\"AA==\"}]}", false, "Pictures need a Pi profile.");
    try expectPrompt("{\"prompt\":[{\"type\":\"resource\",\"resource\":{\"uri\":\"file:///a\",\"text\":\"x\"}}]}", true, "pz did not offer audio or embedded resources. Send a resource link.");
    try expectPrompt("{\"prompt\":[{\"type\":\"text\",\"text\":\" \\n\"}]}", true, "The prompt is empty.");
    try expectPrompt("{\"prompt\":[]}", true, "The prompt is empty.");
    try expectPrompt("{\"prompt\":\"hi\"}", true, "prompt must be an array of content blocks.");
    try expectPrompt("{\"prompt\":[{\"type\":\"text\"}]}", true, "A text block needs a text.");
    try expectPrompt("{\"prompt\":[{\"type\":\"video\"}]}", true, "pz does not know a content block of this prompt.");
    inline for (.{
        .{ "file:///C:/a%23b.txt", "C:/a#b.txt" },
        .{ "file://localhost/etc/x", "/etc/x" },
        .{ "FILE:///x%", "/x%" },
        .{ "file://server/share/x", "file://server/share/x" },
        .{ "file:///%ff", "file:///%ff" },
        .{ "file:", "file:" },
    }) |case| {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        try testing.expectEqualStrings(case[1], try linkTarget(arena.allocator(), case[0]));
    }
}

test "PZZ-28 a prompt ends with the reason the last response of the model gives" {
    var events: wire.Writer = .{ .wire = undefined, .sid = "", .cwd = "" };
    const Case = struct { stop: ?core.providers.StopReason, requests: u32 = 1, want: wire.StopReason };
    for ([_]Case{
        .{ .stop = null, .want = .end_turn },
        .{ .stop = .done, .requests = 2, .want = .end_turn },
        .{ .stop = .max_out, .want = .max_tokens },
        .{ .stop = .canceled, .want = .cancelled },
        .{ .stop = .tool, .requests = 2, .want = .max_turn_requests },
        .{ .stop = .tool, .requests = 1, .want = .end_turn },
    }) |case| {
        events.last_stop = case.stop;
        events.requests = case.requests;
        try testing.expectEqual(case.want, stopReason(&events, 2));
    }
}
