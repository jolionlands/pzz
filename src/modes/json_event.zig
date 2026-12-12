//! Pi 1.4.0's JSON event stream (CLI-11): the records `pi --mode json` and `pi --mode rpc`
//! write, and their field order.
//!
//! Pi has one session-event stream. `print-mode.js:72-95` writes the session header and then
//! one `JSON.stringify(toJsonEvent(event))` line per event, and `rpc-mode.js:265-275` writes
//! the same events without the header. `json-event.js` passes every event through unchanged
//! except `message_update`, which becomes `{type, usage, assistantMessageEvent}` — the
//! cumulative `message` snapshot and every `partial` are dropped so the stream stays linear.
//!
//! pz's loop speaks a different vocabulary (`core.loop.ModeEv`: provider deltas, persisted
//! session events, tool lifecycle, retry and compaction notices). This module drives Pi's
//! records from that stream, so a client written against `docs/json.md` reads a Pi-profile
//! `--mode json` run. Native (non-Pi-profile) runs keep pz's own records; `JsonSink` in
//! `app/runtime.zig` chooses between them.
//!
//! Known gaps, both recorded in `pi_json_140_reference.json.provenance.json`:
//!  * `compaction_end` carries `aborted`/`willRetry`/`errorMessage` but not Pi's `result`
//!    object — pz's compaction sink does not carry the summary and the kept entry id.
//!  * `agent_end` is emitted once per pz spin, and pz retries inside one spin, so `willRetry`
//!    is false and a retry shows as `auto_retry_start`/`auto_retry_end` between runs.
const std = @import("std");
const iog = @import("iog");
const core = @import("../core.zig");
const api = @import("../core/providers/api.zig");

/// The reference vocabulary and field order, read out of Pi 1.4.0 (`src/modes/` fixture).
pub const reference = @embedFile("pi_json_140_reference.json");

/// `session.sessionManager.getHeader()` (`docs/json.md` "Session header").
pub const Header = struct {
    version: u32 = 3,
    id: []const u8,
    /// The ISO-8601 UTC creation time.
    timestamp: []const u8,
    cwd: []const u8,
};

pub const Info = struct {
    /// Json mode writes the header first; rpc mode has none (`docs/json.md`).
    header: ?Header = null,
    /// The provider `api` name (`PiAssistant.api`), when the run knows it.
    api: ?[]const u8 = null,
    provider: []const u8 = "",
    model: []const u8 = "",
    /// Model prices supplied by the run's catalog; absent models are unpriced.
    cost_context: ?*const anyopaque = null,
    cost_for: ?*const fn (?*const anyopaque, []const u8, []const u8) ?core.providers.models_json.Cost = null,
};

/// USD components for one completed provider request.
pub const UsageCost = struct {
    input: f64,
    output: f64,
    cacheRead: f64,
    cacheWrite: f64,
    total: f64,
};

/// The native JSON and Pi JSON producers share the model's rates and tier.
pub fn priceUsage(u: core.providers.Usage, price: core.providers.models_json.Cost) error{InvalidModelCost}!UsageCost {
    const rates = price.ratesFor(u.in_tok);
    const input = @as(f64, @floatFromInt(u.in_tok)) / 1_000_000 * rates.input;
    const output = @as(f64, @floatFromInt(u.out_tok)) / 1_000_000 * rates.output;
    const cache_read = @as(f64, @floatFromInt(u.cache_read)) / 1_000_000 * rates.cache_read;
    const cache_write = @as(f64, @floatFromInt(u.cache_write)) / 1_000_000 * rates.cache_write;
    const total = input + output + cache_read + cache_write;
    for ([_]f64{ rates.input, rates.output, rates.cache_read, rates.cache_write, input, output, cache_read, cache_write, total }) |value| {
        if (!std.math.isFinite(value) or value < 0) return error.InvalidModelCost;
    }
    return .{ .input = input, .output = output, .cacheRead = cache_read, .cacheWrite = cache_write, .total = total };
}

/// One content block of the assistant message being streamed.
const Block = union(enum) {
    text: std.ArrayListUnmanaged(u8),
    thinking: std.ArrayListUnmanaged(u8),
    tool_call: ToolCallRef,

    fn deinit(self: *Block, alloc: std.mem.Allocator) void {
        switch (self.*) {
            .text => |*b| b.deinit(alloc),
            .thinking => |*b| b.deinit(alloc),
            .tool_call => {}, // Borrowed from Writer.calls until turn_end.
        }
    }
};

/// An assistant tool proposal retained until the end of its turn.
const ToolCallRef = struct {
    id: []u8,
    name: []u8,
    args: []u8,

    fn init(alloc: std.mem.Allocator, id: []const u8, name: []const u8, args: []const u8) !ToolCallRef {
        const call_id = try alloc.dupe(u8, id);
        errdefer alloc.free(call_id);
        const call_name = try alloc.dupe(u8, name);
        errdefer alloc.free(call_name);
        return .{ .id = call_id, .name = call_name, .args = try alloc.dupe(u8, args) };
    }
};

pub const Writer = struct {
    mode_sink: core.loop.ModeSink = .{ .vt = &core.loop.ModeSink.Bind(@This(), push).vt },
    alloc: std.mem.Allocator,
    out: *std.Io.Writer,
    info: Info = .{},
    /// `unixMilli` in production; tests pin it so the bytes are deterministic.
    clock: *const fn () i64 = iog.unixMilli,

    // ---- run state -------------------------------------------------------
    started: bool = false,
    turn_open: bool = false,
    executable_calls: bool = true,
    save_failed: bool = false,
    observed_abort: bool = false,
    output_failed: bool = false,
    /// The open assistant message (`message_start` went out, `message_end` has not).
    assistant_open: bool = false,
    blocks: std.ArrayListUnmanaged(Block) = .empty,
    /// The tool calls of the assistant message being streamed, in content order.
    calls: std.ArrayListUnmanaged(ToolCallRef) = .empty,
    /// The tool calls whose `tool_execution_start` was written.
    started_calls: std.ArrayListUnmanaged([]u8) = .empty,
    /// `tool_execution_end.durationMs`, from the tool runtime's finish event.
    durations: std.ArrayListUnmanaged(struct { id: []u8, ms: u64 }) = .empty,
    /// The finished assistant message of the open turn, as the bytes `message_end` carried.
    turn_message: ?[]u8 = null,
    /// The turn's toolResult messages, as the bytes their `message_end` carried.
    turn_results: std.ArrayListUnmanaged([]u8) = .empty,
    /// Every message the run produced, for `agent_end.messages`.
    run_messages: std.ArrayListUnmanaged([]u8) = .empty,
    usage: ?core.providers.Usage = null,
    last_stop: ?core.providers.StopReason = null,
    last_error: ?[]u8 = null,

    pub fn init(alloc: std.mem.Allocator, out: *std.Io.Writer, info: Info) Writer {
        return .{ .alloc = alloc, .out = out, .info = info };
    }

    pub fn deinit(self: *Writer) void {
        self.clearRun();
        self.blocks.deinit(self.alloc);
        self.calls.deinit(self.alloc);
        self.started_calls.deinit(self.alloc);
        self.durations.deinit(self.alloc);
        self.turn_results.deinit(self.alloc);
        self.run_messages.deinit(self.alloc);
    }

    // Call IDs are scoped to the turn. A retry or a later response can
    // legitimately reuse the same ID with different arguments or tools.
    fn clearCalls(self: *Writer) void {
        for (self.calls.items) |tc| {
            self.alloc.free(tc.id);
            self.alloc.free(tc.name);
            self.alloc.free(tc.args);
        }
        self.calls.clearRetainingCapacity();
        for (self.started_calls.items) |id| self.alloc.free(id);
        self.started_calls.clearRetainingCapacity();
        for (self.durations.items) |d| self.alloc.free(d.id);
        self.durations.clearRetainingCapacity();
        self.executable_calls = true;
    }

    fn clearRun(self: *Writer) void {
        for (self.blocks.items) |*b| b.deinit(self.alloc);
        self.blocks.clearRetainingCapacity();
        self.clearCalls();
        if (self.turn_message) |text| self.alloc.free(text);
        self.turn_message = null;
        for (self.turn_results.items) |text| self.alloc.free(text);
        self.turn_results.clearRetainingCapacity();
        for (self.run_messages.items) |text| self.alloc.free(text);
        self.run_messages.clearRetainingCapacity();
        if (self.last_error) |text| self.alloc.free(text);
        self.last_error = null;
        self.started = false;
        self.save_failed = false;
        self.observed_abort = false;
        self.turn_open = false;
        self.assistant_open = false;
        self.usage = null;
        self.last_stop = null;
    }

    /// The session header record. Json mode writes it before the first event; rpc mode does not.
    pub fn begin(self: *Writer) !void {
        const header = self.info.header orelse return;
        var obj = try Obj.init(self.alloc);
        defer obj.deinit();
        try obj.field("type", "session");
        try obj.field("version", header.version);
        try obj.field("id", header.id);
        try obj.field("timestamp", header.timestamp);
        try obj.field("cwd", header.cwd);
        const line = try obj.finish();
        defer self.alloc.free(line);
        try self.writeLine(line);
    }

    pub fn push(self: *Writer, ev: core.loop.ModeEv) anyerror!void {
        switch (ev) {
            // pz replays the session into its own sinks (the TUI transcript). Pi's json stream
            // starts at the run: the header is written once, and no replay records follow it.
            .replay => {},
            .custom_start => {
                try self.startAgent();
                try self.startTurn();
            },
            .session => |s| try self.onSession(s),
            .provider => |p| try self.onProvider(p),
            .tool => |t| try self.onTool(t),
            // pz's own diagnostics. Pi has no record for them.
            .session_write_err => |name| {
                self.save_failed = true;
                // A storage warning is independent of the model's response.
                var obj = try Obj.init(self.alloc);
                defer obj.deinit();
                try obj.field("type", "session_write_err");
                try obj.field("event", name);
                const line = try obj.finish();
                defer self.alloc.free(line);
                try self.writeLine(line);
            },
            .agent_status => {},
            .retry => |r| try self.onRetry(r),
            .compaction => |c| try self.onCompaction(c),
            .agent_settled => |s| try self.onSettled(s.aborted),
        }
    }

    // -----------------------------------------------------------------------
    // the loop's events
    // -----------------------------------------------------------------------

    fn onSession(self: *Writer, s: core.session.Event) !void {
        switch (s.data) {
            .prompt => |p| {
                try self.startAgent();
                // A prompt during a run starts a new turn (`agent-loop.js:92-118`).
                try self.closeAssistant(null, s.at_ms);
                try self.closeTurn();
                try self.startTurn();
                const bytes = try self.userMessageBytes(p, s.at_ms);
                defer self.alloc.free(bytes);
                try self.writeMessage("message_start", bytes);
                try self.writeMessage("message_end", bytes);
                try self.rememberMessage(bytes);
            },
            // The terminal of the assistant response. A durable one carries Pi's complete
            // snapshot (`pi_assistant`); a failed stream may only have the deltas.
            .stop, .noop => try self.closeAssistant(s.pi_assistant, s.at_ms),
            else => {},
        }
        if (s.custom) |records| for (records) |record| {
            if (!record.message) continue;
            const bytes = try self.customMessageBytes(record, s.at_ms);
            defer self.alloc.free(bytes);
            try self.writeMessage("message_start", bytes);
            try self.writeMessage("message_end", bytes);
            if (self.started) try self.rememberMessage(bytes);
        };
    }

    fn customMessageBytes(self: *Writer, record: core.session.Event.Custom, at_ms: i64) ![]u8 {
        try @import("../core/pi_stream_json.zig").validateStrict(record.data_json, .{});
        var obj = try Obj.init(self.alloc);
        defer obj.deinit();
        try obj.field("role", "custom");
        const kind = try @import("../core/tools/pi_args.zig").projectedAlloc(self.alloc, record.custom_type, .{});
        defer self.alloc.free(kind);
        try obj.fieldRaw("customType", kind);
        try obj.fieldRaw("content", record.data_json);
        try obj.field("display", record.display);
        try obj.field("timestamp", at_ms);
        return obj.finish();
    }

    fn onProvider(self: *Writer, ev: core.providers.Event) !void {
        switch (ev) {
            .text => |text| {
                if (text.len == 0) return;
                try self.ensureAssistant();
                const tail = try self.appendChunk(.text, text);
                try self.writeBlockEvent(tail.kind, tail.index, tail.started, text);
            },
            .thinking => |text| {
                try self.ensureAssistant();
                const tail = try self.appendChunk(.thinking, text);
                try self.writeBlockEvent(tail.kind, tail.index, tail.started, text);
            },
            .tool_call => |tc| {
                try self.ensureAssistant();
                try self.closeBlock();
                const index = self.blocks.items.len;
                // The call belongs to the turn. Its name and arguments outlive
                // the streaming blocks and are still needed at dispatch.
                try self.calls.ensureUnusedCapacity(self.alloc, 1);
                try self.blocks.ensureUnusedCapacity(self.alloc, 1);
                const call = try ToolCallRef.init(self.alloc, tc.id, tc.name, tc.args);
                self.calls.appendAssumeCapacity(call);
                self.blocks.appendAssumeCapacity(.{ .tool_call = call });
                try self.writeToolCallStart(index, tc.id, tc.name);
                try self.writeToolCallEnd(index, tc.id, tc.name, tc.args);
            },
            .usage => |u| self.usage = u,
            // The terminal stop is not a session event of its own: `message_end` carries it
            // (`agent-loop.js:296-305` emits it with the finished message).
            .stop => |stop| {
                // Cancellation before the first delta still closes a turn.
                try self.ensureAssistant();
                self.last_stop = core.providers.StopReason.merge(self.last_stop, stop.reason);
            },
            .err => |text| {
                try self.ensureAssistant();
                self.last_stop = .err;
                const copy = try self.alloc.dupe(u8, text);
                if (self.last_error) |old| self.alloc.free(old);
                self.last_error = copy;
            },
            .tool_result => |tr| try self.onToolResult(tr),
        }
    }

    fn onTool(self: *Writer, ev: core.tools.Event) !void {
        switch (ev) {
            .start => |s| try self.ensureToolStart(s.call.id, @tagName(s.call.kind)),
            .output => |o| {
                try self.ensureToolStart(o.call_id, "");
                try self.writeToolUpdate(o.call_id, o.chunk);
            },
            // Pi's `tool_execution_update` for an `onUpdate` snapshot: `partialResult` is
            // `{content: [], details}` (`execute.js:445-447`), so the `codemode` record carries the
            // running call list — the same `details` the finished result will hold
            // (`agent-session.js:963-972` puts it on the event stream `--mode json` writes).
            .update => |u| {
                try self.ensureToolStart(u.call_id, "");
                try self.writeToolDetailsUpdate(u.call_id, u.details_json);
            },
            .finish => |f| {
                const ms = f.duration_ms;
                if (ms == 0) return;
                try self.durations.ensureUnusedCapacity(self.alloc, 1);
                self.durations.appendAssumeCapacity(.{ .id = try self.alloc.dupe(u8, f.call_id), .ms = ms });
            },
        }
    }

    fn onToolResult(self: *Writer, tr: core.providers.ToolResult) !void {
        try self.closeAssistant(null, self.now());
        const name = self.callName(tr.id) orelse "";
        // A length-limited response produces explanatory tool results without
        // executing its held calls. Still include the results in the transcript.
        if (self.executable_calls) {
            try self.ensureToolStart(tr.id, name);
            try self.writeToolEnd(tr, name);
        }
        const bytes = try self.toolResultMessageBytes(tr, name, self.now());
        defer self.alloc.free(bytes);
        try self.writeMessage("message_start", bytes);
        try self.writeMessage("message_end", bytes);
        try self.rememberTurnResult(bytes);
        try self.rememberMessage(bytes);
    }

    fn onRetry(self: *Writer, ev: core.loop.RetryEv) !void {
        var obj = try Obj.init(self.alloc);
        defer obj.deinit();
        switch (ev) {
            .start => |st| {
                // A failed append can leave the terminal session event absent.
                try self.closeAssistant(null, self.now());
                try self.closeTurn();
                try obj.field("type", "auto_retry_start");
                try obj.field("attempt", st.attempt);
                try obj.field("maxAttempts", st.max_attempts);
                try obj.field("delayMs", st.delay_ms);
                try obj.field("errorMessage", st.error_message);
            },
            .end => |en| {
                if (en.canceled) self.observed_abort = true;
                try obj.field("type", "auto_retry_end");
                try obj.field("success", en.success);
                try obj.field("attempt", en.attempt);
                if (en.final_error) |text| try obj.field("finalError", text);
            },
        }
        const line = try obj.finish();
        defer self.alloc.free(line);
        try self.writeLine(line);
    }

    fn onCompaction(self: *Writer, ev: core.loop.CompactEv) !void {
        var obj = try Obj.init(self.alloc);
        defer obj.deinit();
        switch (ev) {
            .start => |reason| {
                try obj.field("type", "compaction_start");
                try obj.field("reason", @tagName(reason));
            },
            // pz's compaction sink carries no `result` (the summary, the kept entry id and the
            // token counts), so the record reports the outcome only.
            .end => |en| {
                try obj.field("type", "compaction_end");
                try obj.field("reason", @tagName(en.reason));
                if (en.error_message) |text| {
                    try obj.field("errorMessage", text);
                } else if (en.compacted) {
                    try obj.fieldRaw("result", "{}");
                }
                try obj.field("aborted", en.aborted);
                try obj.field("willRetry", en.will_retry);
            },
            .drop => return,
        }
        const line = try obj.finish();
        defer self.alloc.free(line);
        try self.writeLine(line);
    }

    /// `agent-session.js:689-690`: `agent_settled` closes the run with `aborted`, after the last
    /// `turn_end` and `agent_end`.
    /// A failed terminal append can bypass both the session stop and the
    /// ordinary settlement event. Only finish a run that is still open.
    pub fn finishFailedSave(self: *Writer) !void {
        if (!self.save_failed or !self.started or self.output_failed) return;
        if (self.assistant_open and self.last_stop == null) self.last_stop = .err;
        try self.onSettled(self.observed_abort or self.last_stop == .canceled);
    }

    fn onSettled(self: *Writer, aborted: bool) !void {
        if (aborted and self.assistant_open) self.last_stop = core.providers.StopReason.merge(self.last_stop, .canceled);
        try self.closeAssistant(null, self.now());
        try self.closeTurn();
        if (self.started) {
            var obj = try Obj.init(self.alloc);
            defer obj.deinit();
            try obj.field("type", "agent_end");
            try self.arrayField(&obj, "messages", self.run_messages.items);
            try obj.field("willRetry", false);
            const line = try obj.finish();
            defer self.alloc.free(line);
            try self.writeLine(line);
        }
        var obj = try Obj.init(self.alloc);
        defer obj.deinit();
        try obj.field("type", "agent_settled");
        try obj.field("aborted", aborted);
        const line = try obj.finish();
        defer self.alloc.free(line);
        try self.writeLine(line);
        self.clearRun();
    }

    // -----------------------------------------------------------------------
    // run/turn/message bookkeeping
    // -----------------------------------------------------------------------

    fn startAgent(self: *Writer) !void {
        if (self.started) return;
        self.started = true;
        try self.writeEvent("agent_start");
    }

    fn startTurn(self: *Writer) !void {
        if (self.turn_open) return;
        self.turn_open = true;
        try self.writeEvent("turn_start");
    }

    fn closeTurn(self: *Writer) !void {
        if (!self.turn_open) return;
        // A turn without an assistant message (`message_end` has not happened yet) is the turn
        // the next assistant message belongs to: keep it open.
        const message = self.turn_message orelse return;
        self.turn_open = false;
        var obj = try Obj.init(self.alloc);
        defer obj.deinit();
        try obj.field("type", "turn_end");
        try obj.fieldRaw("message", message);
        try self.arrayField(&obj, "toolResults", self.turn_results.items);
        const line = try obj.finish();
        defer self.alloc.free(line);
        try self.writeLine(line);
        self.alloc.free(message);
        self.turn_message = null;
        for (self.turn_results.items) |text| self.alloc.free(text);
        self.turn_results.clearRetainingCapacity();
        self.clearCalls();
    }

    fn ensureAssistant(self: *Writer) !void {
        if (self.assistant_open) return;
        try self.startAgent();
        // A turn whose assistant message already ended (a tool turn) closes before the next
        // assistant message starts (`agent-loop.js:185-190`).
        if (self.turn_message != null) {
            try self.closeTurn();
            try self.startTurn();
        }
        try self.startTurn();
        const bytes = try self.assistantBytes(null, self.now(), true);
        defer self.alloc.free(bytes);
        try self.writeMessage("message_start", bytes);
        self.assistant_open = true;
    }

    /// Close the open assistant message with Pi's authoritative message.
    fn terminalReason(self: *const Writer, snapshot: ?*const api.PiAssistant) core.providers.StopReason {
        if (snapshot) |snap| if (snap.stop_reason) |reason| return reason;
        return self.last_stop orelse .done;
    }

    fn closeAssistant(self: *Writer, snapshot: ?*const api.PiAssistant, ts: i64) !void {
        if (!self.assistant_open) return;
        self.assistant_open = false;
        try self.closeBlock();
        const bytes = try self.assistantBytes(snapshot, ts, false);
        defer self.alloc.free(bytes);
        try self.writeMessage("message_end", bytes);
        try self.rememberMessage(bytes);
        // The turn's assistant message, held for `turn_end`.
        const saved = try self.alloc.dupe(u8, bytes);
        if (self.turn_message) |old| self.alloc.free(old);
        self.turn_message = saved;
        // Pi executes the calls after the message ends (`agent-loop.js:380-410`), and pz
        // dispatches them after the terminal as well.
        // Held calls on a failed or incomplete assistant are never dispatched.
        const stop = self.terminalReason(snapshot);
        if (stop == .canceled) self.observed_abort = true;
        self.executable_calls = stop == .tool or stop == .done;
        for (self.blocks.items) |*b| b.deinit(self.alloc);
        self.blocks.clearRetainingCapacity();
        if (self.last_error) |text| self.alloc.free(text);
        self.last_error = null;
        self.last_stop = null;
        self.usage = null;
    }

    const Tail = struct { kind: BlockKind, index: usize, started: bool };
    const BlockKind = enum { text, thinking };

    fn appendChunk(self: *Writer, comptime kind: BlockKind, chunk: []const u8) !Tail {
        const tag = @tagName(kind);
        if (self.blocks.items.len != 0) {
            const last = &self.blocks.items[self.blocks.items.len - 1];
            if (std.mem.eql(u8, @tagName(last.*), tag)) {
                const list = &@field(last.*, tag);
                try list.appendSlice(self.alloc, chunk);
                return .{ .kind = kind, .index = self.blocks.items.len - 1, .started = false };
            }
        }
        var list: std.ArrayListUnmanaged(u8) = .empty;
        errdefer list.deinit(self.alloc);
        try list.appendSlice(self.alloc, chunk);
        try self.blocks.append(self.alloc, @unionInit(Block, tag, list));
        return .{ .kind = kind, .index = self.blocks.items.len - 1, .started = true };
    }

    /// End the block that is still receiving deltas (`text_end`/`thinking_end`).
    fn closeBlock(self: *Writer) !void {
        if (self.blocks.items.len == 0) return;
        const index = self.blocks.items.len - 1;
        switch (self.blocks.items[index]) {
            .text => |list| try self.writeBlockEnd("text_end", index, list.items),
            .thinking => |list| try self.writeBlockEnd("thinking_end", index, list.items),
            .tool_call => {},
        }
    }

    fn callName(self: *Writer, id: []const u8) ?[]const u8 {
        for (self.calls.items) |tc| if (std.mem.eql(u8, tc.id, id)) return tc.name;
        return null;
    }

    fn callArgs(self: *Writer, id: []const u8) ?[]const u8 {
        for (self.calls.items) |tc| if (std.mem.eql(u8, tc.id, id)) return tc.args;
        return null;
    }

    fn hasStarted(self: *Writer, id: []const u8) bool {
        for (self.started_calls.items) |seen| if (std.mem.eql(u8, seen, id)) return true;
        return false;
    }

    fn durationMs(self: *Writer, tr: core.providers.ToolResult) ?u64 {
        if (tr.duration_ms != 0) return tr.duration_ms;
        for (self.durations.items) |d| if (std.mem.eql(u8, d.id, tr.id)) return d.ms;
        return null;
    }

    fn rememberMessage(self: *Writer, bytes: []const u8) !void {
        try self.run_messages.ensureUnusedCapacity(self.alloc, 1);
        self.run_messages.appendAssumeCapacity(try self.alloc.dupe(u8, bytes));
    }

    fn rememberTurnResult(self: *Writer, bytes: []const u8) !void {
        try self.turn_results.ensureUnusedCapacity(self.alloc, 1);
        self.turn_results.appendAssumeCapacity(try self.alloc.dupe(u8, bytes));
    }

    fn now(self: *Writer) i64 {
        return self.clock();
    }

    // -----------------------------------------------------------------------
    // records
    // -----------------------------------------------------------------------

    fn writeLine(self: *Writer, line: []const u8) !void {
        errdefer self.output_failed = true;
        try self.out.writeAll(line);
        try self.out.writeAll("\n");
        try self.out.flush();
    }

    fn writeEvent(self: *Writer, typ: []const u8) !void {
        var obj = try Obj.init(self.alloc);
        defer obj.deinit();
        try obj.field("type", typ);
        const line = try obj.finish();
        defer self.alloc.free(line);
        try self.writeLine(line);
    }

    fn writeMessage(self: *Writer, typ: []const u8, message_json: []const u8) !void {
        var obj = try Obj.init(self.alloc);
        defer obj.deinit();
        try obj.field("type", typ);
        try obj.fieldRaw("message", message_json);
        const line = try obj.finish();
        defer self.alloc.free(line);
        try self.writeLine(line);
    }

    /// One `message_update`: the latest usage, then the delta-only assistant message event.
    fn writeUpdate(self: *Writer, build: anytype) !void {
        const usage = try self.usageBytes(self.usage);
        defer self.alloc.free(usage);
        var obj = try Obj.init(self.alloc);
        defer obj.deinit();
        try obj.field("type", "message_update");
        try obj.fieldRaw("usage", usage);
        try obj.open("assistantMessageEvent");
        try build.raw(&obj);
        const line = try obj.finish();
        defer self.alloc.free(line);
        try self.writeLine(line);
    }

    fn writeBlockEvent(self: *Writer, kind: BlockKind, index: usize, started: bool, chunk: []const u8) !void {
        const start_type = if (kind == .text) "text_start" else "thinking_start";
        const delta_type = if (kind == .text) "text_delta" else "thinking_delta";
        if (started) try self.writeIndexEvent(start_type, index);
        const delta = Delta{ .typ = delta_type, .index = index, .delta = chunk };
        try self.writeUpdate(delta);
    }

    fn writeBlockEnd(self: *Writer, typ: []const u8, index: usize, content: []const u8) !void {
        const ev = ContentEvent{ .typ = typ, .index = index, .content = content };
        try self.writeUpdate(ev);
    }

    fn writeIndexEvent(self: *Writer, typ: []const u8, index: usize) !void {
        const ev = IndexEvent{ .typ = typ, .index = index };
        try self.writeUpdate(ev);
    }

    fn writeToolCallStart(self: *Writer, index: usize, id: []const u8, name: []const u8) !void {
        const ev = ToolStartEvent{ .index = index, .id = id, .name = name };
        try self.writeUpdate(ev);
    }

    fn writeToolCallEnd(self: *Writer, index: usize, id: []const u8, name: []const u8, args: []const u8) !void {
        const arguments = try self.argsJson(args);
        defer self.alloc.free(arguments);
        var block = try Obj.init(self.alloc);
        defer block.deinit();
        try block.field("type", "toolCall");
        try block.field("id", id);
        try block.field("name", name);
        try block.fieldRaw("arguments", arguments);
        const call = try block.finish();
        defer self.alloc.free(call);
        const ev = ToolEndEvent{ .index = index, .call = call };
        try self.writeUpdate(ev);
    }

    // A proposed tool can still be refused at commit or canceled before
    // dispatch. Wait for a tool event or an executable result. Recover the
    // original name and arguments even when the runner resolves an alias.
    fn ensureToolStart(self: *Writer, id: []const u8, fallback_name: []const u8) !void {
        if (self.hasStarted(id)) return;
        try self.writeToolStart(id, self.callName(id) orelse fallback_name, self.callArgs(id) orelse "{}");
    }

    fn writeToolStart(self: *Writer, id: []const u8, name: []const u8, args: []const u8) !void {
        const arguments = try self.argsJson(args);
        defer self.alloc.free(arguments);
        var obj = try Obj.init(self.alloc);
        defer obj.deinit();
        try obj.field("type", "tool_execution_start");
        try obj.field("toolCallId", id);
        try obj.field("toolName", name);
        try obj.fieldRaw("args", arguments);
        const line = try obj.finish();
        defer self.alloc.free(line);
        try self.writeLine(line);
        try self.started_calls.ensureUnusedCapacity(self.alloc, 1);
        self.started_calls.appendAssumeCapacity(try self.alloc.dupe(u8, id));
    }

    fn writeToolUpdate(self: *Writer, id: []const u8, chunk: []const u8) !void {
        const name = self.callName(id) orelse "";
        const arguments = try self.argsJson(self.callArgs(id) orelse "{}");
        defer self.alloc.free(arguments);
        const partial = try self.resultObject(&.{}, chunk, null);
        defer self.alloc.free(partial);
        var obj = try Obj.init(self.alloc);
        defer obj.deinit();
        try obj.field("type", "tool_execution_update");
        try obj.field("toolCallId", id);
        try obj.field("toolName", name);
        try obj.fieldRaw("args", arguments);
        try obj.fieldRaw("partialResult", partial);
        const line = try obj.finish();
        defer self.alloc.free(line);
        try self.writeLine(line);
    }

    /// `tool_execution_update` for a tool's own `onUpdate` snapshot (`CM-9`): Pi's partial result is
    /// `{ content: [], details }` — a `codemode` script publishes `details: {calls: […]}` before the
    /// VM starts and after every nested call starts and ends (`execute.js:445-447,463-474`).
    fn writeToolDetailsUpdate(self: *Writer, id: []const u8, details_json: []const u8) !void {
        const name = self.callName(id) orelse "";
        const arguments = try self.argsJson(self.callArgs(id) orelse "{}");
        defer self.alloc.free(arguments);
        const details = try self.detailsJson(details_json);
        defer self.alloc.free(details);
        var partial = try Obj.init(self.alloc);
        defer partial.deinit();
        try partial.fieldRaw("content", "[]");
        try partial.fieldRaw("details", details);
        const partial_json = try partial.finish();
        defer self.alloc.free(partial_json);
        var obj = try Obj.init(self.alloc);
        defer obj.deinit();
        try obj.field("type", "tool_execution_update");
        try obj.field("toolCallId", id);
        try obj.field("toolName", name);
        try obj.fieldRaw("args", arguments);
        try obj.fieldRaw("partialResult", partial_json);
        const line = try obj.finish();
        defer self.alloc.free(line);
        try self.writeLine(line);
    }

    fn writeToolEnd(self: *Writer, tr: core.providers.ToolResult, name: []const u8) !void {
        // `result` is Pi's `AgentToolResult` (`{content, details}`): the tool's own `details` travel
        // with it (`agent-session.js:985-994`), which is how a codemode result's `calls` reach a
        // JSON client — and the row that renders from `details` rather than from a snapshot.
        const result = try self.resultObject(tr.images, tr.output, tr.details_json);
        defer self.alloc.free(result);
        var obj = try Obj.init(self.alloc);
        defer obj.deinit();
        try obj.field("type", "tool_execution_end");
        try obj.field("toolCallId", tr.id);
        try obj.field("toolName", name);
        try obj.fieldRaw("result", result);
        try obj.field("isError", tr.is_err);
        if (self.durationMs(tr)) |ms| try obj.field("durationMs", ms);
        const line = try obj.finish();
        defer self.alloc.free(line);
        try self.writeLine(line);
    }

    /// Pi's `AgentToolResult`: `{content: [...], details: {...}}`. `details_json` null is Pi's
    /// tool without `details` (`{}`).
    fn resultObject(self: *Writer, images: []const core.providers.ImagePart, text: []const u8, details_json: ?[]const u8) ![]u8 {
        const content = try self.textContent(text, images);
        defer self.alloc.free(content);
        const details = try self.detailsJson(details_json orelse "{}");
        defer self.alloc.free(details);
        var obj = try Obj.init(self.alloc);
        defer obj.deinit();
        try obj.fieldRaw("content", content);
        try obj.fieldRaw("details", details);
        return obj.finish();
    }

    fn textContent(self: *Writer, text: []const u8, images: []const core.providers.ImagePart) ![]u8 {
        var list = std.ArrayList([]const u8).empty;
        defer {
            for (list.items) |item| self.alloc.free(item);
            list.deinit(self.alloc);
        }
        try list.ensureUnusedCapacity(self.alloc, images.len + 1);
        list.appendAssumeCapacity(try self.textBlock(text));
        for (images) |image| list.appendAssumeCapacity(try self.imageBlock(image));
        return self.arrayJson(list.items);
    }

    fn arrayJson(self: *Writer, items: []const []const u8) ![]u8 {
        var buf: std.Io.Writer.Allocating = .init(self.alloc);
        errdefer buf.deinit();
        try buf.writer.writeAll("[");
        for (items, 0..) |item, i| {
            if (i != 0) try buf.writer.writeAll(",");
            try buf.writer.writeAll(item);
        }
        try buf.writer.writeAll("]");
        return buf.toOwnedSlice();
    }

    fn arrayField(self: *Writer, obj: *Obj, name: []const u8, items: []const []const u8) !void {
        const json = try self.arrayJson(items);
        defer self.alloc.free(json);
        try obj.fieldRaw(name, json);
    }

    fn textBlock(self: *Writer, text: []const u8) ![]u8 {
        var obj = try Obj.init(self.alloc);
        defer obj.deinit();
        try obj.field("type", "text");
        try obj.field("text", text);
        return obj.finish();
    }

    fn imageBlock(self: *Writer, image: core.providers.ImagePart) ![]u8 {
        var obj = try Obj.init(self.alloc);
        defer obj.deinit();
        try obj.field("type", "image");
        try obj.field("mimeType", image.mime_type);
        try obj.field("data", image.data);
        return obj.finish();
    }

    /// Pi's `Usage`: `{input, output, cacheRead, cacheWrite, totalTokens, cost}`.
    fn usageBytes(self: *Writer, usage: ?core.providers.Usage) ![]u8 {
        return self.usageBytesFor(usage, self.info.provider, self.info.model);
    }

    fn usageBytesFor(self: *Writer, usage: ?core.providers.Usage, provider: []const u8, model: []const u8) ![]u8 {
        const u = usage orelse core.providers.Usage{};
        var obj = try Obj.init(self.alloc);
        defer obj.deinit();
        try obj.field("input", u.in_tok);
        try obj.field("output", u.out_tok);
        try obj.field("cacheRead", u.cache_read);
        try obj.field("cacheWrite", u.cache_write);
        try obj.field("totalTokens", u.tot_tok);
        const cost = if (self.info.cost_for) |lookup| lookup(self.info.cost_context, provider, model) else null;
        if (cost) |price| {
            try obj.field("cost", try priceUsage(u, price));
        } else {
            try obj.fieldRaw("cost", "{\"input\":0,\"output\":0,\"cacheRead\":0,\"cacheWrite\":0,\"total\":0}");
        }
        return obj.finish();
    }

    fn argsJson(self: *Writer, text: []const u8) ![]u8 {
        if (text.len == 0) return self.alloc.dupe(u8, "{}");
        var parsed = std.json.parseFromSlice(std.json.Value, self.alloc, text, .{}) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return self.alloc.dupe(u8, "{}"),
        };
        defer parsed.deinit();
        return std.json.Stringify.valueAlloc(self.alloc, parsed.value, .{});
    }

    fn detailsJson(self: *Writer, text: []const u8) ![]u8 {
        return self.argsJson(text);
    }

    // -----------------------------------------------------------------------
    // messages
    // -----------------------------------------------------------------------

    fn userMessageBytes(self: *Writer, prompt: core.session.Event.Text, ts: i64) ![]u8 {
        var obj = try Obj.init(self.alloc);
        defer obj.deinit();
        try obj.field("role", "user");
        const images = prompt.images orelse &.{};
        if (images.len == 0) {
            try obj.field("content", prompt.text);
        } else {
            const content = try self.textContent(prompt.text, images);
            defer self.alloc.free(content);
            try obj.fieldRaw("content", content);
        }
        try obj.field("timestamp", ts);
        return obj.finish();
    }

    /// Pi's `AssistantMessage` (`docs/session-format.md:91`): `role, content, api, provider,
    /// model, usage, stopReason, errorMessage, timestamp`. `pending` is the partial message
    /// `message_start` carries (`stopReason: "pending"`, empty content).
    fn assistantBytes(self: *Writer, snapshot: ?*const api.PiAssistant, ts: i64, pending: bool) ![]u8 {
        var obj = try Obj.init(self.alloc);
        defer obj.deinit();
        try obj.field("role", "assistant");
        if (pending) {
            try obj.fieldRaw("content", "[]");
        } else if (snapshot) |snap| {
            const content = try self.contentFromSnapshot(snap.content);
            defer self.alloc.free(content);
            try obj.fieldRaw("content", content);
        } else {
            const content = try self.contentFromBlocks();
            defer self.alloc.free(content);
            try obj.fieldRaw("content", content);
        }
        const api_name = if (snapshot) |snap| snap.api else (self.info.api orelse "");
        if (api_name.len != 0) try obj.field("api", api_name);
        const provider = if (snapshot) |snap| snap.provider else self.info.provider;
        if (provider.len != 0) try obj.field("provider", provider);
        const model = if (snapshot) |snap| snap.model else self.info.model;
        if (model.len != 0) try obj.field("model", model);
        const usage = try self.usageBytesFor(if (snapshot) |snap| snap.usage else self.usage, provider, model);
        defer self.alloc.free(usage);
        try obj.fieldRaw("usage", usage);
        if (pending) {
            try obj.field("stopReason", "pending");
        } else {
            try obj.field("stopReason", stopReasonName(self.terminalReason(snapshot)));
            const message = if (snapshot) |snap| snap.error_message orelse self.last_error else self.last_error;
            if (message) |text| try obj.field("errorMessage", text);
        }
        try obj.field("timestamp", ts);
        return obj.finish();
    }

    fn contentFromSnapshot(self: *Writer, content: []const api.PiContent) ![]u8 {
        var list = std.ArrayList([]const u8).empty;
        defer {
            for (list.items) |item| self.alloc.free(item);
            list.deinit(self.alloc);
        }
        try list.ensureUnusedCapacity(self.alloc, content.len);
        for (content) |block| switch (block) {
            .text => |text| list.appendAssumeCapacity(try self.textBlock(text)),
            .thinking => |t| list.appendAssumeCapacity(try self.thinkingBlock(t.text, t.signature, t.redacted)),
            .tool_call => |tc| list.appendAssumeCapacity(try self.toolCallBlock(tc.call.id, tc.call.name, tc.call.args, tc.thought_signature)),
        };
        return self.arrayJson(list.items);
    }

    fn contentFromBlocks(self: *Writer) ![]u8 {
        var list = std.ArrayList([]const u8).empty;
        defer {
            for (list.items) |item| self.alloc.free(item);
            list.deinit(self.alloc);
        }
        try list.ensureUnusedCapacity(self.alloc, self.blocks.items.len);
        for (self.blocks.items) |block| switch (block) {
            .text => |text| list.appendAssumeCapacity(try self.textBlock(text.items)),
            .thinking => |t| list.appendAssumeCapacity(try self.thinkingBlock(t.items, null, null)),
            .tool_call => |tc| list.appendAssumeCapacity(try self.toolCallBlock(tc.id, tc.name, tc.args, null)),
        };
        return self.arrayJson(list.items);
    }

    fn thinkingBlock(self: *Writer, text: []const u8, signature: ?[]const u8, redacted: ?bool) ![]u8 {
        var obj = try Obj.init(self.alloc);
        defer obj.deinit();
        try obj.field("type", "thinking");
        try obj.field("thinking", text);
        if (signature) |s| try obj.field("thinkingSignature", s);
        if (redacted) |r| try obj.field("redacted", r);
        return obj.finish();
    }

    fn toolCallBlock(self: *Writer, id: []const u8, name: []const u8, args: []const u8, thought_signature: ?[]const u8) ![]u8 {
        const arguments = try self.argsJson(args);
        defer self.alloc.free(arguments);
        var obj = try Obj.init(self.alloc);
        defer obj.deinit();
        try obj.field("type", "toolCall");
        try obj.field("id", id);
        try obj.field("name", name);
        try obj.fieldRaw("arguments", arguments);
        if (thought_signature) |s| try obj.field("thoughtSignature", s);
        return obj.finish();
    }

    fn toolResultMessageBytes(self: *Writer, tr: core.providers.ToolResult, name: []const u8, ts: i64) ![]u8 {
        const content = try self.textContent(tr.output, tr.images);
        defer self.alloc.free(content);
        var obj = try Obj.init(self.alloc);
        defer obj.deinit();
        try obj.field("role", "toolResult");
        try obj.field("toolCallId", tr.id);
        try obj.field("toolName", name);
        try obj.fieldRaw("content", content);
        try obj.field("isError", tr.is_err);
        try obj.field("timestamp", ts);
        if (tr.details_json) |json| {
            const details = try self.detailsJson(json);
            defer self.alloc.free(details);
            try obj.fieldRaw("details", details);
        }
        return obj.finish();
    }
};

fn stopReasonName(reason: ?core.providers.StopReason) []const u8 {
    return switch (reason orelse .done) {
        .done => "stop",
        .max_out => "length",
        .tool => "toolUse",
        .canceled => "aborted",
        .err => "error",
    };
}

/// A JSON object built member by member, so the wire order is the order written here.
const Obj = struct {
    alloc: std.mem.Allocator,
    buf: std.Io.Writer.Allocating,
    count: usize = 0,

    fn init(alloc: std.mem.Allocator) !Obj {
        var obj = Obj{ .alloc = alloc, .buf = .init(alloc) };
        try obj.buf.writer.writeAll("{");
        return obj;
    }

    fn deinit(self: *Obj) void {
        self.buf.deinit();
    }

    fn open(self: *Obj, name: []const u8) !void {
        if (self.count != 0) try self.buf.writer.writeAll(",");
        self.count += 1;
        var js: std.json.Stringify = .{ .writer = &self.buf.writer, .options = .{} };
        try js.write(name);
        try self.buf.writer.writeAll(":");
    }

    fn field(self: *Obj, name: []const u8, value: anytype) !void {
        try self.open(name);
        var js: std.json.Stringify = .{ .writer = &self.buf.writer, .options = .{} };
        try js.write(value);
    }

    fn fieldRaw(self: *Obj, name: []const u8, json: []const u8) !void {
        try self.open(name);
        try self.buf.writer.writeAll(json);
    }

    fn finish(self: *Obj) ![]u8 {
        try self.buf.writer.writeAll("}");
        return self.buf.toOwnedSlice();
    }
};

/// The `message_update` builders: each writes one `assistantMessageEvent` object.
const IndexEvent = struct {
    typ: []const u8,
    index: usize,

    fn raw(self: IndexEvent, obj: *Obj) !void {
        var ev = try Obj.init(obj.alloc);
        defer ev.deinit();
        try ev.field("type", self.typ);
        try ev.field("contentIndex", self.index);
        const json = try ev.finish();
        defer obj.alloc.free(json);
        try obj.buf.writer.writeAll(json);
    }
};

const Delta = struct {
    typ: []const u8,
    index: usize,
    delta: []const u8,

    fn raw(self: Delta, obj: *Obj) !void {
        var ev = try Obj.init(obj.alloc);
        defer ev.deinit();
        try ev.field("type", self.typ);
        try ev.field("contentIndex", self.index);
        try ev.field("delta", self.delta);
        const json = try ev.finish();
        defer obj.alloc.free(json);
        try obj.buf.writer.writeAll(json);
    }
};

const ContentEvent = struct {
    typ: []const u8,
    index: usize,
    content: []const u8,

    fn raw(self: ContentEvent, obj: *Obj) !void {
        var ev = try Obj.init(obj.alloc);
        defer ev.deinit();
        try ev.field("type", self.typ);
        try ev.field("contentIndex", self.index);
        try ev.field("content", self.content);
        const json = try ev.finish();
        defer obj.alloc.free(json);
        try obj.buf.writer.writeAll(json);
    }
};

const ToolStartEvent = struct {
    index: usize,
    id: []const u8,
    name: []const u8,

    fn raw(self: ToolStartEvent, obj: *Obj) !void {
        var ev = try Obj.init(obj.alloc);
        defer ev.deinit();
        try ev.field("type", "toolcall_start");
        try ev.field("contentIndex", self.index);
        try ev.field("id", self.id);
        try ev.field("toolName", self.name);
        const json = try ev.finish();
        defer obj.alloc.free(json);
        try obj.buf.writer.writeAll(json);
    }
};

const ToolEndEvent = struct {
    index: usize,
    call: []const u8,

    fn raw(self: ToolEndEvent, obj: *Obj) !void {
        var ev = try Obj.init(obj.alloc);
        defer ev.deinit();
        try ev.field("type", "toolcall_end");
        try ev.field("contentIndex", self.index);
        try ev.fieldRaw("toolCall", self.call);
        const json = try ev.finish();
        defer obj.alloc.free(json);
        try obj.buf.writer.writeAll(json);
    }
};

// ---------------------------------------------------------------------------
// tests
// ---------------------------------------------------------------------------

const testing = std.testing;

/// The fixture's expectations, parsed the way a client would read the stream.
const Ref = struct {
    parsed: std.json.Parsed(std.json.Value),

    fn init(alloc: std.mem.Allocator) !Ref {
        return .{ .parsed = try std.json.parseFromSlice(std.json.Value, alloc, reference, .{}) };
    }

    fn deinit(self: *Ref) void {
        self.parsed.deinit();
    }

    fn at(self: Ref, key: []const u8) std.json.Value {
        return self.parsed.value.object.get(key) orelse @panic("fixture key missing");
    }

    fn strings(self: Ref, key: []const u8) []const std.json.Value {
        return self.at(key).array.items;
    }
};

fn lineObjects(alloc: std.mem.Allocator, written: []const u8) ![]std.json.Parsed(std.json.Value) {
    var lines = std.ArrayList(std.json.Parsed(std.json.Value)).empty;
    errdefer {
        for (lines.items) |*p| p.deinit();
        lines.deinit(alloc);
    }
    var it = std.mem.splitScalar(u8, written, '\n');
    while (it.next()) |line| {
        if (line.len == 0) continue;
        try lines.append(alloc, try std.json.parseFromSlice(std.json.Value, alloc, line, .{}));
    }
    return lines.toOwnedSlice(alloc);
}

fn freeLines(alloc: std.mem.Allocator, lines: []std.json.Parsed(std.json.Value)) void {
    for (lines) |*p| p.deinit();
    alloc.free(lines);
}

fn typeOf(line: std.json.Value) []const u8 {
    return line.object.get("type").?.string;
}

/// The record types with runs of the same type collapsed: a text block emits
/// `message_update` once per `text_start`/`text_delta`/`text_end`, and the fixture names
/// the record once.
fn collapsedTypes(alloc: std.mem.Allocator, lines: []const std.json.Parsed(std.json.Value)) ![][]const u8 {
    var out = std.ArrayList([]const u8).empty;
    errdefer out.deinit(alloc);
    for (lines) |line| {
        const typ = typeOf(line.value);
        if (out.items.len != 0 and std.mem.eql(u8, out.items[out.items.len - 1], typ)) continue;
        try out.append(alloc, typ);
    }
    return out.toOwnedSlice(alloc);
}

fn expectTypes(got: []const []const u8, want: []const std.json.Value) !void {
    try testing.expectEqual(want.len, got.len);
    for (want, got) |w, g| try testing.expectEqualStrings(w.string, g);
}

/// The fixture's field order for one record, or for a message kind.
fn expectFieldOrder(alloc: std.mem.Allocator, line: []const u8, want: []const std.json.Value) !void {
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, line, .{});
    defer parsed.deinit();
    try expectValueFieldOrder(parsed.value, want);
}

/// The members of one JSON object, in wire order (`std.json.ObjectMap` keeps insertion order).
fn expectValueFieldOrder(value: std.json.Value, want: []const std.json.Value) !void {
    const keys = value.object.keys();
    try testing.expectEqual(want.len, keys.len);
    for (want, keys) |w, k| try testing.expectEqualStrings(w.string, k);
}

/// The `message` of the first record of `typ` whose role is `role`.
fn messageOf(lines: []const std.json.Parsed(std.json.Value), typ: []const u8, role: []const u8) ?std.json.Value {
    for (lines) |line| {
        if (!std.mem.eql(u8, typeOf(line.value), typ)) continue;
        const message = line.value.object.get("message") orelse continue;
        const got = message.object.get("role") orelse continue;
        if (got == .string and std.mem.eql(u8, got.string, role)) return message;
    }
    return null;
}

test "PI140-P53-json-events unit: a text run is Pi's record sequence with Pi's field order" {
    const alloc = testing.allocator;
    var ref = try Ref.init(alloc);
    defer ref.deinit();

    var buf: std.Io.Writer.Allocating = .init(alloc);
    defer buf.deinit();
    var w = Writer.init(alloc, &buf.writer, .{
        .header = .{ .id = "c05a", .timestamp = "2026-11-02T00:00:00.000Z", .cwd = "/w" },
        .api = "openai-completions",
        .provider = "p",
        .model = "m",
    });
    defer w.deinit();
    w.clock = struct {
        fn now() i64 {
            return 5000;
        }
    }.now;
    try w.begin();

    try w.push(.{ .session = .{ .at_ms = 1000, .data = .{ .prompt = .{ .text = "hi" } } } });
    try w.push(.{ .provider = .{ .text = "Hel" } });
    try w.push(.{ .provider = .{ .text = "lo" } });
    try w.push(.{ .provider = .{ .usage = .{ .in_tok = 3, .out_tok = 1, .tot_tok = 4 } } });
    try w.push(.{ .provider = .{ .stop = .{ .reason = .done } } });
    const content = [_]api.PiContent{.{ .text = "Hello" }};
    const snapshot: api.PiAssistant = .{
        .api = "openai-completions",
        .provider = "p",
        .model = "m",
        .content = &content,
        .stop_reason = .done,
        .usage = .{ .in_tok = 3, .out_tok = 1, .tot_tok = 4 },
    };
    try w.push(.{ .session = .{ .at_ms = 2000, .data = .{ .stop = .{ .reason = .done } }, .pi_assistant = &snapshot } });
    try w.push(.{ .agent_settled = .{ .aborted = false } });

    const written = buf.written();
    const lines = try lineObjects(alloc, written);
    defer freeLines(alloc, lines);

    // The record sequence of a one-turn run, from the fixture.
    const collapsed = try collapsedTypes(alloc, lines);
    defer alloc.free(collapsed);
    try expectTypes(collapsed, ref.strings("record_sequence_text_run"));
    try testing.expectEqual(ref.strings("record_sequence_text_run").len, collapsed.len);

    // The header is the fixture's header record, field for field.
    const header_order = ref.at("header_record").object.get("field_order").?.array.items;
    try expectFieldOrder(alloc, written[0..std.mem.indexOfScalar(u8, written, '\n').?], header_order);
    try testing.expectEqualStrings(
        "{\"type\":\"session\",\"version\":3,\"id\":\"c05a\",\"timestamp\":\"2026-11-02T00:00:00.000Z\",\"cwd\":\"/w\"}",
        written[0..std.mem.indexOfScalar(u8, written, '\n').?],
    );

    const field_order = ref.at("record_field_order").object;
    for (lines) |line| {
        const typ = typeOf(line.value);
        const want = field_order.get(typ) orelse continue;
        const keys = line.value.object.keys();
        try testing.expectEqual(want.array.items.len, keys.len);
        for (want.array.items, keys) |w_key, key| try testing.expectEqualStrings(w_key.string, key);
    }

    // The events the fixture names exactly.
    var saw_agent_start = false;
    var saw_settled = false;
    var saw_turn_end = false;
    for (lines) |line| {
        if (std.mem.eql(u8, typeOf(line.value), "agent_start")) {
            saw_agent_start = true;
            try testing.expect(std.mem.indexOf(u8, written, "{\"type\":\"agent_start\"}\n") != null);
        }
        if (std.mem.eql(u8, typeOf(line.value), "agent_settled")) {
            saw_settled = true;
            try testing.expect(line.value.object.get("aborted").? == .bool);
            try testing.expectEqual(false, line.value.object.get("aborted").?.bool);
        }
        if (std.mem.eql(u8, typeOf(line.value), "turn_end")) {
            saw_turn_end = true;
            const results = line.value.object.get("toolResults").?;
            try testing.expectEqual(@as(usize, 0), results.array.items.len);
        }
        if (std.mem.eql(u8, typeOf(line.value), "agent_end")) {
            try testing.expectEqual(false, line.value.object.get("willRetry").?.bool);
            try testing.expectEqual(@as(usize, 2), line.value.object.get("messages").?.array.items.len);
        }
    }
    try testing.expect(saw_agent_start and saw_settled and saw_turn_end);

    // The text delta is Pi's wire shape: delta only, no cumulative message, no partial. The
    // usage is the latest cumulative one the provider reported, which is still zero here.
    const delta = "{\"type\":\"message_update\",\"usage\":{\"input\":0,\"output\":0,\"cacheRead\":0,\"cacheWrite\":0,\"totalTokens\":0,\"cost\":{\"input\":0,\"output\":0,\"cacheRead\":0,\"cacheWrite\":0,\"total\":0}},\"assistantMessageEvent\":{\"type\":\"text_delta\",\"contentIndex\":0,\"delta\":\"lo\"}}";
    try testing.expect(std.mem.indexOf(u8, written, delta) != null);
    // The usage reaches the stream after the provider reports it (`docs/json.md`: the top-level
    // usage "can remain zero until completion").
    const complete = "{\"type\":\"message_update\",\"usage\":{\"input\":3,\"output\":1,\"cacheRead\":0,\"cacheWrite\":0,\"totalTokens\":4,\"cost\":{\"input\":0,\"output\":0,\"cacheRead\":0,\"cacheWrite\":0,\"total\":0}},\"assistantMessageEvent\":{\"type\":\"text_end\",\"contentIndex\":0,\"content\":\"Hello\"}}";
    try testing.expect(std.mem.indexOf(u8, written, complete) != null);

    // message_end is the authoritative message, in the fixture's message field order.
    const assistant_order = ref.at("message_field_order").object.get("assistant").?.array.items;
    try expectValueFieldOrder(messageOf(lines, "message_end", "assistant").?, assistant_order);
    const user_order = ref.at("message_field_order").object.get("user").?.array.items;
    try expectValueFieldOrder(messageOf(lines, "message_end", "user").?, user_order);

    // A JsonSink face: the same writer behind the loop's mode sink vtable.
    try testing.expect(@intFromPtr(w.mode_sink.vt.push) != 0);
}

test "PI140-P53-json-events unit: a tool turn emits the tool lifecycle and the toolResult message" {
    const alloc = testing.allocator;
    var ref = try Ref.init(alloc);
    defer ref.deinit();

    var buf: std.Io.Writer.Allocating = .init(alloc);
    defer buf.deinit();
    var w = Writer.init(alloc, &buf.writer, .{
        .header = .{ .id = "c05a", .timestamp = "2026-11-02T00:00:00.000Z", .cwd = "/w" },
        .api = "openai-completions",
        .provider = "p",
        .model = "m",
    });
    defer w.deinit();
    w.clock = struct {
        fn now() i64 {
            return 5000;
        }
    }.now;
    try w.begin();

    try w.push(.{ .session = .{ .at_ms = 1000, .data = .{ .prompt = .{ .text = "hi" } } } });
    try w.push(.{ .provider = .{ .text = "Reading." } });
    try w.push(.{ .provider = .{ .tool_call = .{ .id = "call-1", .name = "read", .args = "{\"path\":\"a.txt\"}" } } });
    const content = [_]api.PiContent{
        .{ .text = "Reading." },
        .{ .tool_call = .{ .call = .{ .id = "call-1", .name = "read", .args = "{\"path\":\"a.txt\"}" } } },
    };
    const snapshot: api.PiAssistant = .{
        .api = "openai-completions",
        .provider = "p",
        .model = "m",
        .content = &content,
        .stop_reason = .tool,
    };
    try w.push(.{ .session = .{ .at_ms = 2000, .data = .{ .stop = .{ .reason = .tool } }, .pi_assistant = &snapshot } });
    // The tool runtime's finish event carries Pi's durationMs.
    try w.push(.{ .tool = .{ .finish = .{
        .call_id = "call-1",
        .started_at_ms = 2000,
        .ended_at_ms = 2012,
        .out = &.{},
        .final = .{ .ok = .{} },
        .duration_ms = 12,
    } } });
    try w.push(.{ .provider = .{ .tool_result = .{ .id = "call-1", .output = "A", .duration_ms = 12, .details_json = "{\"width\":1}" } } });
    try w.push(.{ .provider = .{ .text = "Done." } });
    const content2 = [_]api.PiContent{.{ .text = "Done." }};
    const snapshot2: api.PiAssistant = .{
        .api = "openai-completions",
        .provider = "p",
        .model = "m",
        .content = &content2,
        .stop_reason = .done,
    };
    try w.push(.{ .session = .{ .at_ms = 3000, .data = .{ .stop = .{ .reason = .done } }, .pi_assistant = &snapshot2 } });
    try w.push(.{ .agent_settled = .{ .aborted = true } });

    const written = buf.written();
    const lines = try lineObjects(alloc, written);
    defer freeLines(alloc, lines);
    const collapsed = try collapsedTypes(alloc, lines);
    defer alloc.free(collapsed);
    const want = ref.strings("record_sequence_tool_run");
    try testing.expectEqual(want.len, collapsed.len);
    for (want, collapsed) |w_type, got| try testing.expectEqualStrings(w_type.string, got);

    // Pi's tool lifecycle records, field for field.
    const start = "{\"type\":\"tool_execution_start\",\"toolCallId\":\"call-1\",\"toolName\":\"read\",\"args\":{\"path\":\"a.txt\"}}";
    try testing.expect(std.mem.indexOf(u8, written, start) != null);
    // Pi's `tool_execution_end` carries the tool's own result object, `details` included
    // (`agent-loop.js:652-661`: `result: finalized.result`), so the row that renders from the
    // details — a codemode result's `calls` — reaches a JSON client.
    const end = "{\"type\":\"tool_execution_end\",\"toolCallId\":\"call-1\",\"toolName\":\"read\",\"result\":{\"content\":[{\"type\":\"text\",\"text\":\"A\"}],\"details\":{\"width\":1}},\"isError\":false,\"durationMs\":12}";
    try testing.expect(std.mem.indexOf(u8, written, end) != null);
    // The toolResult message mirror, in the fixture's field order.
    const tool_order = ref.at("message_field_order").object.get("toolResult").?.array.items;
    const tool_message = messageOf(lines, "message_end", "toolResult") orelse return error.TestUnexpectedResult;
    try expectValueFieldOrder(tool_message, tool_order);
    try testing.expectEqualStrings("read", tool_message.object.get("toolName").?.string);
    // turn_end names the assistant message and carries the tool results.
    const turn_end_at = std.mem.indexOf(u8, written, "{\"type\":\"turn_end\",\"message\":{\"role\":\"assistant\"").?;
    try testing.expect(std.mem.indexOf(u8, written[turn_end_at..], "},\"toolResults\":[{\"role\":\"toolResult\"") != null);
    // agent_settled says the run was aborted.
    const settled = try std.fmt.allocPrint(alloc, "{{\"type\":\"agent_settled\",\"{s}\":true}}", .{ref.at("agent_settled_aborted_key").string});
    defer alloc.free(settled);
    try testing.expect(std.mem.indexOf(u8, written, settled) != null);
}

test "P20 JSON usage: configured model prices charge input output and cache separately" {
    const Prices = struct {
        fn get(_: ?*const anyopaque, provider: []const u8, model: []const u8) ?core.providers.models_json.Cost {
            if (!std.mem.eql(u8, provider, "priced") or !std.mem.eql(u8, model, "m1")) return null;
            return .{ .rates = .{ .input = 2, .output = 10, .cache_read = 0.5, .cache_write = 3.75 } };
        }
    };
    var output: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer output.deinit();
    var writer = Writer.init(std.testing.allocator, &output.writer, .{ .provider = "priced", .model = "m1", .cost_for = Prices.get });
    defer writer.deinit();
    const raw = try writer.usageBytes(.{ .in_tok = 1000, .out_tok = 200, .cache_read = 100, .cache_write = 50, .tot_tok = 1350 });
    defer std.testing.allocator.free(raw);
    const Report = struct {
        input: u64,
        output: u64,
        cacheRead: u64,
        cacheWrite: u64,
        totalTokens: u64,
        cost: struct { input: f64, output: f64, cacheRead: f64, cacheWrite: f64, total: f64 },
    };
    var parsed = try std.json.parseFromSlice(Report, std.testing.allocator, raw, .{});
    defer parsed.deinit();
    const c = parsed.value.cost;
    try std.testing.expectApproxEqAbs(@as(f64, 0.002), c.input, 1e-12);
    try std.testing.expectApproxEqAbs(@as(f64, 0.002), c.output, 1e-12);
    try std.testing.expectApproxEqAbs(@as(f64, 0.00005), c.cacheRead, 1e-12);
    try std.testing.expectApproxEqAbs(@as(f64, 0.0001875), c.cacheWrite, 1e-12);
    try std.testing.expectApproxEqAbs(@as(f64, 0.0042375), c.total, 1e-12);
    try std.testing.expectEqual(@as(u64, 1350), parsed.value.totalTokens);
}

test "P20 JSON usage: completed messages price their actual model and its input tier" {
    const Prices = struct {
        fn get(_: ?*const anyopaque, provider: []const u8, model: []const u8) ?core.providers.models_json.Cost {
            if (!std.mem.eql(u8, provider, "priced")) return null;
            if (std.mem.eql(u8, model, "old")) return .{ .rates = .{ .input = 1 } };
            if (std.mem.eql(u8, model, "new")) return .{ .rates = .{ .input = 2 }, .tiers = &.{.{ .input_tokens_above = 999, .rates = .{ .input = 4 } }} };
            return null;
        }
    };
    var output: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer output.deinit();
    var writer = Writer.init(std.testing.allocator, &output.writer, .{ .provider = "priced", .model = "old", .cost_for = Prices.get });
    defer writer.deinit();
    const snapshot: api.PiAssistant = .{
        .api = "openai-completions",
        .provider = "priced",
        .model = "new",
        .content = &.{},
        .stop_reason = .done,
        .usage = .{ .in_tok = 1000 },
    };
    const raw = try writer.assistantBytes(&snapshot, 1, false);
    defer std.testing.allocator.free(raw);
    const Priced = struct { usage: struct { cost: struct { input: f64, total: f64 } } };
    var parsed = try std.json.parseFromSlice(Priced, std.testing.allocator, raw, .{ .ignore_unknown_fields = true });
    defer parsed.deinit();
    try std.testing.expectApproxEqAbs(@as(f64, 0.004), parsed.value.usage.cost.input, 1e-12);
    try std.testing.expectApproxEqAbs(@as(f64, 0.004), parsed.value.usage.cost.total, 1e-12);
}

test "P20 JSON usage: invalid model prices fail the record instead of emitting an invalid cost" {
    const Prices = struct {
        fn get(_: ?*const anyopaque, _: []const u8, _: []const u8) ?core.providers.models_json.Cost {
            return .{ .rates = .{ .input = std.math.nan(f64) } };
        }
    };
    var output: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer output.deinit();
    var writer = Writer.init(std.testing.allocator, &output.writer, .{ .cost_for = Prices.get });
    defer writer.deinit();
    try std.testing.expectError(error.InvalidModelCost, writer.usageBytes(.{ .in_tok = 1 }));
}

test "PZZ JSON terminal errors reach message, turn and agent records even before the first delta" {
    for ([_]bool{ false, true }) |partial| {
        const alloc = testing.allocator;
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        var w = Writer.init(alloc, &out.writer, .{});
        defer w.deinit();
        try w.push(.{ .session = .{ .at_ms = 11, .data = .{ .prompt = .{ .text = "hi" } } } });
        if (partial) try w.push(.{ .provider = .{ .text = "kept" } });
        const text = "Request timed out. Retry or increase retry.provider.timeoutMs.";
        try w.push(.{ .provider = .{ .err = text } });
        try w.push(.{ .provider = .{ .stop = .{ .reason = .err } } });
        try w.push(.{ .session = .{ .at_ms = 22, .data = .{ .stop = .{ .reason = .err } } } });
        try w.push(.{ .agent_settled = .{ .aborted = false } });
        const lines = try lineObjects(alloc, out.written());
        defer freeLines(alloc, lines);
        const pending = messageOf(lines, "message_start", "assistant") orelse return error.MissingAssistant;
        try testing.expectEqualStrings("pending", pending.object.get("stopReason").?.string);
        const terminal = messageOf(lines, "message_end", "assistant") orelse return error.MissingTerminal;
        var turns: usize = 0;
        var agents: usize = 0;
        for (lines) |line| {
            const typ = typeOf(line.value);
            if (std.mem.eql(u8, typ, "turn_end")) {
                turns += 1;
                try testing.expectEqualStrings(text, line.value.object.get("message").?.object.get("errorMessage").?.string);
            }
            if (std.mem.eql(u8, typ, "agent_end")) {
                agents += 1;
                const msgs = line.value.object.get("messages").?.array.items;
                try testing.expectEqual(@as(usize, 2), msgs.len);
                try testing.expectEqualStrings(text, msgs[1].object.get("errorMessage").?.string);
            }
        }
        try testing.expectEqual(@as(usize, 1), turns);
        try testing.expectEqual(@as(usize, 1), agents);
        try testing.expectEqualStrings("error", terminal.object.get("stopReason").?.string);
        try testing.expectEqualStrings(text, terminal.object.get("errorMessage").?.string);
        const blocks = terminal.object.get("content").?.array.items;
        try testing.expectEqual(@as(usize, @intFromBool(partial)), blocks.len);
        if (partial) try testing.expectEqualStrings("kept", blocks[0].object.get("text").?.string);
        try testing.expectEqualStrings("agent_settled", typeOf(lines[lines.len - 1].value));
    }
}

test "PZZ JSON terminal fallback preserves stop reason even when the session append failed" {
    const alloc = testing.allocator;
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    var w = Writer.init(alloc, &out.writer, .{});
    defer w.deinit();
    for ([_]core.providers.StopReason{ .canceled, .max_out, .tool, .done }, [_][]const u8{ "aborted", "length", "toolUse", "stop" }) |reason, label| {
        const begin = out.written().len;
        try w.push(.{ .session = .{ .at_ms = 1, .data = .{ .prompt = .{ .text = "go" } } } });
        if (reason != .canceled) try w.push(.{ .provider = .{ .text = "answer" } });
        try w.push(.{ .provider = .{ .stop = .{ .reason = reason } } });
        try w.push(.{ .session_write_err = "DiskFull" });
        try w.push(.{ .agent_settled = .{ .aborted = reason == .canceled } });
        const lines = try lineObjects(alloc, out.written()[begin..]);
        defer freeLines(alloc, lines);
        const terminal = messageOf(lines, "message_end", "assistant") orelse return error.MissingTerminal;
        try testing.expectEqualStrings(label, terminal.object.get("stopReason").?.string);
        try testing.expect(terminal.object.get("errorMessage") == null);
        var warnings: usize = 0;
        for (lines) |line| if (std.mem.eql(u8, typeOf(line.value), "session_write_err")) {
            try testing.expectEqualStrings("DiskFull", line.value.object.get("event").?.string);
            warnings += 1;
        };
        try testing.expectEqual(@as(usize, 1), warnings);
    }
}

test "PZZ JSON terminal failed save is visible without inventing an assistant turn" {
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var writer = Writer.init(testing.allocator, &out.writer, .{});
    defer writer.deinit();
    try writer.push(.{ .session_write_err = "AccessDenied" });
    try testing.expectEqualStrings("{\"type\":\"session_write_err\",\"event\":\"AccessDenied\"}\n", out.written());
    try testing.expect(!writer.started);
}

test "PZZ JSON terminal rejects phantom tool starts on an interrupted response" {
    const alloc = testing.allocator;
    inline for (.{ .err, .canceled, .max_out }) |reason| {
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        var w = Writer.init(alloc, &out.writer, .{});
        defer w.deinit();
        try w.push(.{ .session = .{ .at_ms = 1, .data = .{ .prompt = .{ .text = "check" } } } });
        try w.push(.{ .provider = .{ .tool_call = .{ .id = "held", .name = "read", .args = "{}" } } });
        try w.push(.{ .provider = .{ .stop = .{ .reason = reason } } });
        try w.push(.{ .session = .{ .at_ms = 2, .data = .{ .stop = .{ .reason = reason } } } });
        // The loop returns a synthetic result to explain why a length-limited
        // tool call was rejected, even though no tool executed.
        if (reason == .max_out) try w.push(.{ .provider = .{ .tool_result = .{ .id = "held", .output = "arguments truncated", .is_err = true } } });
        try w.push(.{ .agent_settled = .{ .aborted = reason == .canceled } });
        const lines = try lineObjects(alloc, out.written());
        defer freeLines(alloc, lines);
        try testing.expect(messageOf(lines, "message_end", "assistant") != null);
        var results: usize = 0;
        for (lines) |line| {
            try testing.expect(!std.mem.startsWith(u8, typeOf(line.value), "tool_execution_"));
            if (std.mem.eql(u8, typeOf(line.value), "turn_end")) results += line.value.object.get("toolResults").?.array.items.len;
        }
        try testing.expectEqual(@as(usize, @intFromBool(reason == .max_out)), results);
        if (reason == .max_out) {
            const kept = messageOf(lines, "message_end", "toolResult") orelse return error.MissingToolResult;
            try testing.expect(kept.object.get("isError").?.bool);
            try testing.expectEqualStrings("held", kept.object.get("toolCallId").?.string);
        }
    }
}

test "PZZ JSON terminal closes a failed attempt before a successful retry" {
    const alloc = testing.allocator;
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    var w = Writer.init(alloc, &out.writer, .{});
    defer w.deinit();
    try w.push(.{ .session = .{ .at_ms = 1, .data = .{ .prompt = .{ .text = "try" } } } });
    try w.push(.{ .provider = .{ .err = "reader stalled" } });
    try w.push(.{ .provider = .{ .stop = .{ .reason = .err } } });
    try w.push(.{ .session = .{ .at_ms = 2, .data = .{ .stop = .{ .reason = .err } } } });
    try w.push(.{ .retry = .{ .start = .{ .attempt = 1, .max_attempts = 1, .delay_ms = 5, .error_message = "reader stalled" } } });
    try w.push(.{ .provider = .{ .text = "ok" } });
    try w.push(.{ .provider = .{ .stop = .{ .reason = .done } } });
    try w.push(.{ .session = .{ .at_ms = 3, .data = .{ .stop = .{ .reason = .done } } } });
    try w.push(.{ .agent_settled = .{ .aborted = false } });
    const lines = try lineObjects(alloc, out.written());
    defer freeLines(alloc, lines);
    var count: usize = 0;
    for (lines) |line| {
        if (std.mem.eql(u8, typeOf(line.value), "auto_retry_start")) try testing.expectEqual(@as(usize, 1), count);
        if (!std.mem.eql(u8, typeOf(line.value), "turn_end")) continue;
        const msg = line.value.object.get("message").?.object;
        if (count == 0) {
            try testing.expectEqualStrings("error", msg.get("stopReason").?.string);
            try testing.expectEqualStrings("reader stalled", msg.get("errorMessage").?.string);
        } else {
            try testing.expectEqualStrings("stop", msg.get("stopReason").?.string);
            try testing.expect(msg.get("errorMessage") == null);
        }
        count += 1;
    }
    try testing.expectEqual(@as(usize, 2), count);
}

test "PZZ JSON terminal scopes repeated tool IDs to their own turn" {
    const alloc = testing.allocator;
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    var w = Writer.init(alloc, &out.writer, .{});
    defer w.deinit();
    try w.push(.{ .session = .{ .at_ms = 1, .data = .{ .prompt = .{ .text = "check" } } } });
    try w.push(.{ .provider = .{ .tool_call = .{ .id = "same", .name = "old", .args = "{}" } } });
    try w.push(.{ .provider = .{ .stop = .{ .reason = .err } } });
    try w.push(.{ .session = .{ .at_ms = 2, .data = .{ .stop = .{ .reason = .err } } } });
    try w.push(.{ .retry = .{ .start = .{ .attempt = 1, .max_attempts = 1, .delay_ms = 5, .error_message = "transient" } } });
    const begin = out.written().len;
    for ([_][]const u8{ "read", "list" }) |name| {
        try w.push(.{ .provider = .{ .tool_call = .{ .id = "same", .name = name, .args = "{}" } } });
        try w.push(.{ .provider = .{ .stop = .{ .reason = .tool } } });
        try w.push(.{ .session = .{ .at_ms = 4, .data = .{ .stop = .{ .reason = .tool } } } });
        try w.push(.{ .provider = .{ .tool_result = .{ .id = "same", .output = "ok" } } });
    }
    try w.push(.{ .agent_settled = .{ .aborted = false } });
    const lines = try lineObjects(alloc, out.written()[begin..]);
    defer freeLines(alloc, lines);
    var starts: usize = 0;
    var ends: usize = 0;
    for (lines) |line| {
        const typ = typeOf(line.value);
        if (std.mem.eql(u8, typ, "tool_execution_start")) starts += 1;
        if (std.mem.eql(u8, typ, "tool_execution_end")) {
            try testing.expectEqualStrings(if (ends == 0) "read" else "list", line.value.object.get("toolName").?.string);
            ends += 1;
        }
    }
    try testing.expectEqual(@as(usize, 2), starts);
    try testing.expectEqual(@as(usize, 2), ends);
}

fn toolStreamAllocations(alloc: std.mem.Allocator) !void {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    var w = Writer.init(alloc, &out.writer, .{});
    defer w.deinit();
    w.clock = struct {
        fn now() i64 {
            return 3;
        }
    }.now;
    try w.push(.{ .session = .{ .at_ms = 1, .data = .{ .prompt = .{ .text = "check" } } } });
    try w.push(.{ .provider = .{ .tool_call = .{ .id = "first", .name = "read", .args = "{\"path\":\"x\"}" } } });
    try w.push(.{ .provider = .{ .stop = .{ .reason = .tool } } });
    try w.push(.{ .session = .{ .at_ms = 2, .data = .{ .stop = .{ .reason = .tool } } } });
    try w.push(.{ .tool = .{ .finish = .{
        .call_id = "first",
        .started_at_ms = 3,
        .ended_at_ms = 9,
        .out = &.{},
        .final = .{ .ok = .{} },
        .duration_ms = 6,
    } } });
    try w.push(.{ .provider = .{ .tool_result = .{ .id = "first", .output = "ok" } } });
    try w.push(.{ .provider = .{ .text = "answer" } });
    try w.push(.{ .provider = .{ .err = "timed out" } });
    try w.push(.{ .session_write_err = "DiskFull" });
    try w.finishFailedSave();
}

test "PZZ JSON terminal releases tool and partial reply data at every allocation failure" {
    var fixed = @import("../core/no_grow.zig").NoGrow.init(testing.allocator);
    try testing.checkAllAllocationFailures(fixed.allocator(), struct {
        fn run(alloc: std.mem.Allocator) !void {
            // The sole output device in this fixture is an allocating writer.
            toolStreamAllocations(alloc) catch |err| switch (err) {
                error.WriteFailed => return error.OutOfMemory,
                else => return err,
            };
        }
    }.run, .{});
}

test "PZZ JSON terminal abort between calls only reports the dispatched tool" {
    const alloc = testing.allocator;
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    var w = Writer.init(alloc, &out.writer, .{});
    defer w.deinit();
    try w.push(.{ .session = .{ .at_ms = 1, .data = .{ .prompt = .{ .text = "check" } } } });
    try w.push(.{ .provider = .{ .tool_call = .{ .id = "first", .name = "read_alias", .args = "{\"path\":\"x\"}" } } });
    try w.push(.{ .provider = .{ .tool_call = .{ .id = "second", .name = "read", .args = "{}" } } });
    try w.push(.{ .provider = .{ .stop = .{ .reason = .tool } } });
    try w.push(.{ .session = .{ .at_ms = 2, .data = .{ .stop = .{ .reason = .tool } } } });
    try testing.expect(std.mem.indexOf(u8, out.written(), "tool_execution_") == null);
    try w.push(.{ .tool = .{ .start = .{
        .call = .{ .id = "first", .kind = .read, .args = .{ .read = .{ .path = "x" } }, .src = .model, .at_ms = 3 },
        .at_ms = 3,
    } } });
    try testing.expect(std.mem.indexOf(u8, out.written(), "tool_execution_start") != null);
    try w.push(.{ .provider = .{ .tool_result = .{ .id = "first", .output = "ok" } } });
    try w.push(.{ .agent_settled = .{ .aborted = true } });

    const lines = try lineObjects(alloc, out.written());
    defer freeLines(alloc, lines);
    var starts: usize = 0;
    var ends: usize = 0;
    for (lines) |line| {
        const typ = typeOf(line.value);
        if (!std.mem.startsWith(u8, typ, "tool_execution_")) continue;
        const obj = line.value.object;
        try testing.expectEqualStrings("first", obj.get("toolCallId").?.string);
        try testing.expectEqualStrings("read_alias", obj.get("toolName").?.string);
        if (std.mem.eql(u8, typ, "tool_execution_start")) {
            starts += 1;
            try testing.expectEqualStrings("x", obj.get("args").?.object.get("path").?.string);
        }
        if (std.mem.eql(u8, typ, "tool_execution_end")) ends += 1;
    }
    try testing.expectEqual(@as(usize, 1), starts);
    try testing.expectEqual(@as(usize, 1), ends);
}

test "PZZ JSON terminal a failed tool commit cannot announce dispatch on settlement" {
    const alloc = testing.allocator;
    inline for (.{ .tool, .done }) |reason| {
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        var w = Writer.init(alloc, &out.writer, .{});
        defer w.deinit();
        try w.push(.{ .session = .{ .at_ms = 1, .data = .{ .prompt = .{ .text = "check" } } } });
        try w.push(.{ .provider = .{ .tool_call = .{ .id = "held", .name = "read", .args = "{}" } } });
        try w.push(.{ .provider = .{ .stop = .{ .reason = reason } } });
        try w.push(.{ .session_write_err = "AccessDenied" });
        try w.finishFailedSave();
        try w.finishFailedSave();

        const lines = try lineObjects(alloc, out.written());
        defer freeLines(alloc, lines);
        const msg = messageOf(lines, "message_end", "assistant") orelse return error.MissingTerminal;
        try testing.expectEqualStrings(if (reason == .tool) "toolUse" else "stop", msg.object.get("stopReason").?.string);
        var warnings: usize = 0;
        var settlements: usize = 0;
        for (lines) |line| {
            const typ = typeOf(line.value);
            try testing.expect(!std.mem.startsWith(u8, typ, "tool_execution_"));
            if (std.mem.eql(u8, typ, "agent_settled")) settlements += 1;
            if (std.mem.eql(u8, typ, "session_write_err")) warnings += 1;
        }
        try testing.expectEqual(@as(usize, 1), warnings);
        try testing.expectEqual(@as(usize, 1), settlements);
    }
}

test "PZZ JSON terminal cleanup preserves an abort before a failing context save" {
    const alloc = testing.allocator;
    inline for (.{ false, true }) |backoff| {
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        var w = Writer.init(alloc, &out.writer, .{});
        defer w.deinit();
        try w.push(.{ .session = .{ .at_ms = 1, .data = .{ .prompt = .{ .text = "check" } } } });
        const reason = if (backoff) .err else .canceled;
        try w.push(.{ .provider = .{ .stop = .{ .reason = reason } } });
        try w.push(.{ .session = .{ .at_ms = 2, .data = .{ .stop = .{ .reason = reason } } } });
        if (backoff) {
            try w.push(.{ .retry = .{ .start = .{ .attempt = 1, .max_attempts = 1, .delay_ms = 5, .error_message = "transient" } } });
            try w.push(.{ .retry = .{ .end = .{ .success = false, .attempt = 1, .canceled = true } } });
        }
        try w.push(.{ .session_write_err = "DiskFull" });
        try w.finishFailedSave();
        try testing.expect(std.mem.endsWith(u8, out.written(), "{\"type\":\"agent_settled\",\"aborted\":true}\n"));
    }
}

test "PZZ JSON terminal a fatal save closes the open assistant and settles exactly once" {
    const alloc = testing.allocator;
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    var w = Writer.init(alloc, &out.writer, .{});
    defer w.deinit();
    try w.push(.{ .session = .{ .at_ms = 1, .data = .{ .prompt = .{ .text = "go" } } } });
    try w.push(.{ .provider = .{ .text = "retained output" } });
    // An unrelated error path must not manufacture a completed assistant.
    const before = out.written().len;
    try w.finishFailedSave();
    try testing.expectEqual(before, out.written().len);
    try w.push(.{ .provider = .{ .stop = .{ .reason = .canceled } } });
    try w.push(.{ .session_write_err = "AccessDenied" });
    try w.push(.{ .session_write_err = "DiskFull" });
    try w.finishFailedSave();
    const after = out.written().len;
    try w.finishFailedSave();
    try testing.expectEqual(after, out.written().len);
    const lines = try lineObjects(alloc, out.written());
    defer freeLines(alloc, lines);
    const msg = messageOf(lines, "message_end", "assistant") orelse return error.MissingTerminal;
    try testing.expectEqualStrings("aborted", msg.object.get("stopReason").?.string);
    try testing.expectEqualStrings("retained output", msg.object.get("content").?.array.items[0].object.get("text").?.string);
    const final = lines[lines.len - 3 ..];
    try testing.expectEqualStrings("turn_end", typeOf(final[0].value));
    try testing.expectEqualStrings("agent_end", typeOf(final[1].value));
    try testing.expectEqualStrings("agent_settled", typeOf(final[2].value));
    try testing.expect(final[2].value.object.get("aborted").?.bool);
}

test "JSON-IDLE custom context emits message events without starting a run" {
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var writer = Writer.init(testing.allocator, &out.writer, .{});
    defer writer.deinit();
    const records = [_]core.session.Event.Custom{.{ .custom_type = "subagent_watchdog_warning", .data_json = "[42]", .message = true, .display = false }};
    try writer.push(.{ .session = .{ .at_ms = 1234, .custom = &records } });
    const lines = try lineObjects(testing.allocator, out.written());
    defer freeLines(testing.allocator, lines);
    try testing.expectEqual(@as(usize, 2), lines.len);
    try testing.expectEqualStrings("message_start", typeOf(lines[0].value));
    try testing.expectEqualStrings("message_end", typeOf(lines[1].value));
    const message = lines[0].value.object.get("message").?;
    try testing.expectEqualStrings("custom", message.object.get("role").?.string);
    try testing.expectEqualStrings("subagent_watchdog_warning", message.object.get("customType").?.string);
    try testing.expectEqual(@as(i64, 42), message.object.get("content").?.array.items[0].integer);
    try testing.expect(!message.object.get("display").?.bool);
    try testing.expectEqual(@as(i64, 1234), message.object.get("timestamp").?.integer);
    try testing.expect(!writer.started);
    try testing.expectEqual(@as(usize, 0), writer.run_messages.items.len);
}

test "JSON-IDLE custom run owns lifecycle and agent_end message accounting without user events" {
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var writer = Writer.init(testing.allocator, &out.writer, .{});
    defer writer.deinit();
    const records = [_]core.session.Event.Custom{.{ .custom_type = "subagent_watchdog_clarification", .data_json = "[42]", .message = true, .display = true }};
    try writer.push(.custom_start);
    try writer.push(.{ .session = .{ .at_ms = 1234, .custom = &records } });
    try writer.push(.{ .provider = .{ .text = "public assistant" } });
    try writer.push(.{ .provider = .{ .stop = .{ .reason = .done } } });
    try writer.push(.{ .session = .{ .at_ms = 1235, .data = .{ .stop = .{ .reason = .done } } } });
    try writer.push(.{ .agent_settled = .{ .aborted = false } });
    const lines = try lineObjects(testing.allocator, out.written());
    defer freeLines(testing.allocator, lines);
    try testing.expect(lines.len > 6);
    try testing.expectEqualStrings("agent_start", typeOf(lines[0].value));
    try testing.expectEqualStrings("turn_start", typeOf(lines[1].value));
    try testing.expectEqualStrings("message_start", typeOf(lines[2].value));
    try testing.expectEqualStrings("custom", lines[2].value.object.get("message").?.object.get("role").?.string);
    try testing.expectEqualStrings("message_end", typeOf(lines[3].value));
    var custom_starts: usize = 0;
    var custom_ends: usize = 0;
    var user_events: usize = 0;
    var end_messages: usize = 0;
    for (lines) |line| {
        const event = line.value;
        if (event.object.get("message")) |message| if (message.object.get("role")) |role| {
            if (std.mem.eql(u8, role.string, "custom")) {
                if (std.mem.eql(u8, typeOf(event), "message_start")) custom_starts += 1;
                if (std.mem.eql(u8, typeOf(event), "message_end")) custom_ends += 1;
            }
            if (std.mem.eql(u8, role.string, "user")) user_events += 1;
        };
        if (std.mem.eql(u8, typeOf(event), "agent_end")) {
            const messages = event.object.get("messages").?.array.items;
            end_messages = messages.len;
            try testing.expectEqualStrings("custom", messages[0].object.get("role").?.string);
            try testing.expectEqualStrings("assistant", messages[1].object.get("role").?.string);
        }
    }
    try testing.expectEqual(@as(usize, 1), custom_starts);
    try testing.expectEqual(@as(usize, 1), custom_ends);
    try testing.expectEqual(@as(usize, 0), user_events);
    try testing.expectEqual(@as(usize, 2), end_messages);
}

test "JSON-IDLE custom state stays silent and malformed message is a loud error" {
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var writer = Writer.init(testing.allocator, &out.writer, .{});
    defer writer.deinit();
    const state = [_]core.session.Event.Custom{.{ .custom_type = "state", .data_json = "{}" }};
    try writer.push(.{ .session = .{ .at_ms = 1, .custom = &state } });
    try testing.expectEqual(@as(usize, 0), out.written().len);
    const broken = [_]core.session.Event.Custom{.{ .custom_type = "bad", .data_json = "{", .message = true, .display = true }};
    try testing.expectError(error.UnexpectedEndOfInput, writer.push(.{ .session = .{ .at_ms = 2, .custom = &broken } }));
    try testing.expectEqual(@as(usize, 0), out.written().len);
}
