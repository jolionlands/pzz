//! What pz sends to an ACP client (Agent Client Protocol, protocol version 1; `docs/acp-mode.md`
//! names the schema it was written against).
//!
//! `Wire` writes the JSON-RPC envelopes. `Writer` asks the client before a call runs
//! (`session/request_permission`, for `app/acp_permission.zig`) and turns the loop's events (`core.loop.ModeEv`)
//! into `session/update` notifications: message and thought chunks, tool calls and their updates,
//! and the context and cost of the session. It also keeps what the answer to `session/prompt`
//! needs: how the last response stopped and what went wrong.
//!
//! One message is one line. Every string goes through the JSON writer, so no line break of a
//! model or a tool can end a message early, and bytes that are not UTF-8 become U+FFFD.
const std = @import("std");
const iog = @import("iog");
const core = @import("../core.zig");
const json_event = @import("json_event.zig");

/// The protocol version pz speaks. It is a major version: additions come as capabilities.
pub const protocol_version = 1;

/// The error codes of the protocol (`ErrorCode` in its schema) that pz uses.
pub const Code = enum(i32) {
    parse_error = -32700,
    invalid_request = -32600,
    method_not_found = -32601,
    invalid_params = -32602,
    internal_error = -32603,
    resource_not_found = -32002,
};

pub const StopReason = enum { end_turn, max_tokens, max_turn_requests, cancelled };

/// The start of the lines pz writes, which tell a reader in another process what a line is.
pub const response_prefix = "{\"jsonrpc\":\"2.0\",\"id\":";
/// A request or a notification: its method comes before its id.
pub const method_prefix = "{\"jsonrpc\":\"2.0\",\"method\":";
pub const update_prefix = method_prefix ++ "\"session/update\",";

/// The JSON-RPC messages of one output. `id` is always the JSON text of the request's own id.
pub const Wire = struct {
    alloc: std.mem.Allocator,
    out: *std.Io.Writer,

    pub fn result(self: Wire, id: []const u8, value: anytype) !void {
        var line: std.Io.Writer.Allocating = .init(self.alloc);
        defer line.deinit();
        try line.writer.print("{s}{s},\"result\":", .{ response_prefix, id });
        try std.json.Stringify.value(value, .{ .emit_null_optional_fields = false }, &line.writer);
        try line.writer.writeAll("}\n");
        try self.send(line.written());
    }

    /// `session_id` is copied to `data.sessionId`, as the protocol asks for an unknown session.
    pub fn fail(self: Wire, id: []const u8, code: Code, message: []const u8, session_id: ?[]const u8) !void {
        const text = try validText(self.alloc, message);
        defer text.deinit(self.alloc);
        var line: std.Io.Writer.Allocating = .init(self.alloc);
        defer line.deinit();
        try line.writer.print("{s}{s},\"error\":", .{ response_prefix, id });
        const Data = struct { sessionId: []const u8 };
        try std.json.Stringify.value(.{
            .code = @backingInt(code),
            .message = text.bytes,
            .data = if (session_id) |sid| @as(?Data, .{ .sessionId = sid }) else null,
        }, .{ .emit_null_optional_fields = false }, &line.writer);
        try line.writer.writeAll("}\n");
        try self.send(line.written());
    }

    pub fn update(self: Wire, sid: []const u8, value: anytype) !void {
        try self.notify("session/update", .{ .sessionId = sid, .update = value });
    }

    pub fn notify(self: Wire, comptime method: []const u8, params: anytype) !void {
        try self.call(null, method, params);
    }

    /// A request to the client. `id` is plain text.
    pub fn request(self: Wire, id: []const u8, comptime method: []const u8, params: anytype) !void {
        try self.call(id, method, params);
    }

    fn call(self: Wire, id: ?[]const u8, comptime method: []const u8, params: anytype) !void {
        var line: std.Io.Writer.Allocating = .init(self.alloc);
        defer line.deinit();
        try line.writer.writeAll(method_prefix ++ "\"" ++ method ++ "\",");
        if (id) |text| try line.writer.print("\"id\":{f},", .{std.json.fmt(text, .{})});
        try line.writer.writeAll("\"params\":");
        try std.json.Stringify.value(params, .{ .emit_null_optional_fields = false }, &line.writer);
        try line.writer.writeAll("}\n");
        try self.send(line.written());
    }

    fn send(self: Wire, line: []const u8) !void {
        try self.out.writeAll(line);
        try self.out.flush();
    }
};

/// A text as the JSON writer takes it. `std.json` writes a string that is not UTF-8 as an array
/// of numbers, which no client reads as text.
const Text = struct {
    bytes: []const u8,
    owned: bool,

    fn deinit(self: Text, alloc: std.mem.Allocator) void {
        if (self.owned) alloc.free(self.bytes);
    }
};

fn validText(alloc: std.mem.Allocator, text: []const u8) !Text {
    if (std.unicode.utf8ValidateSlice(text)) return .{ .bytes = text, .owned = false };
    return .{ .bytes = try std.fmt.allocPrint(alloc, "{f}", .{std.unicode.fmtUtf8(text)}), .owned = true };
}

/// The answers a question offers. The tags are the `optionId` of the protocol.
pub const Option = enum { @"allow-once", @"allow-session", reject };

/// A `session/request_permission`.
pub const Question = struct {
    id: []const u8 = "",
    /// The model's id of the call.
    call_id: []const u8,
    /// The title of a call that a script makes. The client has one of every other.
    title: []const u8,
    /// The question with the whole command or path.
    text: []const u8,
    /// The tool, its arguments and the file it changes, when the question is about the call
    /// itself.
    name: []const u8 = "",
    args: ?[]const u8 = null,
    path: ?[]const u8 = null,
    /// The label of `allow-session`. Null leaves it out.
    session_option: ?[]const u8 = null,
};

const TextBlock = struct { type: []const u8 = "text", text: []const u8 };
const ImageBlock = struct { type: []const u8 = "image", data: []const u8, mimeType: []const u8 };
const Location = struct { path: []const u8 };

/// One entry of `ToolCallContent`: a content block of a tool's result.
const ToolContent = struct {
    type: []const u8 = "content",
    content: union(enum) {
        text: TextBlock,
        image: ImageBlock,

        pub fn jsonStringify(self: @This(), jw: anytype) !void {
            switch (self) {
                inline else => |block| try jw.write(block),
            }
        }
    },
};

/// `ToolKind` of the protocol, for the tools pz has. A tool pz does not know is `other`.
const Kind = enum { read, edit, search, execute, fetch, think, other };

const kinds = std.StaticStringMap(Kind).initComptime(.{
    .{ "read", .read },
    .{ "ls", .read },
    .{ "skill", .read },
    .{ "write", .edit },
    .{ "edit", .edit },
    .{ "apply_patch", .edit },
    .{ "grep", .search },
    .{ "find", .search },
    .{ "tool_search", .search },
    .{ "web_search", .search },
    .{ "bash", .execute },
    .{ "powershell", .execute },
    .{ "codemode", .execute },
    .{ "web", .fetch },
    .{ "fetch_content", .fetch },
    .{ "todo_read", .think },
    .{ "todo_write", .think },
});

/// The longest title, in bytes. The whole input is in `rawInput`.
const max_title = 160;

/// A tool call the client was told about and that has not ended.
const Call = struct {
    /// The model's id of the call. Some models use one again in a later request.
    raw: []u8,
    /// The id the client knows, which is used once in a session.
    id: []u8,
    title: []u8,

    fn deinit(self: Call, alloc: std.mem.Allocator) void {
        alloc.free(self.title);
        alloc.free(self.raw);
        alloc.free(self.id);
    }
};

pub const Writer = struct {
    wire: Wire,
    /// Tools ask from threads of their own while the turn goes on. Held for one message or event.
    mu: std.Io.Mutex = .init,
    sid: []const u8,
    /// The session's working directory. The protocol wants every path absolute.
    cwd: []const u8,
    /// The model and its prices.
    info: json_event.Info = .{},
    /// The context window of the model in tokens, 0 when pz does not know it. Then no usage is
    /// sent: the protocol requires the size.
    window: u64 = 0,

    /// How often each call id of the model was used in the session.
    used_ids: std.StringHashMapUnmanaged(u32) = .empty,
    calls: std.ArrayListUnmanaged(Call) = .empty,
    /// Names the message a chunk belongs to. It changes with every response and when a response
    /// goes from thinking to text or back.
    message: u64 = 0,
    message_kind: ?Chunk = null,

    usage: ?core.providers.Usage = null,
    cost: f64 = 0,
    /// A request of the session had no known price, so its sum would be wrong.
    unpriced: bool = false,

    // ---- the running prompt ------------------------------------------------
    /// The last response of the model has begun and has not stopped.
    responding: bool = false,
    last_stop: ?core.providers.StopReason = null,
    last_error: ?[]u8 = null,
    requests: u32 = 0,

    const Chunk = enum { agent_message_chunk, agent_thought_chunk };

    pub fn deinit(self: *Writer) void {
        const alloc = self.wire.alloc;
        for (self.calls.items) |call| call.deinit(alloc);
        self.calls.deinit(alloc);
        var ids = self.used_ids.keyIterator();
        while (ids.next()) |id| alloc.free(id.*);
        self.used_ids.deinit(alloc);
        if (self.last_error) |text| alloc.free(text);
    }

    /// Before each `session/prompt`.
    pub fn begin(self: *Writer) void {
        self.forget();
        self.requests = 0;
        self.message_kind = null;
    }

    fn forget(self: *Writer) void {
        self.responding = false;
        self.last_stop = null;
        if (self.last_error) |text| self.wire.alloc.free(text);
        self.last_error = null;
    }

    /// After each `session/prompt`, before its answer: nothing may come after that one.
    pub fn end(self: *Writer) !void {
        self.mu.lockUncancelable(iog.get());
        defer self.mu.unlock(iog.get());
        try self.failOpenCalls();
        try self.reportUsage();
    }

    /// Sends the question. False when the client does not know the call, and then nothing is sent.
    pub fn ask(self: *Writer, question: Question) !bool {
        self.mu.lockUncancelable(iog.get());
        defer self.mu.unlock(iog.get());
        var arena_state = std.heap.ArenaAllocator.init(self.wire.alloc);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const index = self.asking(question.call_id) orelse return false;
        const call = self.calls.items[index];
        // A call that a script makes is asked about at the script's own call, which keeps its
        // kind and its input.
        const own = std.mem.eql(u8, call.raw, question.call_id);
        const input = if (own) question.args else null;
        const kind = kinds.get(question.name) orelse .other;
        const content = [_]ToolContent{.{ .content = .{ .text = .{ .text = (try validText(arena, question.text)).bytes } } }};
        const Choice = struct { optionId: Option, name: []const u8, kind: []const u8 };
        var options: std.ArrayListUnmanaged(Choice) = .empty;
        try options.append(arena, .{ .optionId = .@"allow-once", .name = "Allow once", .kind = "allow_once" });
        if (question.session_option) |label| try options.append(arena, .{ .optionId = .@"allow-session", .name = label, .kind = "allow_always" });
        try options.append(arena, .{ .optionId = .reject, .name = "Reject", .kind = "reject_once" });
        try self.wire.request(question.id, "session/request_permission", .{
            .sessionId = self.sid,
            .toolCall = .{
                .toolCallId = call.id,
                .title = if (own) call.title else try cutTitle(arena, (try validText(arena, question.title)).bytes),
                .kind = if (input != null) @as(?[]const u8, @tagName(kind)) else null,
                .status = "pending",
                .content = @as([]const ToolContent, &content),
                .locations = if (input != null) if (question.path) |path| try self.location(arena, kind, path) else null else null,
                .rawInput = if (input) |args| @as(?std.json.Value, try inputOf(arena, args)) else null,
            },
            .options = options.items,
        });
        return true;
    }

    /// The call may run now.
    pub fn resumed(self: *Writer, call_id: []const u8) !void {
        self.mu.lockUncancelable(iog.get());
        defer self.mu.unlock(iog.get());
        const index = self.asking(call_id) orelse return;
        const call = self.calls.items[index];
        try self.wire.update(self.sid, .{
            .sessionUpdate = "tool_call_update",
            .toolCallId = call.id,
            .title = if (std.mem.eql(u8, call.raw, call_id)) null else @as(?[]const u8, call.title),
            .status = "in_progress",
        });
    }

    /// Tells the client that a question needs no answer any more.
    pub fn withdraw(self: *Writer, id: []const u8) !void {
        self.mu.lockUncancelable(iog.get());
        defer self.mu.unlock(iog.get());
        try self.wire.notify("$/cancel_request", .{ .requestId = id });
    }

    /// A line of a session that is not for the client (`app/acp.zig`).
    pub fn aside(self: *Writer, line: []const u8) !void {
        self.mu.lockUncancelable(iog.get());
        defer self.mu.unlock(iog.get());
        try self.wire.send(line);
    }

    /// The open call a question belongs to: the one the model made, or the one whose script makes
    /// it.
    fn asking(self: *const Writer, call_id: []const u8) ?usize {
        var id = call_id;
        while (true) {
            if (self.find(id)) |index| return index;
            id = id[0 .. std.mem.lastIndexOf(u8, id, core.loop.nested_mark) orelse return null];
        }
    }

    pub fn push(self: *Writer, ev: core.loop.ModeEv) anyerror!void {
        self.mu.lockUncancelable(iog.get());
        defer self.mu.unlock(iog.get());
        switch (ev) {
            .provider => |p| switch (p) {
                .text => |text| try self.chunk(.agent_message_chunk, text),
                .thinking => |text| try self.chunk(.agent_thought_chunk, text),
                .tool_call => |call| try self.toolCall(call),
                .tool_result => |res| try self.toolResult(res),
                // The totals of a request can come in parts. Only the last ones count.
                .usage => |u| self.usage = u,
                .stop => |stop| {
                    self.response();
                    self.last_stop = core.providers.StopReason.merge(self.last_stop, stop.reason);
                    self.responding = false;
                    self.message_kind = null;
                    self.requests += 1;
                    try self.reportUsage();
                },
                .err => |text| {
                    self.response();
                    self.last_stop = .err;
                    const copy = try self.wire.alloc.dupe(u8, text);
                    if (self.last_error) |old| self.wire.alloc.free(old);
                    self.last_error = copy;
                },
            },
            .tool => |t| switch (t) {
                .start => |start| if (self.find(start.call.id)) |index| {
                    try self.wire.update(self.sid, .{
                        .sessionUpdate = "tool_call_update",
                        .toolCallId = self.calls.items[index].id,
                        .status = "in_progress",
                    });
                },
                .output, .update, .finish => {},
            },
            // The calls of the response that failed never run, and its words are not the
            // beginning of the next one's.
            .retry => |r| if (r == .start) {
                try self.failOpenCalls();
                self.forget();
                self.message_kind = null;
            },
            .session_write_err => |name| std.log.err("could not save the session: {s}", .{name}),
            // The client sent the prompt itself. The rest is pz's own bookkeeping.
            .replay, .custom_start, .session, .agent_status, .compaction, .agent_settled => {},
        }
    }

    fn response(self: *Writer) void {
        if (self.responding) return;
        self.forget();
        self.responding = true;
    }

    fn chunk(self: *Writer, kind: Chunk, text: []const u8) !void {
        self.response();
        if (text.len == 0) return;
        if (self.message_kind != kind) {
            self.message += 1;
            self.message_kind = kind;
        }
        var id_buf: [32]u8 = undefined;
        const valid = try validText(self.wire.alloc, text);
        defer valid.deinit(self.wire.alloc);
        try self.wire.update(self.sid, .{
            .sessionUpdate = @tagName(kind),
            .messageId = std.fmt.bufPrint(&id_buf, "message-{d}", .{self.message}) catch unreachable,
            .content = TextBlock{ .text = valid.bytes },
        });
    }

    fn toolCall(self: *Writer, call: core.providers.ToolCall) !void {
        self.response();
        self.message_kind = null;
        const alloc = self.wire.alloc;
        var arena_state = std.heap.ArenaAllocator.init(alloc);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        const input = try inputOf(arena, call.args);
        const name = (try validText(arena, call.name)).bytes;
        const kind = kinds.get(name) orelse .other;
        const path = argument(input, &.{ "path", "file_path" });
        const head = try title(arena, name, path orelse argument(input, &.{ "command", "cmd", "pattern", "query", "url" }));

        try self.calls.ensureUnusedCapacity(alloc, 1);
        const id = added: {
            const raw = try alloc.dupe(u8, call.id);
            errdefer alloc.free(raw);
            const kept = try alloc.dupe(u8, head);
            errdefer alloc.free(kept);
            const id = try self.newId(call.id);
            self.calls.appendAssumeCapacity(.{ .raw = raw, .id = id, .title = kept });
            break :added id;
        };
        try self.wire.update(self.sid, .{
            .sessionUpdate = "tool_call",
            .toolCallId = id,
            .title = head,
            .name = name,
            .kind = @tagName(kind),
            .status = "pending",
            .locations = if (path) |p| try self.location(arena, kind, p) else null,
            .rawInput = input,
        });
    }

    fn location(self: *Writer, arena: std.mem.Allocator, kind: Kind, path: []const u8) !?[]const Location {
        if (kind != .read and kind != .edit) return null;
        // `~` is the tool's to read, and an empty path names nothing.
        if (path.len == 0 or path[0] == '~') return null;
        const list = try arena.alloc(Location, 1);
        list[0] = .{ .path = try std.fs.path.resolve(arena, &.{ self.cwd, path }) };
        return list;
    }

    fn toolResult(self: *Writer, res: core.providers.ToolResult) !void {
        const index = self.find(res.id) orelse return;
        const alloc = self.wire.alloc;
        var arena_state = std.heap.ArenaAllocator.init(alloc);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var content: std.ArrayListUnmanaged(ToolContent) = .empty;
        if (res.output.len != 0) try content.append(arena, .{ .content = .{ .text = .{ .text = (try validText(arena, res.output)).bytes } } });
        for (res.images) |image| try content.append(arena, .{ .content = .{ .image = .{ .data = image.data, .mimeType = image.mime_type } } });
        try self.wire.update(self.sid, .{
            .sessionUpdate = "tool_call_update",
            .toolCallId = self.calls.items[index].id,
            .status = if (res.is_err) "failed" else "completed",
            .content = content.items,
        });
        self.calls.orderedRemove(index).deinit(alloc);
    }

    /// The protocol has no status for a call that was stopped or never run. `failed` is the one
    /// that ends it.
    fn failOpenCalls(self: *Writer) !void {
        while (self.calls.items.len != 0) {
            const call = self.calls.orderedRemove(0);
            defer call.deinit(self.wire.alloc);
            try self.wire.update(self.sid, .{ .sessionUpdate = "tool_call_update", .toolCallId = call.id, .status = "failed" });
        }
    }

    fn reportUsage(self: *Writer) !void {
        const u = self.usage orelse return;
        self.usage = null;
        const price = if (self.info.cost_for) |lookup| lookup(self.info.cost_context, self.info.provider, self.info.model) else null;
        if (price) |known| {
            self.cost += (try json_event.priceUsage(u, known)).total;
        } else self.unpriced = true;
        if (self.window == 0) return;
        const Cost = struct { amount: f64, currency: []const u8 = "USD" };
        try self.wire.update(self.sid, .{
            .sessionUpdate = "usage_update",
            // The same sum the compaction decides by (`pi_compaction.zig`).
            .used = if (u.tot_tok != 0) u.tot_tok else u.in_tok +| u.out_tok +| u.cache_read +| u.cache_write,
            .size = self.window,
            // To the billionth of a dollar: a sum of binary fractions has a tail of digits.
            .cost = if (self.unpriced) null else @as(?Cost, .{ .amount = @round(self.cost * 1e9) / 1e9 }),
        });
    }

    /// The open call with the model's id, the latest one first.
    fn find(self: *const Writer, raw: []const u8) ?usize {
        var i = self.calls.items.len;
        while (i != 0) {
            i -= 1;
            if (std.mem.eql(u8, self.calls.items[i].raw, raw)) return i;
        }
        return null;
    }

    fn newId(self: *Writer, raw: []const u8) ![]u8 {
        const alloc = self.wire.alloc;
        const valid = try validText(alloc, raw);
        defer valid.deinit(alloc);
        const entry = try self.used_ids.getOrPut(alloc, valid.bytes);
        if (!entry.found_existing) {
            errdefer self.used_ids.removeByPtr(entry.key_ptr);
            entry.key_ptr.* = valid.bytes;
            entry.key_ptr.* = try alloc.dupe(u8, valid.bytes);
            entry.value_ptr.* = 0;
        }
        entry.value_ptr.* += 1;
        // An empty id names nothing, so it gets a number from the start.
        if (entry.value_ptr.* == 1 and valid.bytes.len != 0) return alloc.dupe(u8, valid.bytes);
        return std.fmt.allocPrint(alloc, "{s}#{d}", .{ valid.bytes, entry.value_ptr.* });
    }
};

/// The arguments are the model's own text. They are written again from their value: text that holds
/// a line break between two fields would end the message early.
fn inputOf(arena: std.mem.Allocator, args: []const u8) !std.json.Value {
    return std.json.parseFromSliceLeaky(std.json.Value, arena, args, .{ .duplicate_field_behavior = .use_last }) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => .{ .string = (try validText(arena, args)).bytes },
    };
}

/// The first of `names` the arguments hold as a text.
fn argument(input: std.json.Value, names: []const []const u8) ?[]const u8 {
    if (input != .object) return null;
    for (names) |name| {
        const value = input.object.get(name) orelse continue;
        if (value == .string) return value.string;
    }
    return null;
}

/// The tool and the first line of what it works on.
fn title(arena: std.mem.Allocator, name: []const u8, subject: ?[]const u8) ![]const u8 {
    const line = try cutTitle(arena, subject orelse "");
    if (line.len == 0) return if (name.len == 0) "tool" else name;
    return std.fmt.allocPrint(arena, "{s}: {s}", .{ name, line });
}

/// The first line, and a mark when that is not all.
fn cutTitle(arena: std.mem.Allocator, text: []const u8) ![]const u8 {
    const all = std.mem.trim(u8, text, " \t\r\n");
    const line = all[0 .. std.mem.indexOfAny(u8, all, "\r\n") orelse all.len];
    var cut = @min(line.len, max_title);
    while (cut < line.len and cut > 0 and line[cut] & 0xC0 == 0x80) cut -= 1;
    return std.fmt.allocPrint(arena, "{s}{s}", .{ line[0..cut], if (cut < all.len) "…" else "" });
}

// ---------------------------------------------------------------------------
// tests
// ---------------------------------------------------------------------------

const testing = std.testing;
const schema = @import("../test/acp_schema.zig");

const Probe = struct {
    out: std.Io.Writer.Allocating,
    writer: Writer,

    fn init(self: *Probe) void {
        self.out = .init(testing.allocator);
        self.writer = .{
            .wire = .{ .alloc = testing.allocator, .out = &self.out.writer },
            .sid = "s1",
            .cwd = if (@import("builtin").os.tag == .windows) "C:\\work" else "/work",
        };
    }

    fn deinit(self: *Probe) void {
        self.writer.deinit();
        self.out.deinit();
    }

    fn push(self: *Probe, ev: core.providers.Event) !void {
        try self.writer.push(.{ .provider = ev });
    }

    fn start(self: *Probe, id: []const u8) !void {
        try self.writer.push(.{ .tool = .{ .start = .{ .call = .{ .id = id, .kind = .bash, .args = .{ .bash = .{ .cmd = "x" } }, .src = .model, .at_ms = 1 }, .at_ms = 1 } } });
    }

    /// What came out since the last look, each line checked against the schema's shape.
    fn expect(self: *Probe, comptime lines: []const []const u8) !void {
        const head = update_prefix ++ "\"params\":{\"sessionId\":\"s1\",\"update\":";
        comptime var want: []const u8 = "";
        inline for (lines) |line| want = want ++ head ++ line ++ "}}\n";
        try testing.expectEqualStrings(want, self.out.written());
        try schema.expectLines(testing.allocator, self.out.written());
        self.out.clearRetainingCapacity();
    }
};

test "PZZ-28 event: text and thoughts are chunks, and each run of one kind is a message of its own" {
    var p: Probe = undefined;
    p.init();
    defer p.deinit();
    p.writer.begin();
    try p.push(.{ .thinking = "hm" });
    try p.push(.{ .thinking = "m" });
    try p.push(.{ .text = "" });
    try p.push(.{ .text = "one\ntwo \"q\"" });
    try p.push(.{ .text = "bad \xff byte" });
    try p.push(.{ .stop = .{ .reason = .done } });
    try p.push(.{ .text = "next response" });
    try p.expect(&.{
        \\{"sessionUpdate":"agent_thought_chunk","messageId":"message-1","content":{"type":"text","text":"hm"}}
        ,
        \\{"sessionUpdate":"agent_thought_chunk","messageId":"message-1","content":{"type":"text","text":"m"}}
        ,
        \\{"sessionUpdate":"agent_message_chunk","messageId":"message-2","content":{"type":"text","text":"one\ntwo \"q\""}}
        ,
        "{\"sessionUpdate\":\"agent_message_chunk\",\"messageId\":\"message-2\",\"content\":{\"type\":\"text\",\"text\":\"bad \u{FFFD} byte\"}}",
        \\{"sessionUpdate":"agent_message_chunk","messageId":"message-3","content":{"type":"text","text":"next response"}}
        ,
    });
}

test "PZZ-28 event: a tool call is announced, started and ended with its result" {
    var p: Probe = undefined;
    p.init();
    defer p.deinit();
    p.writer.begin();
    // The line break between the fields is the model's. It must not split the message.
    try p.push(.{ .tool_call = .{ .id = "t1", .name = "bash", .args = "{\n\"command\":\"make\\ntest\"}" } });
    try p.push(.{ .tool_call = .{ .id = "t2", .name = "mcp__x__y", .args = "{broken" } });
    // Native pz calls the command `cmd`.
    try p.push(.{ .tool_call = .{ .id = "t3", .name = "bash", .args = "{\"cmd\":\"ls\"}" } });
    try p.push(.{ .stop = .{ .reason = .tool } });
    try p.start("t1");
    try p.start("not announced");
    try p.push(.{ .tool_result = .{ .id = "t1", .output = "ok\n" } });
    try p.push(.{ .tool_result = .{ .id = "t2", .output = "", .is_err = true, .images = &.{.{ .mime_type = "image/png", .data = "AA==" }} } });
    try p.push(.{ .tool_result = .{ .id = "t2", .output = "twice" } });
    try p.expect(&.{
        \\{"sessionUpdate":"tool_call","toolCallId":"t1","title":"bash: make…","name":"bash","kind":"execute","status":"pending","rawInput":{"command":"make\ntest"}}
        ,
        \\{"sessionUpdate":"tool_call","toolCallId":"t2","title":"mcp__x__y","name":"mcp__x__y","kind":"other","status":"pending","rawInput":"{broken"}
        ,
        \\{"sessionUpdate":"tool_call","toolCallId":"t3","title":"bash: ls","name":"bash","kind":"execute","status":"pending","rawInput":{"cmd":"ls"}}
        ,
        \\{"sessionUpdate":"tool_call_update","toolCallId":"t1","status":"in_progress"}
        ,
        \\{"sessionUpdate":"tool_call_update","toolCallId":"t1","status":"completed","content":[{"type":"content","content":{"type":"text","text":"ok\n"}}]}
        ,
        \\{"sessionUpdate":"tool_call_update","toolCallId":"t2","status":"failed","content":[{"type":"content","content":{"type":"image","data":"AA==","mimeType":"image/png"}}]}
        ,
    });
}

test "PZZ-28 event: a call id the model uses again is a new id, and a call that never ran is ended" {
    var p: Probe = undefined;
    p.init();
    defer p.deinit();
    p.writer.begin();
    try p.push(.{ .tool_call = .{ .id = "c", .name = "ls", .args = "{}" } });
    try p.push(.{ .err = "overloaded" });
    try p.push(.{ .stop = .{ .reason = .err } });
    try testing.expectEqualStrings("overloaded", p.writer.last_error.?);
    try testing.expectEqual(core.providers.StopReason.err, p.writer.last_stop.?);
    try p.writer.push(.{ .retry = .{ .start = .{ .attempt = 1, .max_attempts = 3, .delay_ms = 1, .error_message = "overloaded" } } });
    try testing.expect(p.writer.last_stop == null and p.writer.last_error == null);
    try p.push(.{ .tool_call = .{ .id = "c", .name = "ls", .args = "{}" } });
    try p.start("c");
    try p.writer.end();
    try p.writer.end();
    try p.expect(&.{
        \\{"sessionUpdate":"tool_call","toolCallId":"c","title":"ls","name":"ls","kind":"read","status":"pending","rawInput":{}}
        ,
        \\{"sessionUpdate":"tool_call_update","toolCallId":"c","status":"failed"}
        ,
        \\{"sessionUpdate":"tool_call","toolCallId":"c#2","title":"ls","name":"ls","kind":"read","status":"pending","rawInput":{}}
        ,
        \\{"sessionUpdate":"tool_call_update","toolCallId":"c#2","status":"in_progress"}
        ,
        \\{"sessionUpdate":"tool_call_update","toolCallId":"c#2","status":"failed"}
        ,
    });
}

test "PZZ-28 event: a file tool names the absolute path it works on" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var p: Probe = undefined;
    p.init();
    defer p.deinit();
    try p.push(.{ .tool_call = .{ .id = "a", .name = "edit", .args = "{\"path\":\"src/../a.zig\"}" } });
    try p.push(.{ .tool_call = .{ .id = "b", .name = "read", .args = "{\"path\":\"~/x\"}" } });
    try p.push(.{ .tool_call = .{ .id = "d", .name = "grep", .args = "{\"path\":\"src\",\"pattern\":\"q\"}" } });
    try p.expect(&.{
        \\{"sessionUpdate":"tool_call","toolCallId":"a","title":"edit: src/../a.zig","name":"edit","kind":"edit","status":"pending","locations":[{"path":"/work/a.zig"}],"rawInput":{"path":"src/../a.zig"}}
        ,
        \\{"sessionUpdate":"tool_call","toolCallId":"b","title":"read: ~/x","name":"read","kind":"read","status":"pending","rawInput":{"path":"~/x"}}
        ,
        \\{"sessionUpdate":"tool_call","toolCallId":"d","title":"grep: src","name":"grep","kind":"search","status":"pending","rawInput":{"path":"src","pattern":"q"}}
        ,
    });
}

test "PZZ-28 event: usage is the last total of a request, with the session's cost while every price is known" {
    const Price = struct {
        fn of(_: ?*const anyopaque, _: []const u8, model: []const u8) ?core.providers.models_json.Cost {
            if (!std.mem.eql(u8, model, "known")) return null;
            return .{ .rates = .{ .input = 1_000_000, .output = 2_000_000 } };
        }
    };
    var p: Probe = undefined;
    p.init();
    defer p.deinit();
    p.writer.info = .{ .model = "known", .cost_for = Price.of };
    // Without the size of the window there is no update the protocol would take.
    try p.push(.{ .usage = .{ .in_tok = 1, .out_tok = 1 } });
    try p.push(.{ .stop = .{ .reason = .tool } });
    try p.expect(&.{});
    p.writer.window = 1000;
    try p.push(.{ .usage = .{ .in_tok = 3, .out_tok = 1 } });
    try p.push(.{ .usage = .{ .in_tok = 3, .out_tok = 2, .tot_tok = 5 } });
    try p.push(.{ .stop = .{ .reason = .done } });
    // Totals that come after the stop are not lost.
    p.writer.info.model = "unknown";
    try p.push(.{ .usage = .{ .in_tok = 7, .cache_read = 2 } });
    try p.writer.end();
    try p.expect(&.{
        \\{"sessionUpdate":"usage_update","used":5,"size":1000,"cost":{"amount":10,"currency":"USD"}}
        ,
        \\{"sessionUpdate":"usage_update","used":9,"size":1000}
        ,
    });
    try testing.expectEqual(@as(u32, 2), p.writer.requests);
}

fn mapEvents(alloc: std.mem.Allocator) !void {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    var writer: Writer = .{ .wire = .{ .alloc = alloc, .out = &out.writer }, .sid = "s1", .cwd = "/work", .window = 10 };
    defer writer.deinit();
    const events = [_]core.providers.Event{
        .{ .text = "a\xff" },
        .{ .tool_call = .{ .id = "t", .name = "read", .args = "{\"path\":\"a\"}" } },
        .{ .usage = .{ .in_tok = 1 } },
        .{ .stop = .{ .reason = .tool } },
        .{ .tool_result = .{ .id = "t", .output = "x" } },
        .{ .tool_call = .{ .id = "t", .name = "read", .args = "{" } },
        .{ .err = "no" },
    };
    for (events) |ev| writer.push(.{ .provider = ev }) catch |err| return if (err == error.WriteFailed) error.OutOfMemory else err;
    for ([_][]const u8{ "t", "t/nested-1" }) |call_id| {
        const sent = writer.ask(.{ .id = "s1#1", .call_id = call_id, .title = "a\xff", .text = "b\xff", .name = "read", .args = "{}", .path = "a", .session_option = "c" }) catch |err| return if (err == error.WriteFailed) error.OutOfMemory else err;
        try testing.expect(sent);
        writer.resumed(call_id) catch |err| return if (err == error.WriteFailed) error.OutOfMemory else err;
    }
    writer.withdraw("s1#1") catch |err| return if (err == error.WriteFailed) error.OutOfMemory else err;
    writer.end() catch |err| return if (err == error.WriteFailed) error.OutOfMemory else err;
}

test "PZZ-28 event: a refused allocation loses nothing and frees everything" {
    try testing.checkAllAllocationFailures(testing.allocator, mapEvents, .{});
}
