//! Questions to the program that drives a `--mode rpc` run.
//!
//! Pi 1.4.0 sends a dialog as an `extension_ui_request` on stdout and waits for
//! the `extension_ui_response` with the same `id` on stdin
//! (`docs/rpc-extension-ui.md`, `dist/modes/rpc/rpc-types.d.ts`,
//! `dist/modes/rpc/rpc-mode.js:39-95`, `:613-624`). pz sends the same records:
//!
//!   * `select`, `editor` and `input` for the `ask` tool: a list of options, a
//!     free text, and the free text a person types instead of an option;
//!   * `confirm` for a tool that asks before an effect;
//!   * `notify`, which wants no answer, for the notices a terminal shows.
//!
//! A question ends with its answer, with `cancelled`, when the turn is aborted,
//! when stdin ends (nobody can answer any more), or after the timeout. Pi
//! ignores a response nobody waits for; pz says so.
const std = @import("std");
const iog = @import("iog");
const core = @import("../core.zig");
const tui_ask = @import("../modes/tui/ask.zig");
const rpc_record = @import("../modes/rpc_record.zig");
const blackhole_hooks = @import("blackhole_hooks.zig");
const writeProjected = @import("../core/tools/pi_args.zig").writeProjected;

const AskHook = core.tools.builtin.AskHook;
const AskArgs = core.tools.Call.AskArgs;
const Confirm = core.tools.plugin.Confirm;

pub const response_type = "extension_ui_response";
const request_type = "extension_ui_request";

/// The row that opens a free text, as the terminal's question has it.
const other_label = "Type something else";

/// How often a waiting question looks at the turn and at stdin.
const poll: std.Io.Timeout = .{ .duration = .{ .raw = .fromMilliseconds(50), .clock = .awake } };

const Kind = enum { select, confirm, input, editor };

const Reply = union(enum) {
    /// Owned by the asker.
    value: []u8,
    confirmed: bool,
    cancelled,
};

/// One question on its way: it lives in the asker's frame.
const Wait = struct {
    id: [36]u8 = undefined,
    kind: Kind,
    options: []const []const u8 = &.{},
    reply: ?Reply = null,
    next: ?*Wait = null,
};

/// The fields of an `extension_ui_response`, as the client sent them.
pub const Response = struct {
    id: ?[]const u8,
    value: ?std.json.Value = null,
    confirmed: ?std.json.Value = null,
    cancelled: ?std.json.Value = null,
};

pub const RpcUi = struct {
    ask_hook: AskHook = .{ .vt = &AskHook.Bind(RpcUi, ask).vt },
    confirm: Confirm = .{ .vt = &Confirm.Bind(RpcUi, askConfirm).vt },
    /// Writes under the run's output lock. Its allocator is thread-safe: the
    /// turn asks and the input loop answers.
    responder: rpc_record.Responder,
    /// Ends the turn that asks.
    cancel: *core.loop.CancelSrc,
    /// Set once every line of a closed stdin was handled.
    input_ended: *const std.atomic.Value(bool),
    /// The settings' `rpcUiTimeoutMs`: a client that does not know these
    /// records would hold its run for ever. 0 waits without a limit.
    timeout_ms: u32,
    mu: std.Io.Mutex = .init,
    cv: std.Io.Condition = .init,
    /// The questions without an answer. Tools run side by side, so there can
    /// be several.
    waiting: ?*Wait = null,

    /// Hands a response to the question that waits for it. The text of what is
    /// wrong with the response, or null: like Pi, pz acknowledges a dialog with
    /// what the turn does next, not with a record.
    pub fn answer(self: *RpcUi, response: Response) !?[]const u8 {
        const id = response.id orelse return "Expected id to name an " ++ request_type ++ ".";
        const io = iog.get();
        self.mu.lockUncancelable(io);
        defer self.mu.unlock(io);
        var at = self.waiting;
        const wait = while (at) |wait| : (at = wait.next) {
            if (wait.reply == null and std.mem.eql(u8, &wait.id, id)) break wait;
        } else return "No question with this id is waiting. It was answered, cancelled or timed out, or it was never asked.";

        if (response.cancelled) |value| if (value == .bool and value.bool) {
            wait.reply = .cancelled;
            self.cv.broadcast(io);
            return null;
        };
        if (wait.kind == .confirm) {
            const value = response.confirmed orelse .null;
            if (value != .bool) return "Expected confirmed to be a boolean, or cancelled to be true.";
            wait.reply = .{ .confirmed = value.bool };
        } else {
            const value = response.value orelse .null;
            if (value != .string) return "Expected value to be a string, or cancelled to be true.";
            if (wait.kind == .select) {
                _ = indexOf(wait.options, value.string) orelse return "Expected value to be one of the options.";
            }
            wait.reply = .{ .value = try self.responder.alloc.dupe(u8, value.string) };
        }
        self.cv.broadcast(io);
        return null;
    }

    pub fn notices(self: *RpcUi) blackhole_hooks.Notices {
        return .{ .ctx = self, .emit = emitNotice };
    }

    fn emitNotice(ctx: *anyopaque, line: []const u8) anyerror!void {
        const self: *RpcUi = @ptrCast(@alignCast(ctx));
        try self.notify(line, "info");
    }

    fn notify(self: *RpcUi, message: []const u8, kind: []const u8) !void {
        var id: [36]u8 = undefined;
        core.uuid7.uuidv7Into(&id, iog.unixMilli());
        try self.write(.{ .type = request_type, .id = @as([]const u8, &id), .method = "notify", .message = message, .notifyType = kind });
    }

    fn write(self: *RpcUi, record: anytype) !void {
        const out = self.responder.out;
        if (self.responder.mutex) |mu| mu.lockUncancelable(iog.get());
        defer if (self.responder.mutex) |mu| mu.unlock(iog.get());
        var js: std.json.Stringify = .{ .writer = out, .options = .{ .emit_null_optional_fields = false } };
        try writeProjected(&js, record);
        try out.writeAll("\n");
        try out.flush();
    }

    /// The request's `timeout` field: absent when the question waits for ever.
    fn timeoutField(self: *const RpcUi) ?u32 {
        return if (self.timeout_ms == 0) null else self.timeout_ms;
    }

    fn select(self: *RpcUi, title: []const u8, options: []const []const u8) !Reply {
        var wait = Wait{ .kind = .select, .options = options };
        self.begin(&wait);
        defer self.end(&wait);
        try self.write(.{ .type = request_type, .id = @as([]const u8, &wait.id), .method = "select", .title = title, .options = options, .timeout = self.timeoutField() });
        return self.untilAnswered(&wait);
    }

    fn input(self: *RpcUi, title: []const u8, placeholder: []const u8) !Reply {
        var wait = Wait{ .kind = .input };
        self.begin(&wait);
        defer self.end(&wait);
        try self.write(.{ .type = request_type, .id = @as([]const u8, &wait.id), .method = "input", .title = title, .placeholder = placeholder, .timeout = self.timeoutField() });
        return self.untilAnswered(&wait);
    }

    /// Pi's `editor` request has no `timeout` field.
    fn edit(self: *RpcUi, title: []const u8) !Reply {
        var wait = Wait{ .kind = .editor };
        self.begin(&wait);
        defer self.end(&wait);
        try self.write(.{ .type = request_type, .id = @as([]const u8, &wait.id), .method = "editor", .title = title });
        return self.untilAnswered(&wait);
    }

    fn askConfirm(self: *RpcUi, req: Confirm.Request) anyerror!Confirm.Answer {
        var wait = Wait{ .kind = .confirm };
        self.begin(&wait);
        defer self.end(&wait);
        try self.write(.{ .type = request_type, .id = @as([]const u8, &wait.id), .method = "confirm", .title = req.title, .message = req.message, .timeout = self.timeoutField() });
        return switch (try self.untilAnswered(&wait)) {
            .confirmed => |yes| if (yes) .yes else .no,
            .value, .cancelled => .no,
        };
    }

    /// Known before it is sent, so the fastest answer finds it.
    fn begin(self: *RpcUi, wait: *Wait) void {
        core.uuid7.uuidv7Into(&wait.id, iog.unixMilli());
        const io = iog.get();
        self.mu.lockUncancelable(io);
        defer self.mu.unlock(io);
        wait.next = self.waiting;
        self.waiting = wait;
    }

    fn end(self: *RpcUi, wait: *Wait) void {
        const io = iog.get();
        self.mu.lockUncancelable(io);
        defer self.mu.unlock(io);
        var link = &self.waiting;
        while (link.*) |item| : (link = &item.next) if (item == wait) {
            link.* = wait.next;
            return;
        };
    }

    fn untilAnswered(self: *RpcUi, wait: *Wait) !Reply {
        const io = iog.get();
        const start = std.Io.Clock.now(.awake, io).nanoseconds;
        const limit = @as(i96, self.timeout_ms) * std.time.ns_per_ms;
        self.mu.lockUncancelable(io);
        defer self.mu.unlock(io);
        while (true) {
            if (wait.reply) |reply| return reply;
            if (self.cancel.isCanceled()) return error.Canceled;
            if (self.input_ended.load(.acquire)) return .cancelled;
            if (limit != 0 and std.Io.Clock.now(.awake, io).nanoseconds - start >= limit) return .cancelled;
            self.cv.waitTimeout(io, &self.mu, poll) catch |err| switch (err) {
                error.Timeout => {},
                error.Canceled => return error.Canceled,
            };
        }
    }

    /// The `ask` tool: one dialog per question, in order. The answers have the
    /// shape the terminal's question gives the model.
    fn ask(self: *RpcUi, args: AskArgs) anyerror![]u8 {
        const alloc = self.responder.alloc;
        var arena_state = std.heap.ArenaAllocator.init(alloc);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var answers: std.ArrayList(tui_ask.AskUiCtx.Answer) = .empty;
        for (args.questions) |q| {
            if (q.id.len == 0 or q.question.len == 0) return error.InvalidArgs;
            const title = try titleOf(arena, q);
            const picked = try self.askOne(arena, title, q) orelse return tui_ask.buildAskResult(alloc, true, answers.items);
            try answers.append(arena, .{ .id = q.id, .answer = picked.text, .index = picked.index });
        }
        return tui_ask.buildAskResult(alloc, false, answers.items);
    }

    const Picked = struct { text: []const u8, index: usize };

    /// Null when the person cancelled, or nobody answered.
    fn askOne(self: *RpcUi, arena: std.mem.Allocator, title: []const u8, q: AskArgs.Question) !?Picked {
        if (q.options.len == 0) return .{ .text = try self.text(arena, try self.edit(title)) orelse return null, .index = 0 };
        const rows = try arena.alloc([]const u8, q.options.len + @intFromBool(q.allow_other));
        for (q.options, rows[0..q.options.len]) |option, *row| {
            row.* = if (option.description.len == 0) option.label else try std.fmt.allocPrint(arena, "{s} - {s}", .{ option.label, option.description });
        }
        if (q.allow_other) rows[q.options.len] = other_label;
        const row = try self.text(arena, try self.select(title, rows)) orelse return null;
        const index = indexOf(rows, row).?;
        if (index < q.options.len) return .{ .text = q.options[index].label, .index = index };
        return .{ .text = try self.text(arena, try self.input(title, other_label)) orelse return null, .index = index };
    }

    fn text(self: *RpcUi, arena: std.mem.Allocator, reply: Reply) !?[]const u8 {
        switch (reply) {
            .value => |value| {
                defer self.responder.alloc.free(value);
                return try arena.dupe(u8, value);
            },
            .confirmed, .cancelled => return null,
        }
    }
};

/// Pi's dialog has one title: the question, behind its header when it has one.
fn titleOf(arena: std.mem.Allocator, q: AskArgs.Question) ![]const u8 {
    if (q.header.len == 0) return q.question;
    const sentence = std.mem.indexOfScalar(u8, ".?!:", q.header[q.header.len - 1]) != null;
    return std.fmt.allocPrint(arena, "{s}{s} {s}", .{ q.header, if (sentence) "" else ":", q.question });
}

fn indexOf(rows: []const []const u8, row: []const u8) ?usize {
    for (rows, 0..) |item, at| if (std.mem.eql(u8, item, row)) return at;
    return null;
}

// ── Tests ────────────────────────────────────────────────────────────────

const testing = std.testing;

const TurnStop = struct {
    cancel_src: core.loop.CancelSrc = .{ .vt = &core.loop.CancelSrc.Bind(@This(), canceled).vt },
    flag: std.atomic.Value(bool) = .init(false),

    fn canceled(self: *@This()) bool {
        return self.flag.load(.acquire);
    }
};

/// A client on the other end of the records: it reads each request and sends
/// the next scripted reply.
const Client = struct {
    ui: RpcUi = undefined,
    stop: TurnStop = .{},
    ended: std.atomic.Value(bool) = .init(false),
    lock: std.Io.Mutex = .init,
    out: std.Io.Writer.Allocating,

    fn init(self: *Client) void {
        self.* = .{ .out = .init(testing.allocator) };
        self.ui = .{
            .responder = .{ .alloc = testing.allocator, .out = &self.out.writer, .mutex = &self.lock, .pi = true },
            .cancel = &self.stop.cancel_src,
            .input_ended = &self.ended,
            .timeout_ms = 0,
        };
    }

    fn deinit(self: *Client) void {
        std.debug.assert(self.ui.waiting == null);
        self.out.deinit();
    }

    /// The record number `n`, once it is there, without its id.
    fn record(self: *Client, arena: std.mem.Allocator, n: usize) !struct { id: []const u8, text: []const u8 } {
        const io = iog.get();
        while (true) {
            self.lock.lockUncancelable(io);
            const seen = try arena.dupe(u8, self.out.written());
            self.lock.unlock(io);
            var lines = std.mem.splitScalar(u8, seen, '\n');
            for (0..n) |_| _ = lines.next();
            const line = lines.next() orelse "";
            if (lines.next() != null) {
                const mark = "\"id\":\"";
                const at = std.mem.indexOf(u8, line, mark).? + mark.len;
                try testing.expectEqual(@as(u8, '"'), line[at + 36]);
                return .{ .id = line[at..][0..36], .text = try std.mem.concat(arena, u8, &.{ line[0..at], "ID", line[at + 36 ..] }) };
            }
            try iog.sleepNs(std.time.ns_per_ms);
        }
    }
};

/// Runs `args` as the `ask` tool would, on a thread of its own.
const Asking = struct {
    result: anyerror![]u8 = error.NotAsked,
    thread: std.Thread = undefined,

    fn start(self: *Asking, ui: *RpcUi, args: AskArgs) !void {
        self.thread = try std.Thread.spawn(.{}, run, .{ self, ui, args });
    }

    fn run(self: *Asking, ui: *RpcUi, args: AskArgs) void {
        self.result = ui.ask_hook.run(args);
    }

    fn expect(self: *Asking, want: []const u8) !void {
        self.thread.join();
        const got = try self.result;
        defer testing.allocator.free(got);
        try testing.expectEqualStrings(want, got);
    }
};

test "RPC-UI ask sends select, input and editor and gives the terminal's answer" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var client: Client = undefined;
    client.init();
    defer client.deinit();
    client.ui.timeout_ms = 60_000;
    const questions = [_]AskArgs.Question{
        .{ .id = "db", .header = "Store", .question = "Which one?", .options = &.{ .{ .label = "sqlite", .description = "one file" }, .{ .label = "none" } }, .allow_other = false },
        .{ .id = "port", .question = "Which port?", .options = &.{.{ .label = "80" }} },
        .{ .id = "note", .header = "Last one.", .question = "Anything else?", .options = &.{} },
    };
    var asking: Asking = .{};
    try asking.start(&client.ui, .{ .questions = &questions });

    const first = try client.record(arena, 0);
    try testing.expectEqualStrings("{\"type\":\"extension_ui_request\",\"id\":\"ID\",\"method\":\"select\",\"title\":\"Store: Which one?\",\"options\":[\"sqlite - one file\",\"none\"],\"timeout\":60000}", first.text);
    // A wrong answer is refused by name and the question goes on.
    try testing.expectEqualStrings("Expected value to be one of the options.", (try client.ui.answer(.{ .id = first.id, .value = .{ .string = "postgres" } })).?);
    try testing.expectEqualStrings("Expected value to be a string, or cancelled to be true.", (try client.ui.answer(.{ .id = first.id, .confirmed = .{ .bool = true } })).?);
    const unknown = "No question with this id is waiting. It was answered, cancelled or timed out, or it was never asked.";
    try testing.expectEqualStrings(unknown, (try client.ui.answer(.{ .id = "other", .value = .{ .string = "none" } })).?);
    try testing.expectEqualStrings("Expected id to name an extension_ui_request.", (try client.ui.answer(.{ .id = null, .value = .{ .string = "none" } })).?);
    try testing.expect(try client.ui.answer(.{ .id = first.id, .value = .{ .string = "sqlite - one file" } }) == null);

    const second = try client.record(arena, 1);
    try testing.expectEqualStrings("{\"type\":\"extension_ui_request\",\"id\":\"ID\",\"method\":\"select\",\"title\":\"Which port?\",\"options\":[\"80\",\"Type something else\"],\"timeout\":60000}", second.text);
    // The first question is over: its id is not good for a second answer.
    try testing.expectEqualStrings(unknown, (try client.ui.answer(.{ .id = first.id, .value = .{ .string = "none" } })).?);
    try testing.expect(try client.ui.answer(.{ .id = second.id, .value = .{ .string = "Type something else" } }) == null);
    const third = try client.record(arena, 2);
    try testing.expectEqualStrings("{\"type\":\"extension_ui_request\",\"id\":\"ID\",\"method\":\"input\",\"title\":\"Which port?\",\"placeholder\":\"Type something else\",\"timeout\":60000}", third.text);
    try testing.expect(try client.ui.answer(.{ .id = third.id, .value = .{ .string = "8080" } }) == null);
    const fourth = try client.record(arena, 3);
    try testing.expectEqualStrings("{\"type\":\"extension_ui_request\",\"id\":\"ID\",\"method\":\"editor\",\"title\":\"Last one. Anything else?\"}", fourth.text);
    try testing.expect(try client.ui.answer(.{ .id = fourth.id, .value = .{ .string = "two\nlines" } }) == null);
    try asking.expect("{\"cancelled\":false,\"answers\":[{\"id\":\"db\",\"answer\":\"sqlite\",\"index\":0},{\"id\":\"port\",\"answer\":\"8080\",\"index\":1},{\"id\":\"note\",\"answer\":\"two\\nlines\",\"index\":0}]}");
}

test "RPC-UI a question ends when it is cancelled, times out, is aborted or loses its client" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const args = AskArgs{ .questions = &.{.{ .id = "q", .question = "Go on?", .options = &.{.{ .label = "yes" }}, .allow_other = false }} };
    const cancelled = "{\"cancelled\":true,\"answers\":[]}";
    const End = enum { cancelled, timeout, aborted, ended };
    for (std.enums.values(End)) |how| {
        var client: Client = undefined;
        client.init();
        defer client.deinit();
        if (how == .timeout) client.ui.timeout_ms = 30;
        var asking: Asking = .{};
        try asking.start(&client.ui, args);
        const request = try client.record(arena, 0);
        switch (how) {
            .cancelled => try testing.expect(try client.ui.answer(.{ .id = request.id, .cancelled = .{ .bool = true } }) == null),
            .timeout => {},
            .aborted => client.stop.flag.store(true, .release),
            .ended => client.ended.store(true, .release),
        }
        if (how == .aborted) {
            asking.thread.join();
            try testing.expectError(error.Canceled, asking.result);
        } else try asking.expect(cancelled);
        // Too late now, whatever ended it.
        try testing.expect(try client.ui.answer(.{ .id = request.id, .value = .{ .string = "yes" } }) != null);
    }
}

test "RPC-UI confirm wants a boolean and notify wants nothing" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var client: Client = undefined;
    client.init();
    defer client.deinit();
    const Confirming = struct {
        fn run(ui: *RpcUi, out: *anyerror!Confirm.Answer) void {
            out.* = ui.confirm.ask(.{ .title = "Run SSH command?", .message = "host `uname`" });
        }
    };
    for ([_]struct { Response, Confirm.Answer }{
        .{ .{ .id = "", .confirmed = .{ .bool = true } }, .yes },
        .{ .{ .id = "", .confirmed = .{ .bool = false } }, .no },
        .{ .{ .id = "", .cancelled = .{ .bool = true } }, .no },
    }, 0..) |case, at| {
        var got: anyerror!Confirm.Answer = error.NotAsked;
        const thread = try std.Thread.spawn(.{}, Confirming.run, .{ &client.ui, &got });
        const request = try client.record(arena, at);
        try testing.expectEqualStrings("{\"type\":\"extension_ui_request\",\"id\":\"ID\",\"method\":\"confirm\",\"title\":\"Run SSH command?\",\"message\":\"host `uname`\"}", request.text);
        try testing.expectEqualStrings("Expected confirmed to be a boolean, or cancelled to be true.", (try client.ui.answer(.{ .id = request.id, .value = .{ .string = "yes" } })).?);
        var response = case[0];
        response.id = request.id;
        try testing.expect(try client.ui.answer(response) == null);
        thread.join();
        try testing.expectEqual(case[1], try got);
    }
    const sink = client.ui.notices();
    try sink.emit(sink.ctx, "memory saved");
    const notice = try client.record(arena, 3);
    try testing.expectEqualStrings("{\"type\":\"extension_ui_request\",\"id\":\"ID\",\"method\":\"notify\",\"message\":\"memory saved\",\"notifyType\":\"info\"}", notice.text);
}
