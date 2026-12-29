//! pz as an Agent Client Protocol agent (PZZ-17, part 1).
//!
//! JSON-RPC 2.0 over stdio, protocol version 1: `initialize`, `session/new`,
//! `session/load`, `session/prompt`, the `session/update` notifications and
//! `session/cancel`. Permission requests, fs and terminal access are part 2, so
//! the agent advertises no capability for them and runs in the mode the
//! settings name.
//!
//! This file owns the framing, the error codes and the session table; the
//! runtime hooks a turn onto `Hooks.prompt`. `acp_event.zig` owns the update
//! payloads.
const std = @import("std");
const acp_event = @import("../modes/acp_event.zig");

/// The protocol version this agent speaks. `initialize` echoes it back.
pub const protocol_version: i32 = 1;

/// The protocol's error codes (ACP `ErrorCode` over JSON-RPC 2.0).
pub const ErrorCode = enum(i32) {
    parse_error = -32700,
    invalid_request = -32600,
    method_not_found = -32601,
    invalid_params = -32602,
    internal_error = -32603,
    /// A request that needs an authenticated agent, which pz never is here.
    auth_required = -32000,
    resource_not_found = -32002,

    pub fn code(self: ErrorCode) i32 {
        return @intFromEnum(self);
    }
};

pub const StopReason = enum {
    end_turn,
    max_tokens,
    max_turn_requests,
    refusal,
    cancelled,

    pub fn label(self: StopReason) []const u8 {
        return @tagName(self);
    }
};

/// What the runtime provides. Every field is optional so the protocol layer
/// stays testable on its own: with no `prompt` hook a turn ends at once.
pub const Hooks = struct {
    context: ?*anyopaque = null,
    /// Runs one prompt turn and returns how it stopped.
    prompt: ?*const fn (ctx: ?*anyopaque, session_id: []const u8, text: []const u8) anyerror!StopReason = null,
    /// Stops the session's running turn and its children.
    cancel: ?*const fn (ctx: ?*anyopaque, session_id: []const u8) anyerror!void = null,
    /// Opens the session `session/load` names. Returns the pz session id, or
    /// null when the session is unknown.
    load: ?*const fn (ctx: ?*anyopaque, session_id: []const u8) anyerror!?[]const u8 = null,
};

pub const Session = struct {
    id: []u8,
    /// The pz session the turns run in.
    pz_sid: []u8,
    cwd: []u8,
};

pub const Server = struct {
    alloc: std.mem.Allocator,
    /// The client must call `initialize` first; every other request before it
    /// is `-32600`.
    initialized: bool = false,
    next_id: u64 = 1,
    sessions: std.ArrayListUnmanaged(Session) = .empty,
    hooks: Hooks = .{},
    /// Set when a client `session/cancel` stopped the running turn.
    cancel_requested: bool = false,

    pub fn deinit(self: *Server) void {
        for (self.sessions.items) |s| {
            self.alloc.free(s.id);
            self.alloc.free(s.pz_sid);
            self.alloc.free(s.cwd);
        }
        self.sessions.deinit(self.alloc);
    }

    pub fn find(self: *Server, session_id: []const u8) ?*Session {
        for (self.sessions.items) |*s| {
            if (std.mem.eql(u8, s.id, session_id)) return s;
        }
        return null;
    }

    /// Reads one line of the client's stream and writes the replies it owes.
    /// Returns false at the end of input.
    pub fn handleLine(self: *Server, line: []const u8, out: *std.Io.Writer) !void {
        const trimmed = std.mem.trim(u8, line, " \t\r\n");
        if (trimmed.len == 0) return;
        const parsed = std.json.parseFromSlice(std.json.Value, self.alloc, trimmed, .{}) catch {
            return self.fail(out, null, .parse_error, "invalid JSON");
        };
        defer parsed.deinit();
        const root = switch (parsed.value) {
            .object => |o| o,
            else => return self.fail(out, null, .invalid_request, "a request must be an object"),
        };
        const method_v = root.get("method") orelse
            return self.fail(out, idOf(root), .invalid_request, "missing method");
        if (method_v != .string) return self.fail(out, idOf(root), .invalid_request, "method must be a string");
        const method = method_v.string;
        const id = idOf(root);
        const params: ?std.json.ObjectMap = if (root.get("params")) |p| switch (p) {
            .object => |o| o,
            .null => null,
            else => return self.fail(out, id, .invalid_params, "params must be an object"),
        } else null;

        if (!self.initialized and !std.mem.eql(u8, method, "initialize")) {
            // `session/cancel` is a notification: it never gets an error reply.
            if (id) |_| return self.fail(out, id, .invalid_request, "the client must call initialize first");
            return;
        }

        if (std.mem.eql(u8, method, "initialize")) {
            return self.initialize(out, id, params);
        } else if (std.mem.eql(u8, method, "session/new")) {
            return self.newSession(out, id, params);
        } else if (std.mem.eql(u8, method, "session/load")) {
            return self.loadSession(out, id, params);
        } else if (std.mem.eql(u8, method, "session/prompt")) {
            return self.prompt(out, id, params);
        } else if (std.mem.eql(u8, method, "session/cancel")) {
            return self.cancel(params);
        }
        return self.fail(out, id, .method_not_found, "unknown method");
    }

    fn idOf(root: std.json.ObjectMap) ?std.json.Value {
        const v = root.get("id") orelse return null;
        return switch (v) {
            .null => null,
            else => v,
        };
    }

    fn initialize(self: *Server, out: *std.Io.Writer, id: ?std.json.Value, params: ?std.json.ObjectMap) !void {
        _ = params;
        self.initialized = true;
        // No `fs` or `terminal` capability: part 1 offers neither, so the
        // agent never asks the client for one. `loadSession` is what
        // `session/load` needs.
        try self.result(out, id, "{\"protocolVersion\":1,\"agentCapabilities\":{\"loadSession\":true,\"promptCapabilities\":{\"image\":false,\"audio\":false,\"embeddedContext\":false}},\"authMethods\":[]}");
    }

    fn newSession(self: *Server, out: *std.Io.Writer, id: ?std.json.Value, params: ?std.json.ObjectMap) !void {
        const p = params orelse return self.fail(out, id, .invalid_params, "session/new needs params");
        const cwd = stringField(p, "cwd") orelse return self.fail(out, id, .invalid_params, "session/new needs a cwd");
        const pz_sid = try std.fmt.allocPrint(self.alloc, "acp-session-{d}", .{self.next_id});
        errdefer self.alloc.free(pz_sid);
        const sid = try std.fmt.allocPrint(self.alloc, "session-{d}", .{self.next_id});
        errdefer self.alloc.free(sid);
        const cwd_copy = try self.alloc.dupe(u8, cwd);
        errdefer self.alloc.free(cwd_copy);
        self.next_id += 1;
        try self.sessions.append(self.alloc, .{ .id = sid, .pz_sid = pz_sid, .cwd = cwd_copy });
        var buf: [512]u8 = undefined;
        var body = std.Io.Writer.fixed(&buf);
        try body.writeAll("{\"sessionId\":");
        try acp_event.writeJsonString(&body, sid);
        try body.writeByte('}');
        try self.result(out, id, body.buffered());
    }

    fn loadSession(self: *Server, out: *std.Io.Writer, id: ?std.json.Value, params: ?std.json.ObjectMap) !void {
        const p = params orelse return self.fail(out, id, .invalid_params, "session/load needs params");
        const sid = stringField(p, "sessionId") orelse return self.fail(out, id, .invalid_params, "session/load needs a sessionId");
        const cwd = stringField(p, "cwd") orelse return self.fail(out, id, .invalid_params, "session/load needs a cwd");
        if (self.find(sid) == null) {
            const loaded = if (self.hooks.load) |load| (load(self.hooks.context, sid) catch |err| switch (err) {
                error.OutOfMemory => return err,
                else => null,
            }) else null;
            const pz_sid = loaded orelse return self.fail(out, id, .resource_not_found, "unknown session");
            const cwd_copy = try self.alloc.dupe(u8, cwd);
            errdefer self.alloc.free(cwd_copy);
            const sid_copy = try self.alloc.dupe(u8, sid);
            try self.sessions.append(self.alloc, .{ .id = sid_copy, .pz_sid = pz_sid, .cwd = cwd_copy });
        }
        try self.result(out, id, "{}");
    }

    fn prompt(self: *Server, out: *std.Io.Writer, id: ?std.json.Value, params: ?std.json.ObjectMap) !void {
        const p = params orelse return self.fail(out, id, .invalid_params, "session/prompt needs params");
        const sid = stringField(p, "sessionId") orelse return self.fail(out, id, .invalid_params, "session/prompt needs a sessionId");
        const session = self.find(sid) orelse return self.fail(out, id, .resource_not_found, "unknown session");
        const blocks = p.get("prompt") orelse return self.fail(out, id, .invalid_params, "session/prompt needs a prompt");
        if (blocks != .array) return self.fail(out, id, .invalid_params, "prompt must be an array");
        var text = std.ArrayListUnmanaged(u8).empty;
        defer text.deinit(self.alloc);
        for (blocks.array.items) |block| {
            if (block != .object) return self.fail(out, id, .invalid_params, "a prompt block must be an object");
            const typ = stringField(block.object, "type") orelse return self.fail(out, id, .invalid_params, "a prompt block needs a type");
            if (!std.mem.eql(u8, typ, "text")) return self.fail(out, id, .invalid_params, "this agent takes text prompt blocks only");
            const chunk = stringField(block.object, "text") orelse return self.fail(out, id, .invalid_params, "a text block needs text");
            try text.appendSlice(self.alloc, chunk);
        }
        self.cancel_requested = false;
        const reason = if (self.hooks.prompt) |run|
            run(self.hooks.context, session.id, text.items) catch |err| switch (err) {
                error.OutOfMemory => return err,
                else => StopReason.end_turn,
            }
        else
            StopReason.end_turn;
        var buf: [128]u8 = undefined;
        const reply = try std.fmt.bufPrint(&buf, "{{\"stopReason\":\"{s}\"}}", .{reason.label()});
        try self.result(out, id, reply);
    }

    fn cancel(self: *Server, params: ?std.json.ObjectMap) !void {
        const p = params orelse return;
        const sid = stringField(p, "sessionId") orelse return;
        if (self.find(sid) == null) return;
        self.cancel_requested = true;
        if (self.hooks.cancel) |stop| stop(self.hooks.context, sid) catch {};
    }

    /// One `session/update` notification line (`acp_event.zig` shapes it).
    pub fn notify(self: *Server, out: *std.Io.Writer, session_id: []const u8, update: acp_event.Update) !void {
        _ = self;
        try out.writeAll("{\"jsonrpc\":\"2.0\",\"method\":\"session/update\",\"params\":{\"sessionId\":");
        try acp_event.writeJsonString(out, session_id);
        try out.writeAll(",\"update\":");
        try update.writeJson(out);
        try out.writeAll("}}\n");
    }

    fn result(self: *Server, out: *std.Io.Writer, id: ?std.json.Value, body: []const u8) !void {
        _ = self;
        try out.writeAll("{\"jsonrpc\":\"2.0\",\"id\":");
        try writeId(out, id);
        try out.writeAll(",\"result\":");
        try out.writeAll(body);
        try out.writeAll("}\n");
    }

    fn fail(self: *Server, out: *std.Io.Writer, id: ?std.json.Value, code: ErrorCode, message: []const u8) !void {
        _ = self;
        try out.writeAll("{\"jsonrpc\":\"2.0\",\"id\":");
        try writeId(out, id);
        try out.print(",\"error\":{{\"code\":{d},\"message\":", .{code.code()});
        try acp_event.writeJsonString(out, message);
        try out.writeAll("}}\n");
    }
};

fn writeId(out: *std.Io.Writer, id: ?std.json.Value) !void {
    const v = id orelse return out.writeAll("null");
    switch (v) {
        .string => |s| try acp_event.writeJsonString(out, s),
        .integer => |n| try out.print("{d}", .{n}),
        .number_string => |s| try out.writeAll(s),
        else => try out.writeAll("null"),
    }
}

fn stringField(o: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const v = o.get(key) orelse return null;
    return switch (v) {
        .string => |s| s,
        else => null,
    };
}

test "acp: initialize answers protocol version 1 with no fs or terminal capability" {
    const a = std.testing.allocator;
    var s: Server = .{ .alloc = a };
    defer s.deinit();
    var buf: [1024]u8 = undefined;
    var out = std.Io.Writer.fixed(&buf);
    try s.handleLine("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"protocolVersion\":1,\"clientCapabilities\":{}}}", &out);
    try std.testing.expectEqualStrings(
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"protocolVersion\":1,\"agentCapabilities\":{\"loadSession\":true,\"promptCapabilities\":{\"image\":false,\"audio\":false,\"embeddedContext\":false}},\"authMethods\":[]}}\n",
        out.buffered(),
    );
    try std.testing.expect(s.initialized);
}

test "acp: an unknown method, bad parameters and a call before initialize get the protocol's codes" {
    const a = std.testing.allocator;
    var s: Server = .{ .alloc = a };
    defer s.deinit();
    var buf: [1024]u8 = undefined;
    var out = std.Io.Writer.fixed(&buf);

    // Before initialize: -32600.
    try s.handleLine("{\"jsonrpc\":\"2.0\",\"id\":7,\"method\":\"session/new\",\"params\":{\"cwd\":\"/tmp\"}}", &out);
    try std.testing.expectEqualStrings(
        "{\"jsonrpc\":\"2.0\",\"id\":7,\"error\":{\"code\":-32600,\"message\":\"the client must call initialize first\"}}\n",
        out.buffered(),
    );

    var s2: Server = .{ .alloc = a, .initialized = true };
    defer s2.deinit();
    var buf2: [1024]u8 = undefined;
    var out2 = std.Io.Writer.fixed(&buf2);
    // Unknown method: -32601.
    try s2.handleLine("{\"jsonrpc\":\"2.0\",\"id\":8,\"method\":\"session/frobnicate\"}", &out2);
    try std.testing.expectEqualStrings(
        "{\"jsonrpc\":\"2.0\",\"id\":8,\"error\":{\"code\":-32601,\"message\":\"unknown method\"}}\n",
        out2.buffered(),
    );
    // Bad parameters: -32602.
    var buf3: [1024]u8 = undefined;
    var out3 = std.Io.Writer.fixed(&buf3);
    try s2.handleLine("{\"jsonrpc\":\"2.0\",\"id\":9,\"method\":\"session/new\",\"params\":{}}", &out3);
    try std.testing.expectEqualStrings(
        "{\"jsonrpc\":\"2.0\",\"id\":9,\"error\":{\"code\":-32602,\"message\":\"session/new needs a cwd\"}}\n",
        out3.buffered(),
    );
    // Bad JSON: -32700.
    var buf4: [1024]u8 = undefined;
    var out4 = std.Io.Writer.fixed(&buf4);
    try s2.handleLine("not json", &out4);
    try std.testing.expectEqualStrings(
        "{\"jsonrpc\":\"2.0\",\"id\":null,\"error\":{\"code\":-32700,\"message\":\"invalid JSON\"}}\n",
        out4.buffered(),
    );
}

const TestHooks = struct {
    cancel_calls: usize = 0,
    fn prompt(ctx: ?*anyopaque, _: []const u8, _: []const u8) anyerror!StopReason {
        const self: *TestHooks = @ptrCast(@alignCast(ctx.?));
        _ = self;
        return .end_turn;
    }
    fn cancel(ctx: ?*anyopaque, _: []const u8) anyerror!void {
        const self: *TestHooks = @ptrCast(@alignCast(ctx.?));
        self.cancel_calls += 1;
    }
    fn load(ctx: ?*anyopaque, sid: []const u8) anyerror!?[]const u8 {
        _ = ctx;
        if (!std.mem.eql(u8, sid, "session-known")) return null;
        return try std.testing.allocator.dupe(u8, "pz-known");
    }
};

test "acp: new, prompt, cancel and load answer the session table" {
    const a = std.testing.allocator;
    var hooks: TestHooks = .{};
    var s: Server = .{ .alloc = a, .initialized = true, .hooks = .{ .context = &hooks, .prompt = TestHooks.prompt, .cancel = TestHooks.cancel, .load = TestHooks.load } };
    defer s.deinit();

    var buf: [1024]u8 = undefined;
    var out = std.Io.Writer.fixed(&buf);
    try s.handleLine("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"session/new\",\"params\":{\"cwd\":\"/work\",\"mcpServers\":[]}}", &out);
    try std.testing.expectEqualStrings(
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"sessionId\":\"session-1\"}}\n",
        out.buffered(),
    );

    var buf2: [1024]u8 = undefined;
    var out2 = std.Io.Writer.fixed(&buf2);
    try s.handleLine("{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"session/prompt\",\"params\":{\"sessionId\":\"session-1\",\"prompt\":[{\"type\":\"text\",\"text\":\"ping\"}]}}", &out2);
    try std.testing.expectEqualStrings(
        "{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{\"stopReason\":\"end_turn\"}}\n",
        out2.buffered(),
    );

    var buf3: [1024]u8 = undefined;
    var out3 = std.Io.Writer.fixed(&buf3);
    try s.handleLine("{\"jsonrpc\":\"2.0\",\"method\":\"session/cancel\",\"params\":{\"sessionId\":\"session-1\"}}", &out3);
    try std.testing.expectEqualStrings("", out3.buffered());
    try std.testing.expectEqual(@as(usize, 1), hooks.cancel_calls);
    try std.testing.expect(s.cancel_requested);

    // An unknown session is -32002; a known one loads once.
    var buf4: [1024]u8 = undefined;
    var out4 = std.Io.Writer.fixed(&buf4);
    try s.handleLine("{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"session/load\",\"params\":{\"sessionId\":\"session-nope\",\"cwd\":\"/work\",\"mcpServers\":[]}}", &out4);
    try std.testing.expectEqualStrings(
        "{\"jsonrpc\":\"2.0\",\"id\":3,\"error\":{\"code\":-32002,\"message\":\"unknown session\"}}\n",
        out4.buffered(),
    );
    var buf5: [1024]u8 = undefined;
    var out5 = std.Io.Writer.fixed(&buf5);
    try s.handleLine("{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"session/load\",\"params\":{\"sessionId\":\"session-known\",\"cwd\":\"/work\",\"mcpServers\":[]}}", &out5);
    try std.testing.expectEqualStrings("{\"jsonrpc\":\"2.0\",\"id\":4,\"result\":{}}\n", out5.buffered());
}

test "acp: a session/update notification is one protocol line" {
    const a = std.testing.allocator;
    var s: Server = .{ .alloc = a };
    defer s.deinit();
    var buf: [1024]u8 = undefined;
    var out = std.Io.Writer.fixed(&buf);
    try s.notify(&out, "session-1", .{ .agent_message_chunk = "pong" });
    try std.testing.expectEqualStrings(
        "{\"jsonrpc\":\"2.0\",\"method\":\"session/update\",\"params\":{\"sessionId\":\"session-1\",\"update\":{\"sessionUpdate\":\"agent_message_chunk\",\"content\":{\"type\":\"text\",\"text\":\"pong\"}}}}\n",
        out.buffered(),
    );
}

test "acp: a non-text prompt block is -32602" {
    const a = std.testing.allocator;
    var s: Server = .{ .alloc = a, .initialized = true };
    defer s.deinit();
    var buf: [512]u8 = undefined;
    var out = std.Io.Writer.fixed(&buf);
    try s.handleLine("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"session/new\",\"params\":{\"cwd\":\"/work\",\"mcpServers\":[]}}", &out);
    var buf2: [512]u8 = undefined;
    var out2 = std.Io.Writer.fixed(&buf2);
    try s.handleLine("{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"session/prompt\",\"params\":{\"sessionId\":\"session-1\",\"prompt\":[{\"type\":\"image\",\"data\":\"AA==\",\"mimeType\":\"image/png\"}]}}", &out2);
    try std.testing.expectEqualStrings(
        "{\"jsonrpc\":\"2.0\",\"id\":2,\"error\":{\"code\":-32602,\"message\":\"this agent takes text prompt blocks only\"}}\n",
        out2.buffered(),
    );
}
