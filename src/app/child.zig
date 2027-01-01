//! P20: pz's child agent mode.
//!
//! The parent starts a child agent with `<pz> --child <agent_id> <policy_hash>
//! <rpc>` (`core/agent.zig`, `ChildProc.spawnAgent`). This file is the other
//! end of that channel: it answers the handshake the parent expects, runs the
//! turn the parent asks for and reports the answer back.
//!
//! The protocol is the one `core/agent.zig` speaks: JSON lines, one frame
//! each. The parent writes to the child's stdin and reads the child's answer
//! from the pipe the child inherited. The child answers the handshake with a
//! `hello` frame that carries the same policy hash the parent passed, runs
//! the turn the `run` frame names, and returns the answer (if any) in an
//! `out` frame followed by a `done` frame.
//!
//! The turn is a pz run of its own: the child parses a command line of its
//! own (`-p --prompt <the task>`), so the provider, the model, the tools and
//! the system prompt are the ones pz resolves for a run. The model and the
//! profile of the `run` frame name the child's model and the role it plays.
//!
//! A `cancel` frame ends the turn: the child answers it with the `done`
//! frame of a canceled run and stops. A `steer` frame is a message for the
//! running child: the child takes it into account with a turn of its own
//! before it answers.

const std = @import("std");
const builtin = @import("builtin");
const iog = @import("iog");
const core = @import("../core.zig");
const cli = @import("cli.zig");
const config = @import("config.zig");
const runtime = @import("runtime.zig");
const refine = @import("subagents_refine.zig");
const events = @import("child_events.zig");
const budget_mod = @import("../core/subagent_budget.zig");
const agent_defs = @import("../core/subagent_agents.zig");
const short_text = @import("../core/short_text.zig");
const pi_errors = @import("../core/pi_errors.zig");

const agent = core.agent;
const policy = core.policy;
const signing = core.signing;

/// The child mode could not be started: the argument vector is not one.
pub const exit_bad_args: u8 = 2;
/// The child mode refused to run: the policy of the run says no.
pub const exit_policy_denied: u8 = 3;

/// The arguments of the child mode.
pub const Args = struct {
    /// The id of the child agent: the profile it plays.
    agent_id: []const u8,
    /// The hash of the policy the parent runs under.
    policy_hash: []const u8,
    /// The inherited RPC channel: a file descriptor on POSIX, a Win32 handle
    /// on Windows.
    rpc: std.posix.fd_t,
    /// Per-call limits after the three positional arguments
    /// (`--tool-budget-hard N`, `--tool-budget-soft N`, `--deadline-ms N`,
    /// `--checkpoint-ms N`). The parent's typed Run fields become these flags.
    tool_budget: ?budget_mod.ToolBudget = null,
    deadline_ms: ?i64 = null,
    checkpoint_ms: ?i64 = null,
    /// `--permission-mode`: the parent's mode when it started this process. It
    /// holds for every run the parent sends: no frame names a mode.
    permission_mode: ?core.permission.Mode = null,
};

pub const ParseError = error{InvalidChildArgs};

/// The limits of one run: the values the parent put in the typed RPC `run`
/// take precedence over the command-line defaults, so a reused child runs
/// each job under that job's limits. A per-run soft limit without a hard
/// one (in the run and the defaults) is dropped, as the flags reject it.
pub fn limitsForRun(base: Args, req: core.agent.Run) Args {
    var out = base;
    if (req.tool_budget_hard) |h| {
        const keep = req.tool_budget_block orelse if (base.tool_budget) |b| b.block else budget_mod.Block{ .names = &budget_mod.default_block };
        out.tool_budget = .{ .hard = h, .soft = req.tool_budget_soft, .block = keep };
    } else if (req.tool_budget_soft) |s| {
        if (base.tool_budget) |b| out.tool_budget = .{ .hard = b.hard, .soft = @min(s, b.hard), .block = b.block };
    }
    if (req.deadline_ms) |d| out.deadline_ms = d;
    if (req.checkpoint_ms) |c| out.checkpoint_ms = c;
    return out;
}

/// The arguments of the child mode: `pz --child <agent_id> <policy_hash> <rpc>`.
///
/// The whole argument vector is read: `argv[0]` is the program and `argv[1]`
/// is the `--child` that asked for this mode.
pub fn parseArgs(argv: []const []const u8) ParseError!Args {
    if (argv.len < 5) return error.InvalidChildArgs;
    if (!std.mem.eql(u8, argv[1], "--child")) return error.InvalidChildArgs;
    if (argv[2].len == 0) return error.InvalidChildArgs;
    if (argv[3].len != agent.hash_hex_len) return error.InvalidChildArgs;
    var out: Args = .{
        .agent_id = argv[2],
        .policy_hash = argv[3],
        .rpc = parseRpcHandle(argv[4]) catch return error.InvalidChildArgs,
    };
    var hard: ?f64 = null;
    var soft: ?f64 = null;
    var i: usize = 5;
    while (i < argv.len) : (i += 2) {
        if (i + 1 >= argv.len) return error.InvalidChildArgs;
        const flag = argv[i];
        const val = argv[i + 1];
        if (std.mem.eql(u8, flag, "--tool-budget-hard")) {
            hard = try parseBudgetFlag(val);
        } else if (std.mem.eql(u8, flag, "--tool-budget-soft")) {
            soft = try parseBudgetFlag(val);
        } else if (std.mem.eql(u8, flag, "--deadline-ms")) {
            out.deadline_ms = std.fmt.parseInt(i64, val, 10) catch return error.InvalidChildArgs;
        } else if (std.mem.eql(u8, flag, "--checkpoint-ms")) {
            out.checkpoint_ms = std.fmt.parseInt(i64, val, 10) catch return error.InvalidChildArgs;
        } else if (std.mem.eql(u8, flag, "--permission-mode")) {
            out.permission_mode = core.permission.parse(val) orelse return error.InvalidChildArgs;
        } else return error.InvalidChildArgs;
    }
    if (soft != null and hard == null) return error.InvalidChildArgs;
    if (hard) |h| out.tool_budget = .{ .hard = h, .soft = soft };
    return out;
}

/// A tool budget flag: a finite integer >= 1 of any size, as the pin's
/// `Number.isInteger` budgets are (`1e100` included).
fn parseBudgetFlag(val: []const u8) ParseError!f64 {
    const f = std.fmt.parseFloat(f64, val) catch return error.InvalidChildArgs;
    if (!std.math.isFinite(f) or @floor(f) != f or f < 1) return error.InvalidChildArgs;
    return f;
}

/// The inherited RPC channel, as the parent wrote it into the argument
/// vector: a decimal number.
///
/// On Windows the value is the address of the Win32 handle, not a file
/// descriptor. `1` is the POSIX convention for stdout and no Win32 handle
/// has that value, so it names the real standard output there too.
fn parseRpcHandle(text: []const u8) !std.posix.fd_t {
    if (builtin.os.tag == .windows) {
        if (std.mem.eql(u8, text, "1")) return std.Io.File.stdout().handle;
        const value = try std.fmt.parseInt(usize, text, 10);
        return @ptrFromInt(value);
    }
    return std.fmt.parseInt(std.posix.fd_t, text, 10);
}

/// True when the name is one a role may have: the same check the parent makes
/// when it resolves the agent definition (`subagent_agents.validName`). The name
/// reaches a file name (the refinement overlay), so it must not name a path.
pub const validRoleName = agent_defs.validName;

/// The child's side of the RPC channel: the frames the parent reads.
const Channel = struct {
    alloc: std.mem.Allocator,
    writer: *std.Io.Writer,
    /// The lock of the writer: the watcher thread sends the frame of a
    /// cancel while the turn is still running.
    mu: std.Io.Mutex = .init,
    /// The sequence number of the next frame.
    seq: u32 = 1,
    /// True when the frame that ends the current run was sent.
    terminal: bool = false,

    /// Sends a frame of the protocol.
    fn send(self: *Channel, msg: agent.Msg) !void {
        self.mu.lock(iog.get()) catch return error.LockFailed;
        defer self.mu.unlock(iog.get());
        if (self.terminal and (msg == .usage or msg == .out)) return;
        try self.sendLocked(msg);
    }

    /// Sends the frame that ends a canceled run. A run that was answered
    /// before the cancel arrived keeps its answer.
    fn sendCancel(self: *Channel, id: []const u8) !void {
        self.mu.lock(iog.get()) catch return error.LockFailed;
        defer self.mu.unlock(iog.get());
        if (self.terminal) return;
        try self.sendCancelLocked(id);
    }

    fn sendCancelLocked(self: *Channel, id: []const u8) !void {
        self.terminal = true;
        try self.sendLocked(.{ .done = .{ .id = id, .stop = .canceled } });
    }

    /// Sends the answer of the run and the frame that ends it.
    fn sendAnswer(self: *Channel, id: []const u8, text: []const u8) !void {
        self.mu.lock(iog.get()) catch return error.LockFailed;
        defer self.mu.unlock(iog.get());
        if (self.terminal) return;
        self.terminal = true;
        if (text.len != 0) try self.sendLocked(.{ .out = .{ .id = id, .kind = .text, .text = text } });
        try self.sendLocked(.{ .done = .{ .id = id, .stop = .done } });
    }

    /// Sends the frame that ends a failed run.
    fn sendError(self: *Channel, id: []const u8, code: []const u8, message: []const u8) !void {
        self.mu.lock(iog.get()) catch return error.LockFailed;
        defer self.mu.unlock(iog.get());
        if (self.terminal) return;
        self.terminal = true;
        try self.sendLocked(.{ .err = .{ .id = id, .code = code, .message = message } });
    }

    fn sendLocked(self: *Channel, msg: agent.Msg) !void {
        const raw = try agent.encodeLineAlloc(self.alloc, .{
            .protocol_version = agent.protocol_version,
            .seq = self.seq,
            .msg = msg,
        });
        defer self.alloc.free(raw);
        self.seq += 1;
        try self.writer.writeAll(raw);
        try self.writer.flush();
    }
};

/// Each decoded frame owns its strings. The consumer borrows the head
/// request until finishRun, even when the watcher appends another run.
const Inbox = struct {
    const Parsed = std.json.Parsed(agent.Frame);
    const State = enum { accepting, sealed, canceled, overloaded };

    const Pending = struct {
        request: Parsed,
        state: State = .accepting,
        steers: std.ArrayListUnmanaged(Parsed) = .empty,

        fn deinit(self: *Pending, alloc: std.mem.Allocator) void {
            for (self.steers.items) |msg| msg.deinit();
            self.steers.deinit(alloc);
            self.request.deinit();
        }
    };

    alloc: std.mem.Allocator,
    channel: *Channel,
    mu: std.Io.Mutex = .init,
    runs: std.ArrayListUnmanaged(Pending) = .empty,
    // Count both kinds of frames, including the borrowed run. Charge the
    // decoder's arena capacity, including ancillary strings and spare space.
    max_frames: usize = 64,
    max_bytes: usize = 8 * agent.max_frame_len,
    frames: usize = 0,
    bytes: usize = 0,
    overloaded: bool = false,
    canceling: bool = false,
    closed: bool = false,

    fn deinit(self: *Inbox) void {
        for (self.runs.items) |*req| req.deinit(self.alloc);
        self.runs.deinit(self.alloc);
    }

    /// Take ownership even on error. A steer arriving after its request
    /// ended must never become an instruction for a later request.
    fn queue(self: *Inbox, frame: Parsed) !void {
        errdefer frame.deinit();
        const bytes = frame.arena.queryCapacity();
        self.mu.lockUncancelable(iog.get());
        defer self.mu.unlock(iog.get());
        const full = self.frames >= self.max_frames or bytes > self.max_bytes - self.bytes;
        switch (frame.value.msg) {
            .run => {
                // One fatal error follows the admitted runs. Never accumulate
                // rejected IDs or wait for a slot in the only cancel reader.
                if (full or self.overloaded) {
                    self.overloaded = true;
                    frame.deinit();
                    return;
                }
                try self.runs.append(self.alloc, .{ .request = frame });
            },
            .steer => |steer| {
                for (self.runs.items) |*req| {
                    if (!std.mem.eql(u8, req.request.value.msg.run.id, steer.id)) continue;
                    if (req.state != .accepting or full) {
                        if (req.state == .accepting) req.state = .overloaded;
                        frame.deinit();
                        return;
                    }
                    try req.steers.append(self.alloc, frame);
                    break;
                } else {
                    frame.deinit();
                    return;
                }
            },
            else => return error.InvalidFrame,
        }
        self.frames += 1;
        self.bytes += bytes;
    }

    fn release(self: *Inbox, frame: Parsed) void {
        self.frames -= 1;
        self.bytes -= frame.arena.queryCapacity();
    }

    /// Only a live head may stop the process. A later job gets its canceled
    /// terminal in FIFO order. A stale or already answered ID has no effect.
    fn cancel(self: *Inbox, id: []const u8) !bool {
        const ch = self.channel;
        ch.mu.lock(iog.get()) catch return error.LockFailed;
        defer ch.mu.unlock(iog.get());
        {
            self.mu.lockUncancelable(iog.get());
            defer self.mu.unlock(iog.get());
            for (self.runs.items, 0..) |*req, i| {
                if (!std.mem.eql(u8, req.request.value.msg.run.id, id)) continue;
                // A duplicate can arrive as a queued cancellation becomes
                // the head. It must not stop the jobs behind that handoff.
                if (req.state == .canceled) return false;
                if (i != 0) {
                    req.state = .canceled;
                    return false;
                }
                if (ch.terminal) return false;
                req.state = .canceled;
                self.canceling = true;
                break;
            } else return false;
        }
        try ch.sendCancelLocked(id);
        return true;
    }

    fn close(self: *Inbox) void {
        self.mu.lockUncancelable(iog.get());
        defer self.mu.unlock(iog.get());
        self.closed = true;
    }

    fn nextRun(self: *Inbox) !?agent.Run {
        while (true) {
            const next: ?agent.Run = blk: {
                self.mu.lockUncancelable(iog.get());
                defer self.mu.unlock(iog.get());
                if (self.canceling) return null;
                if (self.runs.items.len > 0) break :blk self.runs.items[0].request.value.msg.run;
                if (self.overloaded) break;
                if (self.closed) return null;
                break :blk null;
            };
            if (next) |req| {
                if (!try self.reject(req.id)) return req;
                self.finishRun();
                continue;
            }
            try iog.sleepNs(2 * std.time.ns_per_ms);
        }
        try self.channel.send(.{ .err = .{ .code = "child_overloaded", .message = "Child run queue full", .fatal = true } });
        return error.InboxFull;
    }

    /// Never write to the parent under the inbox lock.
    fn reject(self: *Inbox, id: []const u8) !bool {
        self.mu.lockUncancelable(iog.get());
        const state = self.runs.items[0].state;
        self.mu.unlock(iog.get());
        switch (state) {
            .overloaded => try self.channel.sendError(id, "child_overloaded", "Child steer queue full"),
            .canceled => try self.channel.sendCancel(id),
            .accepting, .sealed => return false,
        }
        return true;
    }

    fn finishRun(self: *Inbox) void {
        // As in cancel, take the writer lock first. The terminal flag belongs
        // to the head, including the gap before the main thread picks it up.
        self.channel.mu.lockUncancelable(iog.get());
        self.mu.lockUncancelable(iog.get());
        var req = self.runs.orderedRemove(0);
        self.release(req.request);
        for (req.steers.items) |msg| self.release(msg);
        self.channel.terminal = self.canceling;
        self.mu.unlock(iog.get());
        self.channel.mu.unlock(iog.get());
        req.deinit(self.alloc);
    }

    fn takeSteer(self: *Inbox) ?Parsed {
        self.mu.lockUncancelable(iog.get());
        defer self.mu.unlock(iog.get());
        const req = &self.runs.items[0];
        if (req.state != .accepting) return null;
        // Close admission under the same lock as the final empty check.
        if (req.steers.items.len == 0) {
            req.state = .sealed;
            return null;
        }
        const msg = req.steers.orderedRemove(0);
        self.release(msg);
        return msg;
    }
};

/// Reads the frames the parent writes to the child's stdin.
///
/// The watcher owns the standard input of the child: the turn runs in the
/// main thread, and only the watcher reads what the parent sends, so a
/// cancel is seen while the child works.
fn watcherMain(inbox: *Inbox) void {
    var buf: [4096]u8 = undefined;
    const stdin_file = std.Io.File.stdin();
    var reader = stdin_file.readerStreaming(iog.get(), &buf);
    switch (watchFrames(&reader.interface, inbox)) {
        // The run is over: the parent was told so, and the child stops. The
        // turn in the main thread dies with the process.
        .canceled => std.process.exit(0),
        .eof => {},
    }
}

/// How the watcher loop ended.
const WatchEnd = enum { eof, canceled };

/// Fast path borrows the reader buffer. A full buffer is not EOF. A
/// larger request may span reads up to the protocol's frame limit.
fn readFrame(reader: *std.Io.Reader, spill: *std.Io.Writer) !?[]const u8 {
    const raw = reader.takeDelimiter('\n') catch |err| switch (err) {
        error.ReadFailed => return err,
        error.StreamTooLong => {
            _ = reader.streamDelimiterLimit(spill, '\n', .limited(agent.max_frame_len + 1)) catch |stream_err| switch (stream_err) {
                error.StreamTooLong => return error.FrameTooLarge,
                else => return stream_err,
            };
            if (reader.bufferedLen() != 0) reader.toss(1);
            return spill.buffered();
        },
    } orelse return null;
    if (raw.len > agent.max_frame_len) return error.FrameTooLarge;
    return raw;
}

/// The watcher loop over any reader: queues runs and steers, answers a
/// cancel, and closes the inbox when the parent closes the channel.
fn watchFrames(reader: *std.Io.Reader, inbox: *Inbox) WatchEnd {
    const alloc = inbox.alloc;
    const channel = inbox.channel;
    while (true) {
        var spill = std.Io.Writer.Allocating.init(alloc);
        defer spill.deinit();
        const raw = (readFrame(reader, &spill.writer) catch |err| {
            channel.send(.{ .err = .{ .code = "bad_frame", .message = @errorName(err), .fatal = true } }) catch |e| dieOn("report a frame read failure", e);
            break;
        }) orelse break;
        if (raw.len == 0) continue;
        const parsed = agent.decodeSlice(alloc, raw) catch |err| {
            channel.send(.{ .err = .{ .code = "bad_frame", .message = @errorName(err), .fatal = true } }) catch |e| dieOn("report a malformed frame", e);
            continue;
        };
        switch (parsed.value.msg) {
            .run, .steer => inbox.queue(parsed) catch |err| dieOn("queue a request", err),
            .cancel => |cancel| {
                defer parsed.deinit();
                if (inbox.cancel(cancel.id) catch |err| dieOn("send the cancel frame", err)) return .canceled;
            },
            else => parsed.deinit(),
        }
    }
    inbox.close();
    return .eof;
}

/// Live per-run hooks (pi-subagents `registerToolBudget`): the tool gate blocks
/// over-budget calls, and a soft-limit nudge is injected as a user message
/// before the next provider request. Tool callbacks can run concurrently.
const LiveHooks = struct {
    alloc: std.mem.Allocator,
    gate: ?budget_mod.ToolGate = null,
    mu: std.Io.Mutex = .init,
    nudge: ?[]u8 = null,
    /// Tool results borrow their denial text until the run ends. Another
    /// callback can arrive while a previous result is still being consumed.
    denials: std.ArrayListUnmanaged([]u8) = .empty,
    /// Deadline checkpoint (`checkpointBeforeDeadlineMs`): once the run is
    /// within `checkpoint_ms` of `deadline_ms`, one steer asks for a wrap-up.
    start_ms: i64 = 0,
    deadline_ms: ?i64 = null,
    checkpoint_ms: ?i64 = null,
    checkpointed: bool = false,
    armed: bool = false,

    fn deinit(self: *LiveHooks) void {
        if (self.nudge) |n| self.alloc.free(n);
        for (self.denials.items) |text| self.alloc.free(text);
        self.denials.deinit(self.alloc);
    }

    fn runHooks(self: *LiveHooks) runtime.RunHooks {
        return .{
            .context = self,
            .before_tool = beforeTool,
            .agent = .{ .context = self, .prepare_request = prepareRequest },
        };
    }

    fn beforeTool(ctx: ?*anyopaque, name: []const u8, _: core.tools.Call) anyerror!?[]const u8 {
        const self: *LiveHooks = @ptrCast(@alignCast(ctx.?));
        if (self.gate == null) return null;
        try self.mu.lock(iog.get());
        defer self.mu.unlock(iog.get());
        const d = try self.gate.?.observe(self.alloc, name);
        if (d.nudge) |n| {
            if (self.nudge) |old| self.alloc.free(old);
            self.nudge = n;
        }
        if (d.block_reason) |reason| {
            errdefer self.alloc.free(reason);
            try self.denials.append(self.alloc, reason);
        }
        return d.block_reason;
    }

    fn prepareRequest(ctx: ?*anyopaque, req: *const core.loop.PrepareRequest) anyerror!?core.loop.RequestUpdate {
        const self: *LiveHooks = @ptrCast(@alignCast(ctx.?));
        try self.mu.lock(iog.get());
        defer self.mu.unlock(iog.get());
        if (self.deadline_ms != null and !self.checkpointed) {
            const remaining = self.deadline_ms.? - (iog.unixMilli() - self.start_ms);
            // Armed at run start only when the pinned delay rule schedules it.
            if (self.armed) {
                if (remaining <= self.checkpoint_ms.?) {
                    self.checkpointed = true;
                    const m = try budget_mod.checkpointMessage(self.alloc, @max(remaining, 0));
                    if (self.nudge) |old| {
                        defer self.alloc.free(m);
                        self.nudge = try std.fmt.allocPrint(self.alloc, "{s}\n\n{s}", .{ old, m });
                        self.alloc.free(old);
                    } else self.nudge = m;
                }
            }
        }
        const text = self.nudge orelse return null;
        const msgs = try req.alloc.alloc(core.providers.Msg, req.msgs.len + 1);
        @memcpy(msgs[0..req.msgs.len], req.msgs);
        const parts = try req.alloc.alloc(core.providers.Part, 1);
        parts[0] = .{ .text = try req.alloc.dupe(u8, text) };
        msgs[req.msgs.len] = .{ .role = .user, .parts = parts };
        self.alloc.free(text);
        self.nudge = null;
        return .{ .msgs = msgs };
    }
};

/// What a turn of the child produced.
const Turn = struct {
    /// Owned by the caller. The first answer can become the steer buffer. What
    /// the server said, when `failed`.
    text: []u8 = "",
    /// The run ended with a failed model request: there is no answer.
    failed: bool = false,
    /// The provider usage the turn's responses reported.
    usage: agent.Usage = .{},
    /// Why the turn failed, when it failed.
    err: ?[]const u8 = null,

    fn parse(alloc: std.mem.Allocator, bytes: []const u8) !Turn {
        return take(alloc, try events.parse(alloc, bytes));
    }

    fn take(alloc: std.mem.Allocator, result: events.Parsed) Turn {
        var parsed = result;
        defer parsed.deinit(alloc);
        const text = parsed.text;
        parsed.text = &.{};
        return .{ .text = text, .usage = parsed.usage };
    }
};

/// Consume the JSONL as the provider writes it. Only a split record, the
/// authoritative result and a small live excerpt survive between writes.
const EventWriter = struct {
    writer: std.Io.Writer = .{ .vtable = &.{ .drain = drain }, .buffer = &.{} },
    channel: *Channel,
    id: []const u8,
    collector: events.Collector,
    line: std.ArrayListUnmanaged(u8) = .empty,
    failure: ?anyerror = null,
    preview: [4096]u8 = undefined,
    used: usize = 0,
    next_preview_ms: i64 = 0,
    /// The parent asked what this child does (`agent.Run.activity`).
    report: bool = false,
    doing: Doing = .{},

    /// The strings an `agent.Activity` record borrows, kept between records
    /// and handed from the task's turn to the turns of its steer messages.
    const Doing = struct {
        tool: short_text.Short(48) = .{},
        detail: short_text.Short(200) = .{},
        tools: u32 = 0,
        tokens: u64 = 0,
    };

    fn init(alloc: std.mem.Allocator, channel: *Channel, id: []const u8) EventWriter {
        return .{
            .channel = channel,
            .id = id,
            .collector = .{ .alloc = alloc, .track_calls = false },
        };
    }

    fn deinit(self: *EventWriter) void {
        self.line.deinit(self.collector.alloc);
        self.collector.deinit();
    }

    fn drain(w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        const self: *EventWriter = @fieldParentPtr("writer", w);
        if (self.failure != null) return error.WriteFailed;
        var written: usize = 0;
        for (data, 0..) |part, i| {
            const count = if (i + 1 == data.len) splat else 1;
            for (0..count) |_| {
                self.append(part) catch |err| {
                    self.failure = err;
                    return error.WriteFailed;
                };
                written += part.len;
            }
        }
        return written;
    }

    fn append(self: *EventWriter, bytes: []const u8) !void {
        var rest = bytes;
        while (std.mem.indexOfScalar(u8, rest, '\n')) |i| {
            if (self.line.items.len == 0) {
                try self.accept(rest[0..i]);
            } else {
                try self.line.appendSlice(self.collector.alloc, rest[0..i]);
                try self.accept(self.line.items);
                if (self.line.capacity > 64 * 1024) {
                    self.line.clearAndFree(self.collector.alloc);
                } else self.line.clearRetainingCapacity();
            }
            rest = rest[i + 1 ..];
        }
        if (rest.len != 0) try self.line.appendSlice(self.collector.alloc, rest);
    }

    fn accept(self: *EventWriter, line: []const u8) !void {
        const doc = (try self.collector.record(line)) orelse return;
        defer doc.deinit();
        if (self.report) try self.reportActivity(doc.value);
        const bytes = events.delta(doc.value) orelse return;
        if (bytes.len == 0) return;
        var start = bytes.len -| self.preview.len;
        while (start > 0 and start < bytes.len and bytes[start] & 0xc0 == 0x80) start += 1;
        const tail = bytes[start..];
        if (start != 0) self.used = 0;
        if (self.used + tail.len > self.preview.len) {
            // Drop at least half at once to avoid moving 4 KiB per token.
            var drop = @max(self.used / 2, self.used + tail.len - self.preview.len);
            while (drop < self.used and self.preview[drop] & 0xc0 == 0x80) drop += 1;
            std.mem.copyForwards(u8, self.preview[0 .. self.used - drop], self.preview[drop..self.used]);
            self.used -= drop;
        }
        @memcpy(self.preview[self.used..][0..tail.len], tail);
        self.used += tail.len;
        const now = iog.unixMilli();
        if (now < self.next_preview_ms) return;
        self.next_preview_ms = now +| 160;
        try self.channel.send(.{ .out = .{ .id = self.id, .kind = .preview, .text = self.preview[0..self.used] } });
    }

    /// One small frame per started tool and per finished request: a handful a
    /// minute, so nothing is throttled and the last one is never lost.
    fn reportActivity(self: *EventWriter, record: std.json.Value) !void {
        if (events.toolStart(record)) |start| {
            var arena = std.heap.ArenaAllocator.init(self.collector.alloc);
            defer arena.deinit();
            self.doing.tool.set(start.name);
            self.doing.detail.set(try events.toolDetail(arena.allocator(), start.args));
            self.doing.tools +|= 1;
        } else if (events.retryWait(record)) |wait| {
            // A wait of minutes must not read as thinking.
            var said: [240]u8 = undefined;
            self.doing.tool.set(agent.Activity.retrying);
            self.doing.detail.set(std.fmt.bufPrint(&said, "in {d}s: {s}", .{ @divFloor(@max(0, wait.delay_ms) +| 999, 1000), pi_errors.saidText(wait.reason) }) catch pi_errors.saidText(wait.reason));
        } else if (events.retryOver(record)) {
            if (!std.mem.eql(u8, self.doing.tool.text(), agent.Activity.retrying)) return;
            self.doing.tool.set("");
            self.doing.detail.set("");
        } else if (events.requestTokens(record)) |tokens| {
            if (tokens == self.doing.tokens) return;
            self.doing.tokens = tokens;
        } else return;
        var buf: [2048]u8 = undefined;
        var out = std.Io.Writer.fixed(&buf);
        try std.json.Stringify.value(agent.Activity{
            .tool = self.doing.tool.text(),
            .detail = self.doing.detail.text(),
            .tools = self.doing.tools,
            .tokens = self.doing.tokens,
        }, .{}, &out);
        try self.channel.send(.{ .out = .{ .id = self.id, .kind = .activity, .text = out.buffered() } });
    }

    /// The turn when its last request failed: the reason, and what was used.
    fn failed(self: *EventWriter) ?Turn {
        const why = self.collector.takeFailure() orelse return null;
        return .{ .text = why, .failed = true, .usage = self.collector.spent() };
    }

    fn finish(self: *EventWriter) !Turn {
        if (self.failure) |err| return err;
        if (self.line.items.len != 0) try self.accept(self.line.items);
        if (self.failed()) |turn| return turn;
        return Turn.take(self.collector.alloc, try self.collector.finish());
    }
};

fn appendSteer(alloc: std.mem.Allocator, answer: *std.ArrayListUnmanaged(u8), text: []const u8) !void {
    try answer.ensureUnusedCapacity(alloc, 2 + text.len);
    answer.appendSliceAssumeCapacity("\n\n");
    answer.appendSliceAssumeCapacity(text);
}

/// Runs one turn of the child: a pz run of its own, with the task the
/// parent named.
///
/// The turn is a print run: its answer is what the child answers the parent
/// with. The model and the profile of the run frame name the child's model
/// and the role it plays.
///
/// `-p` names the mode, so the run never asks whether a terminal is there.
/// That matters: the stdin of this process is the RPC channel, and the watcher
/// thread holds a read on it for the whole turn. On Windows the io instance
/// runs the operations of one handle one at a time, so a terminal probe of
/// that handle would wait for the watcher's read and the turn would never
/// start (`cli.selectModeForRun`).
fn runTurn(alloc: std.mem.Allocator, task: []const u8, req: agent.Run, limits: Args, channel: *Channel, doing: *EventWriter.Doing) !Turn {
    var argv: std.ArrayListUnmanaged([]const u8) = .empty;
    defer argv.deinit(alloc);
    // `--mode json` names the mode as `-p` does, and prints the records that
    // carry the usage of each response beside the text (`child_events.zig`).
    try argv.append(alloc, "--mode");
    try argv.append(alloc, "json");
    try argv.append(alloc, "--prompt");
    try argv.append(alloc, task);
    try argv.append(alloc, "--no-session");
    try permissionArgs(alloc, &argv, limits);
    try profileArgs(alloc, &argv, req);
    try modelArgs(alloc, &argv, req);
    // The definition's system prompt and thinking level, then the refinement
    // overlay of the profile's agent (P20-A, `/subagents-refine`), appended
    // after the prompt the way the package appends it to the child's system prompt (`effective-system-prompt.js:20`).
    var overlay: ?[]u8 = null;
    defer if (overlay) |text| alloc.free(text);
    const cwd = try iog.cwdAlloc(alloc);
    defer alloc.free(cwd);
    overlay = roleArgs(alloc, &argv, cwd, req) catch |err| switch (err) {
        error.BadRoleName => return .{ .err = "the profile name is not one a role may have" },
        error.BadRoleMode => return .{ .err = "the run's system prompt mode is neither replace nor append" },
        else => return err,
    };

    var env = try config.Env.fromProcess(alloc);
    defer env.deinit(alloc);
    var cmd = try cli.parse(alloc, iog.cwd(), argv.items, env);
    defer cmd.deinit(alloc);
    switch (cmd) {
        .run => |run_cmd| {
            var out = EventWriter.init(alloc, channel, req.id);
            defer out.deinit();
            out.report = req.activity;
            out.doing = doing.*;
            defer doing.* = out.doing;
            var hooks_state: LiveHooks = .{
                .alloc = alloc,
                .gate = if (limits.tool_budget) |b| .{ .budget = b } else null,
                .start_ms = iog.unixMilli(),
                .deadline_ms = limits.deadline_ms,
                .checkpoint_ms = limits.checkpoint_ms,
                .armed = if (limits.deadline_ms) |d| budget_mod.checkpointDelayMs(d, limits.checkpoint_ms) != null else false,
            };
            defer hooks_state.deinit();
            const sid = runtime.execWithRunHooks(alloc, run_cmd, null, &out.writer, hooks_state.runHooks()) catch |err| {
                if (out.failure == null) if (out.failed()) |turn| return turn;
                return .{ .err = @errorName(out.failure orelse err) };
            };
            alloc.free(sid);
            return out.finish();
        },
        else => return .{ .err = "the child's command line did not name a run" },
    }
}

/// The model of the child, and whether it may use others at all.
fn modelArgs(alloc: std.mem.Allocator, argv: *std.ArrayListUnmanaged([]const u8), req: agent.Run) !void {
    if (req.private) try argv.append(alloc, "--private");
    const name = req.model orelse return;
    try argv.append(alloc, if (core.model_tags.hasLevel(name)) "--model" else "--model-id");
    try argv.append(alloc, name);
}

/// The parent's mode, as the child's own `--permission-mode`. The person chose it
/// for the parent over what the settings files say, and it is the same here.
fn permissionArgs(alloc: std.mem.Allocator, argv: *std.ArrayListUnmanaged([]const u8), limits: Args) !void {
    const mode = limits.permission_mode orelse return;
    try argv.append(alloc, "--permission-mode");
    try argv.append(alloc, core.permission.name(mode));
}

/// The profile the parent ran with, as arguments of the child's own command
/// line. The child is a process of its own: without them it would select a
/// profile from its environment, not the `--pi-profile` the parent was given.
fn profileArgs(alloc: std.mem.Allocator, argv: *std.ArrayListUnmanaged([]const u8), req: agent.Run) !void {
    if (req.pi_profile) |dir| {
        try argv.append(alloc, "--pi-profile");
        try argv.append(alloc, dir);
    } else if (req.native) {
        try argv.append(alloc, "--native");
    }
}

/// The role the parent resolved for the run, as arguments of the child's own
/// command line: the definition's system prompt (`replace` becomes
/// `--system-prompt`, `append` becomes `--append-system-prompt`) and its
/// thinking level, then the refinement overlay of the agent. The definition
/// comes over the RPC; the child reads no role file. Returns the overlay text,
/// which the caller frees.
fn roleArgs(
    alloc: std.mem.Allocator,
    argv: *std.ArrayListUnmanaged([]const u8),
    cwd: []const u8,
    req: agent.Run,
) !?[]u8 {
    if (req.system_prompt) |body| {
        const mode = req.system_prompt_mode orelse return error.BadRoleMode;
        if (std.mem.eql(u8, mode, "replace")) {
            try argv.append(alloc, "--system-prompt");
        } else if (std.mem.eql(u8, mode, "append")) {
            try argv.append(alloc, "--append-system-prompt");
        } else return error.BadRoleMode;
        try argv.append(alloc, body);
    }
    if (req.thinking) |level| {
        try argv.append(alloc, "--thinking");
        try argv.append(alloc, level);
    }
    // The definition's tool lists: a read-only agent gets only the tools it
    // names. They follow a command line's `--tools` rules: in a pi-profile
    // run a name the run does not have is reported and dropped, and a native
    // run refuses it.
    if (req.tools) |list| {
        try argv.append(alloc, "--tools");
        try argv.append(alloc, list);
    }
    if (req.exclude_tools) |list| {
        try argv.append(alloc, "--exclude-tools");
        try argv.append(alloc, list);
    }
    const name = req.profile orelse return null;
    if (!validRoleName(name)) return error.BadRoleName;
    return try appendOverlayArgs(alloc, argv, cwd, name);
}

/// The refinement overlay of the agent `name` in the project `cwd`, as one
/// more `--append-system-prompt` value; the returned text is the value and
/// belongs to the caller. Null (and nothing appended) when the project holds
/// no overlay for the agent.
fn appendOverlayArgs(
    alloc: std.mem.Allocator,
    argv: *std.ArrayListUnmanaged([]const u8),
    cwd: []const u8,
    name: []const u8,
) !?[]u8 {
    const text = (try refine.overlayText(alloc, cwd, name)) orelse return null;
    errdefer alloc.free(text);
    try argv.append(alloc, "--append-system-prompt");
    try argv.append(alloc, text);
    return text;
}

/// Runs the child agent mode: the other end of the parent's RPC channel.
pub fn run(alloc: std.mem.Allocator, argv: []const []const u8) !void {
    const args = parseArgs(argv) catch {
        fail("pz: the child agent mode is `pz --child <agent_id> <policy_hash> <rpc>`.");
        std.process.exit(exit_bad_args);
    };

    if (args.permission_mode) |mode| core.permission.limitTo(mode);

    // The child runs under the policy of the run: it loads the policy
    // itself and refuses to work when the policy is not the one the parent
    // named, or when the policy does not allow this child agent.
    var env = try config.Env.fromProcess(alloc);
    defer env.deinit(alloc);
    const cwd = try iog.cwdAlloc(alloc);
    defer alloc.free(cwd);
    const resolved = policy.loadResolved(alloc, cwd, env.home) catch {
        fail("pz: the child agent could not read the policy of the run.");
        std.process.exit(exit_policy_denied);
    };
    defer policy.deinitResolved(alloc, resolved);
    if (!signing.ctEql(resolved.hash_hex[0..], args.policy_hash)) {
        fail("pz: the policy of the run changed before the child agent started.");
        std.process.exit(exit_policy_denied);
    }
    if (!policy.allowsSubagent(resolved, args.agent_id)) {
        fail("pz: the policy of the run does not allow this child agent.");
        std.process.exit(exit_policy_denied);
    }

    // The inherited channel: the child writes its frames there and the
    // parent reads them.
    const rpc_file: std.Io.File = .{ .handle = args.rpc, .flags = .{ .nonblocking = false } };
    var rpc_buf: [4096]u8 = undefined;
    var rpc_writer = rpc_file.writerStreaming(iog.get(), &rpc_buf);
    try agent.closeInheritedFds(args.rpc);

    // RPC input, output and turn buffers are independent of the startup arena.
    const turn_alloc = std.heap.smp_allocator;
    var channel = Channel{ .alloc = turn_alloc, .writer = &rpc_writer.interface };

    // The handshake: the parent reads this frame first and compares the
    // policy hash with its own.
    try channel.send(.{ .hello = .{
        .role = .child,
        .agent_id = args.agent_id,
        .policy_hash = resolved.hash_hex[0..],
    } });

    var inbox = Inbox{ .alloc = turn_alloc, .channel = &channel };
    defer inbox.deinit();
    const watcher = try std.Thread.spawn(.{}, watcherMain, .{&inbox});
    defer watcher.join();

    while (inbox.nextRun() catch |e| dieOn("take the next run", e)) |req| {
        defer inbox.finishRun();
        var doing: EventWriter.Doing = .{};
        const turn = runTurn(turn_alloc, req.prompt, req, limitsForRun(args, req), &channel, &doing) catch |err| {
            channel.sendError(req.id, "child_failed", @errorName(err)) catch |e| dieOn("report a failed run", e);
            continue;
        };
        var answer: std.ArrayListUnmanaged(u8) = .fromOwnedSlice(turn.text);
        defer answer.deinit(turn_alloc);
        if (turn.err orelse if (turn.failed) answer.items else null) |message| {
            if (turn.failed) channel.send(.{ .usage = .{ .id = req.id, .usage = turn.usage } }) catch |e| dieOn("send the usage frame", e);
            channel.sendError(req.id, "child_failed", message) catch |e| dieOn("report a failed run", e);
            continue;
        }
        // A message the parent steered the child with is a task of its own:
        // the child takes it into account before it answers.
        channel.send(.{ .usage = .{ .id = req.id, .usage = turn.usage } }) catch |e| dieOn("send the usage frame", e);
        while (inbox.takeSteer()) |steer| {
            defer steer.deinit();
            const message = steer.value.msg.steer.text;
            const steered = runTurn(turn_alloc, message, req, limitsForRun(args, req), &channel, &doing) catch |err| {
                channel.sendError(req.id, "child_failed", @errorName(err)) catch |e| dieOn("report a failed steer", e);
                break;
            };
            defer turn_alloc.free(steered.text);
            if (steered.err orelse if (steered.failed) steered.text else null) |message_text| {
                if (steered.failed) channel.send(.{ .usage = .{ .id = req.id, .usage = steered.usage } }) catch |e| dieOn("send the usage frame", e);
                channel.sendError(req.id, "child_failed", message_text) catch |e| dieOn("report a failed steer", e);
                break;
            }
            channel.send(.{ .usage = .{ .id = req.id, .usage = steered.usage } }) catch |e| dieOn("send the usage frame", e);
            appendSteer(turn_alloc, &answer, steered.text) catch |err| {
                channel.sendError(req.id, "child_failed", @errorName(err)) catch |e| dieOn("report a failed steer", e);
                break;
            };
        }
        if (inbox.reject(req.id) catch |e| dieOn("report a rejected steer", e)) continue;
        channel.sendAnswer(req.id, answer.items) catch |e| dieOn("send the answer", e);
    }
}

/// A channel or inbox operation failed: the parent would otherwise wait for a
/// frame that never comes, so the child says why and exits non-zero.
fn dieOn(what: []const u8, err: anyerror) noreturn {
    var buf: [160]u8 = undefined;
    const text = std.fmt.bufPrint(&buf, "pz: the child agent could not {s}: {s}", .{ what, @errorName(err) }) catch "pz: the child agent channel failed.";
    fail(text);
    std.process.exit(exit_channel);
}

pub const exit_channel: u8 = 4;

/// Writes one line to the standard error of the child.
fn fail(message: []const u8) void {
    iog.stderrWrite(message) catch {};
    iog.stderrWrite("\n") catch {};
}

test "P20C the child mode reads its arguments" {
    const args = try parseArgs(&.{ "pz", "--child", "worker", "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef", "7" });
    try std.testing.expectEqualStrings("worker", args.agent_id);
    try std.testing.expectEqualStrings("0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef", args.policy_hash);
    // On Windows the number is the address of a Win32 handle, not a descriptor.
    const want: std.posix.fd_t = if (builtin.os.tag == .windows) @ptrFromInt(7) else 7;
    try std.testing.expectEqual(want, args.rpc);
    try std.testing.expectError(error.InvalidChildArgs, parseArgs(&.{ "pz", "--child", "worker", "short", "7" }));
    try std.testing.expectError(error.InvalidChildArgs, parseArgs(&.{ "pz", "--child", "", "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef", "7" }));
    try std.testing.expectError(error.InvalidChildArgs, parseArgs(&.{ "pz", "--print", "hi" }));
}

test "P20C a role name cannot name a file outside the role directory" {
    try std.testing.expect(validRoleName("worker"));
    try std.testing.expect(validRoleName("code-review_2"));
    try std.testing.expect(!validRoleName(""));
    try std.testing.expect(!validRoleName(".."));
    try std.testing.expect(!validRoleName("../secret"));
    try std.testing.expect(!validRoleName("a/b"));
    try std.testing.expect(!validRoleName("a\\b"));
}

test "P20 the child takes the resolved definition over the RPC, not from a role file" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(cwd);

    // A replacing definition: --system-prompt, then the thinking level. The
    // cwd holds no `.pz/agents` and no file of the agent's name.
    var argv: std.ArrayListUnmanaged([]const u8) = .empty;
    defer argv.deinit(alloc);
    const replaced: agent.Run = .{ .id = "r", .prompt = "p", .profile = "x", .system_prompt = "You are x.", .system_prompt_mode = "replace", .thinking = "high" };
    try std.testing.expect((try roleArgs(alloc, &argv, cwd, replaced)) == null);
    try std.testing.expectEqual(@as(usize, 4), argv.items.len);
    try std.testing.expectEqualStrings("--system-prompt", argv.items[0]);
    try std.testing.expectEqualStrings("You are x.", argv.items[1]);
    try std.testing.expectEqualStrings("--thinking", argv.items[2]);
    try std.testing.expectEqualStrings("high", argv.items[3]);

    // An appending one.
    var more: std.ArrayListUnmanaged([]const u8) = .empty;
    defer more.deinit(alloc);
    const appended: agent.Run = .{ .id = "r", .prompt = "p", .profile = "x", .system_prompt = "Extra.", .system_prompt_mode = "append" };
    try std.testing.expect((try roleArgs(alloc, &more, cwd, appended)) == null);
    try std.testing.expectEqual(@as(usize, 2), more.items.len);
    try std.testing.expectEqualStrings("--append-system-prompt", more.items[0]);

    // A definition without a body adds nothing, and a bad mode or name is an error.
    var none: std.ArrayListUnmanaged([]const u8) = .empty;
    defer none.deinit(alloc);
    try std.testing.expect((try roleArgs(alloc, &none, cwd, .{ .id = "r", .prompt = "p", .profile = "x" })) == null);
    try std.testing.expectEqual(@as(usize, 0), none.items.len);
    try std.testing.expectError(error.BadRoleMode, roleArgs(alloc, &none, cwd, .{ .id = "r", .prompt = "p", .profile = "x", .system_prompt = "b", .system_prompt_mode = "merge" }));
    try std.testing.expectError(error.BadRoleMode, roleArgs(alloc, &none, cwd, .{ .id = "r", .prompt = "p", .profile = "x", .system_prompt = "b" }));
    try std.testing.expectError(error.BadRoleName, roleArgs(alloc, &none, cwd, .{ .id = "r", .prompt = "p", .profile = "../x" }));
}

// A read-only agent (`tools: read, grep, find, ls`) ran with every tool:
// the child never saw the list. It now becomes the child's own `--tools`
// and `--exclude-tools`, so the run publishes only those tools.
test "P20 the child takes the definition's tool lists as --tools and --exclude-tools" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(cwd);

    var argv: std.ArrayListUnmanaged([]const u8) = .empty;
    defer argv.deinit(alloc);
    const read_only: agent.Run = .{ .id = "r", .prompt = "p", .profile = "x", .tools = "read, grep, find, ls", .exclude_tools = "bash" };
    try std.testing.expect((try roleArgs(alloc, &argv, cwd, read_only)) == null);
    try std.testing.expectEqual(@as(usize, 4), argv.items.len);
    try std.testing.expectEqualStrings("--tools", argv.items[0]);
    try std.testing.expectEqualStrings("read, grep, find, ls", argv.items[1]);
    try std.testing.expectEqualStrings("--exclude-tools", argv.items[2]);
    try std.testing.expectEqualStrings("bash", argv.items[3]);

    // The child runs in the parent's profile, or native when the parent is:
    // it does not see the parent's `--pi-profile` otherwise.
    var prof: std.ArrayListUnmanaged([]const u8) = .empty;
    defer prof.deinit(alloc);
    try profileArgs(alloc, &prof, .{ .id = "r", .prompt = "p", .pi_profile = "/profiles/isolated" });
    try std.testing.expectEqual(@as(usize, 2), prof.items.len);
    try std.testing.expectEqualStrings("--pi-profile", prof.items[0]);
    try std.testing.expectEqualStrings("/profiles/isolated", prof.items[1]);
    prof.clearRetainingCapacity();
    try profileArgs(alloc, &prof, .{ .id = "r", .prompt = "p", .native = true });
    try std.testing.expectEqual(@as(usize, 1), prof.items.len);
    try std.testing.expectEqualStrings("--native", prof.items[0]);
    prof.clearRetainingCapacity();
    try profileArgs(alloc, &prof, .{ .id = "r", .prompt = "p" });
    try std.testing.expectEqual(@as(usize, 0), prof.items.len);

    // The model arrives as it is named, with a colon in the id and without.
    for ([_]struct { agent.Run, []const u8, ?@import("args.zig").ThinkingLevel, bool }{
        .{ .{ .id = "r", .prompt = "p", .model = "v/flash:0731" }, "v/flash:0731", null, false },
        .{ .{ .id = "r", .prompt = "p", .model = "v/flash:0731:high", .private = true }, "v/flash:0731", .high, true },
        .{ .{ .id = "r", .prompt = "p", .model = "v/plain", .private = true }, "v/plain", null, true },
    }) |case| {
        prof.clearRetainingCapacity();
        try modelArgs(alloc, &prof, case[0]);
        const got = try @import("args.zig").parse(prof.items);
        try std.testing.expectEqualStrings(case[1], got.model.?);
        try std.testing.expectEqual(case[2], got.model_thinking);
        try std.testing.expectEqual(case[3], got.private);
    }

    // The child's own parser takes the list: only the named built-ins remain.
    var cmd = try cli.parse(alloc, tmp.dir, &.{ "--tools", "read,grep", "--print", "hi" }, .{});
    defer cmd.deinit(alloc);
    const tools = core.tools.builtin;
    switch (cmd) {
        .run => |run_cmd| try std.testing.expectEqual(tools.mask_read | tools.mask_grep, run_cmd.tool_mask),
        else => return error.TestUnexpectedResult,
    }
}

test "P20-A a child of an agent with a refinement overlay gets the overlay appended after its role" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(cwd);

    var argv: std.ArrayListUnmanaged([]const u8) = .empty;
    defer argv.deinit(alloc);
    // No overlay file: nothing is appended.
    try std.testing.expect((try appendOverlayArgs(alloc, &argv, cwd, "worker")) == null);
    try std.testing.expectEqual(@as(usize, 0), argv.items.len);

    // The file `/subagents-refine` writes.
    const path = (try refine.pathFor(alloc, cwd, "worker")).?;
    defer alloc.free(path);
    const bytes = try refine.serialize(alloc, .{
        .metadata = .{
            .agent = "worker",
            .revision = 1,
            .updatedAt = "2026-11-04T00:00:00.000Z",
            .base = .{ .source = "user", .filePath = "agents/worker.md", .systemPromptSha256 = "00" },
            .evidence = .{},
        },
        .current = "- Be brief.",
        .snapshots = &.{},
    });
    defer alloc.free(bytes);
    try iog.makePath(std.Io.Dir.cwd(), std.fs.path.dirname(path).?);
    {
        const file = try iog.createFileAbsolute(path, .{ .truncate = true });
        defer iog.close(file);
        try iog.fileWriteAll(file, bytes);
    }

    const text = (try appendOverlayArgs(alloc, &argv, cwd, "worker")) orelse return error.TestUnexpectedResult;
    defer alloc.free(text);
    try std.testing.expectEqual(@as(usize, 2), argv.items.len);
    try std.testing.expectEqualStrings("--append-system-prompt", argv.items[0]);
    try std.testing.expectEqualStrings(text, argv.items[1]);
    try std.testing.expect(std.mem.startsWith(u8, text, "<pi-subagents-refinement agent=\"worker\" source="));
    try std.testing.expect(std.mem.endsWith(u8, text, "\n\n- Be brief.\n</pi-subagents-refinement>"));
    // An agent without a file of its own gets none.
    try std.testing.expect((try appendOverlayArgs(alloc, &argv, cwd, "scout")) == null);
    try std.testing.expectEqual(@as(usize, 2), argv.items.len);
}

test "P20 child turn releases parsed records on success and allocation failure" {
    const native =
        \\{"type":"provider","event":{"text":"native","tool_call":{"name":"read"}}}
    ;
    const pi =
        \\{"type":"message_end","message":{"role":"assistant","content":[{"type":"text","text":"first"}]}}
        \\{"type":"message_end","message":{"role":"assistant","content":[{"type":"text","text":"last"}]}}
    ;
    const Case = struct {
        fn check(alloc: std.mem.Allocator, bytes: []const u8, want: []const u8) !void {
            const turn = try Turn.parse(alloc, bytes);
            defer alloc.free(turn.text);
            try std.testing.expectEqualStrings(want, turn.text);
        }
    };
    // Exercise a failed shrink of both the text and the tool list.
    var stable = std.testing.FailingAllocator.init(std.testing.allocator, .{ .resize_fail_index = 0 });
    try std.testing.checkAllAllocationFailures(stable.allocator(), Case.check, .{ native, "native" });
    try std.testing.checkAllAllocationFailures(stable.allocator(), Case.check, .{ native ++ "\n" ++ pi, "last" });
}

test "P20 child turn owns repeated steer text without reallocating each prefix" {
    var counter = std.testing.FailingAllocator.init(std.testing.allocator, .{ .resize_fail_index = 0 });
    const alloc = counter.allocator();
    {
        var answer: std.ArrayListUnmanaged(u8) = .fromOwnedSlice(try alloc.dupe(u8, "first"));
        defer answer.deinit(alloc);
        const chunk: [256]u8 = @splat('x');
        for (0..64) |_| try appendSteer(alloc, &answer, &chunk);
        var parts = std.mem.splitSequence(u8, answer.items, "\n\n");
        try std.testing.expectEqualStrings("first", parts.next().?);
        for (0..64) |_| try std.testing.expectEqualStrings(&chunk, parts.next().?);
        try std.testing.expect(parts.next() == null);
        // Count cumulative allocations with in-place growth disabled. Copying
        // each prefix costs over 32 times the size of this answer.
        try std.testing.expect(counter.allocated_bytes < 8 * answer.items.len);
    }
    try std.testing.expectEqual(counter.allocated_bytes, counter.freed_bytes);
}

test "P20 child turn keeps its answer intact if a steer cannot fit" {
    var fail_alloc = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 1, .resize_fail_index = 0 });
    const alloc = fail_alloc.allocator();
    var answer: std.ArrayListUnmanaged(u8) = .fromOwnedSlice(try alloc.dupe(u8, "first"));
    defer answer.deinit(alloc);
    try std.testing.expectError(error.OutOfMemory, appendSteer(alloc, &answer, "next"));
    try std.testing.expectEqualStrings("first", answer.items);
}

test "P20 a reused child answers its second run" {
    const a = std.testing.allocator;
    var buf: [4096]u8 = undefined;
    var w = iog.writerFixed(&buf);
    var ch = Channel{ .alloc = a, .writer = &w };
    var inbox = Inbox{ .alloc = a, .channel = &ch };
    defer inbox.deinit();
    try std.testing.expectEqual(WatchEnd.eof, try feedInbox(&inbox, &.{
        .{ .run = .{ .id = "r1", .prompt = "a" } },
        .{ .run = .{ .id = "r2", .prompt = "b" } },
        .{ .run = .{ .id = "r3", .prompt = "c" } },
        .{ .run = .{ .id = "r4", .prompt = "d" } },
    }));
    try ch.sendAnswer("r1", "one");
    try ch.sendError("r1", "late_error", "must not replace its answer");
    inbox.finishRun();
    try ch.sendAnswer("r2", "two");
    try ch.sendAnswer("r2", "duplicate");
    inbox.finishRun();
    try ch.sendError("r3", "child_failed", "x");
    try ch.sendAnswer("r3", "late answer");
    inbox.finishRun();
    try ch.sendError("r4", "child_failed", "y");
    try ch.sendError("r4", "duplicate_error", "must not repeat");
    inbox.finishRun();
    var lines = std.mem.splitScalar(u8, w.buffered(), '\n');
    var frames: usize = 0;
    var answers: usize = 0;
    var completed: usize = 0;
    var failed: usize = 0;
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        var decoded = try agent.decodeSlice(a, line);
        defer decoded.deinit();
        const frame = decoded.value;
        frames += 1;
        switch (frame.msg) {
            .out => |out| {
                answers += 1;
                try std.testing.expectEqualStrings(if (answers == 1) "r1" else "r2", out.id);
                try std.testing.expectEqualStrings(if (answers == 1) "one" else "two", out.text);
            },
            .done => |done| {
                completed += 1;
                try std.testing.expectEqualStrings(if (completed == 1) "r1" else "r2", done.id);
                try std.testing.expectEqual(agent.Stop.done, done.stop);
            },
            .err => |err| {
                failed += 1;
                try std.testing.expectEqualStrings(if (failed == 1) "r3" else "r4", err.id.?);
                try std.testing.expectEqualStrings("child_failed", err.code);
            },
            else => return error.UnexpectedChildFrame,
        }
    }
    try std.testing.expectEqual(@as(usize, 6), frames);
    try std.testing.expectEqual(@as(usize, 2), answers);
    try std.testing.expectEqual(@as(usize, 2), completed);
    try std.testing.expectEqual(@as(usize, 2), failed);
}

test "P20 a malformed frame from the parent is reported, not dropped" {
    const a = std.testing.allocator;
    var out_buf: [4096]u8 = undefined;
    var w = iog.writerFixed(&out_buf);
    var ch = Channel{ .alloc = a, .writer = &w };
    var inbox = Inbox{ .alloc = a, .channel = &ch };
    defer inbox.deinit();
    var r = iog.readerFixed("{not json\n" ++
        "{\"protocol_version\":99,\"seq\":1,\"msg\":{\"run\":{\"id\":\"r9\",\"prompt\":\"p\"}}}\n");
    // The watcher loop over any reader: a frame that does not decode is an
    // error frame (fatal, id null) so the parent's run ends instead of
    // waiting for its deadline.
    const end = watchFrames(&r, &inbox);
    try std.testing.expectEqual(WatchEnd.eof, end);
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, w.buffered(), "\"bad_frame\""));
    try std.testing.expectEqual(@as(usize, 0), inbox.runs.items.len);
    try std.testing.expect(inbox.closed);
}

test "P20 a valid run and a cancel are routed by the watcher loop" {
    const a = std.testing.allocator;
    var out_buf: [4096]u8 = undefined;
    var w = iog.writerFixed(&out_buf);
    var ch = Channel{ .alloc = a, .writer = &w };
    var inbox = Inbox{ .alloc = a, .channel = &ch };
    defer inbox.deinit();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const run_line = try agent.encodeLineAlloc(arena.allocator(), .init(1, .{ .run = .{ .id = "r1", .prompt = "p" } }));
    const cancel_line = try agent.encodeLineAlloc(arena.allocator(), .init(2, .{ .cancel = .{ .id = "r1" } }));
    const all = try std.mem.concat(arena.allocator(), u8, &.{ run_line, cancel_line });
    var r = iog.readerFixed(all);
    const end = watchFrames(&r, &inbox);
    try std.testing.expectEqual(WatchEnd.canceled, end);
    try std.testing.expectEqual(@as(usize, 1), inbox.runs.items.len);
    try std.testing.expect(std.mem.indexOf(u8, w.buffered(), "\"canceled\"") != null);
}

test "P20 child turn releases the budget nudge if checkpoint preparation fails" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, struct {
        fn check(alloc: std.mem.Allocator) !void {
            var state: LiveHooks = .{
                .alloc = alloc,
                .nudge = try alloc.dupe(u8, "soft limit"),
                .deadline_ms = 1,
                .checkpoint_ms = 1,
                .armed = true,
            };
            defer state.deinit();
            var arena = std.heap.ArenaAllocator.init(alloc);
            defer arena.deinit();
            _ = try LiveHooks.prepareRequest(&state, &.{
                .alloc = arena.allocator(),
                .msgs = &.{},
                .model = "test",
                .thinking_level = "off",
            });
            try std.testing.expect(state.nudge == null);
        }
    }.check, .{});
}

test "P20 child budget uses the public plugin name rather than the plugin kind" {
    var counter = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    const a = counter.allocator();
    var state: LiveHooks = .{
        .alloc = a,
        .gate = .{ .budget = .{ .hard = 1, .block = .{ .names = &.{"todo_write"} } } },
    };
    defer state.deinit();
    const call: core.tools.Call = .{
        .id = "plugin",
        .kind = .plugin,
        .src = .model,
        .at_ms = 0,
        .args = .{ .plugin = .{ .name = "todo_write", .args_json = "{}" } },
    };
    try std.testing.expect((try LiveHooks.beforeTool(&state, "todo_write", call)) == null);
    const reason = (try LiveHooks.beforeTool(&state, "todo_write", call)).?;
    try std.testing.expect(std.mem.indexOf(u8, reason, "'todo_write' tool is blocked") != null);
    // Runtime results borrow each denial through the end of the run, even
    // if another tool has already reached its budget check.
    const next = (try LiveHooks.beforeTool(&state, "todo_write", call)).?;
    try std.testing.expect(counter.allocated_bytes - counter.freed_bytes >= reason.len + next.len);
    try std.testing.expect(std.mem.indexOf(u8, reason, "after 2 tool calls") != null);
}

test "P20 child watcher accepts a request larger than the read buffer and releases pending frames" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const prompt = try a.alloc(u8, 24 * 1024);
    defer a.free(prompt);
    @memset(prompt, 'z');
    const raw = try agent.encodeLineAlloc(a, .init(1, .{ .run = .{ .id = "r1", .prompt = prompt } }));
    defer a.free(raw);
    const steer = try agent.encodeLineAlloc(a, .init(2, .{ .steer = .{ .id = "r1", .text = "check again" } }));
    defer a.free(steer);
    const all = try std.mem.concat(a, u8, &.{ raw, steer });
    defer a.free(all);
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "requests", .data = all });
    const file = try tmp.dir.openFile(iog.get(), "requests", .{ .mode = .read_only });
    defer file.close(iog.get());
    var buf: [4096]u8 = undefined;
    var reader = file.readerStreaming(iog.get(), &buf);
    var out_buf: [4096]u8 = undefined;
    var w = iog.writerFixed(&out_buf);
    var ch = Channel{ .alloc = a, .writer = &w };
    var inbox = Inbox{ .alloc = a, .channel = &ch };
    defer inbox.deinit();
    try std.testing.expectEqual(WatchEnd.eof, watchFrames(&reader.interface, &inbox));
    try std.testing.expectEqual(@as(usize, 1), inbox.runs.items.len);
    @memset(&buf, 0);
    const req = (try inbox.nextRun()) orelse return error.MissingRun;
    try std.testing.expectEqualStrings(prompt, req.prompt);
    const queued = inbox.takeSteer() orelse return error.MissingSteer;
    defer queued.deinit();
    try std.testing.expectEqualStrings("check again", queued.value.msg.steer.text);
    try std.testing.expect(inbox.takeSteer() == null);
    try inbox.queue(try agent.decodeSlice(a, steer));
    try std.testing.expect(inbox.takeSteer() == null);
    inbox.finishRun();
}

test "P20 child watcher reports an oversized frame instead of silently ending the stream" {
    const a = std.testing.allocator;
    var raw = try a.alloc(u8, agent.max_frame_len + 2);
    defer a.free(raw);
    @memset(raw, 'x');
    raw[raw.len - 1] = '\n';
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "oversize", .data = raw });
    const file = try tmp.dir.openFile(iog.get(), "oversize", .{ .mode = .read_only });
    defer file.close(iog.get());
    var buf: [4096]u8 = undefined;
    var reader = file.readerStreaming(iog.get(), &buf);
    var out_buf: [4096]u8 = undefined;
    var w = iog.writerFixed(&out_buf);
    var ch = Channel{ .alloc = a, .writer = &w };
    var inbox = Inbox{ .alloc = a, .channel = &ch };
    defer inbox.deinit();
    try std.testing.expectEqual(WatchEnd.eof, watchFrames(&reader.interface, &inbox));
    try std.testing.expect(std.mem.indexOf(u8, w.buffered(), "FrameTooLarge") != null);
    try std.testing.expect(inbox.closed);
}

fn expectInboxFrames(alloc: std.mem.Allocator) !void {
    var w = iog.writerFixed(&.{});
    var ch = Channel{ .alloc = alloc, .writer = &w };
    var inbox = Inbox{ .alloc = alloc, .channel = &ch };
    defer inbox.deinit();
    const msgs = [_]agent.Msg{
        .{ .run = .{ .id = "first", .prompt = "a" } },
        .{ .run = .{ .id = "next", .prompt = "b" } },
        .{ .steer = .{ .id = "next", .text = "b1" } },
        .{ .steer = .{ .id = "first", .text = "a1" } },
        .{ .steer = .{ .id = "first", .text = "discard on failure" } },
        .{ .steer = .{ .id = "next", .text = "b2" } },
        .{ .steer = .{ .id = "expired", .text = "unused" } },
    };
    for (msgs, 1..) |msg, seq| {
        const encoded = try agent.encodeLineAlloc(std.testing.allocator, .init(@intCast(seq), msg));
        defer std.testing.allocator.free(encoded);
        try inbox.queue(try agent.decodeSlice(alloc, encoded));
    }
    inbox.close();
    try std.testing.expectEqualStrings("first", (try inbox.nextRun()).?.id);
    {
        const steer = inbox.takeSteer().?;
        defer steer.deinit();
        try std.testing.expectEqualStrings("a1", steer.value.msg.steer.text);
    }
    // The first request failed while it still had a queued steer.
    inbox.finishRun();
    try std.testing.expectEqualStrings("b", (try inbox.nextRun()).?.prompt);
    for ([_][]const u8{ "b1", "b2" }) |expected| {
        const steer = inbox.takeSteer().?;
        defer steer.deinit();
        try std.testing.expectEqualStrings(expected, steer.value.msg.steer.text);
    }
    try std.testing.expect(inbox.takeSteer() == null);
    inbox.finishRun();
    try std.testing.expect(try inbox.nextRun() == null);
}

test "P20 child watcher releases runs and isolates failed and pipelined steers on allocation failure" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, expectInboxFrames, .{});
}

test "P20 child watcher releases every consumed request before shutdown" {
    var counter = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    const a = counter.allocator();
    var out_buf: [4096]u8 = undefined;
    var w = iog.writerFixed(&out_buf);
    var ch = Channel{ .alloc = a, .writer = &w };
    var inbox = Inbox{ .alloc = a, .channel = &ch };
    defer inbox.deinit();
    const request_line = try agent.encodeLineAlloc(a, .init(1, .{ .run = .{ .id = "r", .prompt = "prompt" } }));
    defer a.free(request_line);
    const steer = try agent.encodeLineAlloc(a, .init(2, .{ .steer = .{ .id = "r", .text = "extra" } }));
    defer a.free(steer);
    const input = try std.mem.concat(a, u8, &.{ request_line, steer });
    defer a.free(input);
    var held: ?usize = null;
    for (0..64) |_| {
        var reader = iog.readerFixed(input);
        try std.testing.expectEqual(WatchEnd.eof, watchFrames(&reader, &inbox));
        try std.testing.expectEqualStrings("prompt", (try inbox.nextRun()).?.prompt);
        const msg = inbox.takeSteer().?;
        try std.testing.expectEqualStrings("extra", msg.value.msg.steer.text);
        msg.deinit();
        inbox.finishRun();
        const used = counter.allocated_bytes - counter.freed_bytes;
        if (held) |n| try std.testing.expectEqual(n, used);
        held = used;
    }
}

test "PZZ fleet child streams only visible deltas and retains one final answer" {
    const Case = struct {
        fn check(a: std.mem.Allocator) !void {
            var buf: [2048]u8 = undefined;
            var w = iog.writerFixed(&buf);
            var ch = Channel{ .alloc = a, .writer = &w };
            var stream = EventWriter.init(a, &ch, "r");
            defer stream.deinit();
            const hidden =
                \\{"type":"message_update","assistantMessageEvent":{"type":"thinking_delta","delta":"NEVER"}}
                \\{"type":"message_update","assistantMessageEvent":{"type":"toolcall_delta","delta":"SECRET"}}
                \\
            ;
            const change =
                \\{"type":"message_update","assistantMessageEvent":{"type":"text_delta","delta":"wave海"}}
                \\
            ;
            const end =
                \\{"type":"message_end","message":{"role":"assistant","content":[{"type":"text","text":"wave海!"}],"usage":{"input":12,"output":2}}}
            ;
            try stream.append(hidden);
            try std.testing.expectEqual(@as(usize, 0), w.buffered().len);
            const split = std.mem.indexOf(u8, change, "海").? + 1;
            try stream.append(change[0..split]);
            try std.testing.expectEqual(@as(usize, 0), w.buffered().len);
            try stream.append(change[split..]);
            try std.testing.expect(std.mem.indexOf(u8, w.buffered(), "preview") != null);
            try std.testing.expect(std.mem.indexOf(u8, w.buffered(), "wave") != null);
            try std.testing.expect(std.mem.indexOf(u8, w.buffered(), "NEVER") == null);
            try std.testing.expect(std.mem.indexOf(u8, w.buffered(), "SECRET") == null);
            try stream.append(end);
            const turn = try stream.finish();
            defer a.free(turn.text);
            try std.testing.expectEqualStrings("wave海!", turn.text);
            try std.testing.expectEqual(@as(u64, 2), turn.usage.output);
        }
    };
    var stable = std.testing.FailingAllocator.init(std.testing.allocator, .{ .resize_fail_index = 0 });
    try std.testing.checkAllAllocationFailures(stable.allocator(), Case.check, .{});
}

test "PZZ fleet child bounds UTF-8 previews and suppresses updates after cancellation" {
    const a = std.testing.allocator;
    var buf: [32768]u8 = undefined;
    var w = iog.writerFixed(&buf);
    var ch = Channel{ .alloc = a, .writer = &w };
    var stream = EventWriter.init(a, &ch, "r");
    defer stream.deinit();
    const first = "{\"type\":\"provider\",\"event\":{\"text\":\"prefix\"}}\n";
    try stream.writer.writeAll(first);
    stream.next_preview_ms = 0;
    try stream.writer.writeAll("{\"type\":\"provider\",\"event\":{\"text\":\"");
    const wide: [22000][3]u8 = @splat("海".*);
    try stream.writer.writeAll(std.mem.asBytes(&wide));
    try stream.writer.writeAll("\"}}\n");
    try std.testing.expectEqual(@as(usize, 0), stream.line.capacity);
    try std.testing.expectEqualStrings(std.mem.asBytes(&wide)[0 .. 1365 * 3], stream.preview[0..stream.used]);
    try ch.sendCancel("r");
    const size = w.buffered().len;
    stream.next_preview_ms = 0;
    try stream.writer.writeAll(first);
    try ch.send(.{ .usage = .{ .id = "r", .usage = .{} } });
    try std.testing.expectEqual(size, w.buffered().len);
    const turn = try stream.finish();
    defer a.free(turn.text);
    try std.testing.expectEqual(@as(usize, 66012), turn.text.len);
}

test "PZZ activity a child reports its tools and tokens only to a parent that asked" {
    const a = std.testing.allocator;
    const records =
        "{\"type\":\"tool_execution_start\",\"toolCallId\":\"1\",\"toolName\":\"read\",\"args\":{\"limit\":5,\"path\":\"src/a\\\"b.zig\"}}\n" ++
        "{\"type\":\"message_end\",\"message\":{\"role\":\"user\",\"usage\":{\"input\":7}}}\n" ++
        "{\"type\":\"message_end\",\"message\":{\"role\":\"assistant\",\"content\":[],\"usage\":{\"input\":1000,\"output\":50,\"cacheRead\":200}}}\n" ++
        "{\"type\":\"provider\",\"event\":{\"tool_call\":{\"id\":\"2\",\"name\":\"bash\",\"args\":\"{\\\"command\\\":\\\"zig build\\\\nls\\\"}\"}}}\n";
    for ([_]bool{ false, true }) |asked| {
        var buf: [8192]u8 = undefined;
        var w = iog.writerFixed(&buf);
        var ch = Channel{ .alloc = a, .writer = &w };
        var stream = EventWriter.init(a, &ch, "r");
        defer stream.deinit();
        stream.report = asked;
        try stream.writer.writeAll(records);
        if (!asked) {
            try std.testing.expectEqual(@as(usize, 0), w.buffered().len);
            continue;
        }
        const want = [_]agent.Activity{
            .{ .tool = "read", .detail = "src/a\"b.zig", .tools = 1 },
            .{ .tool = "read", .detail = "src/a\"b.zig", .tools = 1, .tokens = 1250 },
            .{ .tool = "bash", .detail = "zig build", .tools = 2, .tokens = 1250 },
        };
        var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, w.buffered(), "\n"), '\n');
        for (want) |expected| {
            const frame = try agent.decodeSlice(a, lines.next() orelse return error.MissingFrame);
            defer frame.deinit();
            try std.testing.expectEqual(agent.OutputKind.activity, frame.value.msg.out.kind);
            const got = try std.json.parseFromSlice(agent.Activity, a, frame.value.msg.out.text, .{});
            defer got.deinit();
            try std.testing.expectEqualDeep(expected, got.value);
        }
        try std.testing.expect(lines.next() == null);
    }
}

test "RETRY a child whose last request failed passes on what the server said, and a later answer clears it" {
    const a = std.testing.allocator;
    const refusal = "{\"type\":\"message_end\",\"message\":{\"role\":\"assistant\",\"content\":[],\"stopReason\":\"error\",\"errorMessage\":\"503: no lane\"}}\n";
    const answer = "{\"type\":\"message_end\",\"message\":{\"role\":\"assistant\",\"content\":[{\"type\":\"text\",\"text\":\"fine\"}],\"stopReason\":\"stop\",\"usage\":{\"input\":7}}}\n";
    for ([_]struct { records: []const u8, failed: bool, text: []const u8, used: u64 = 0 }{
        .{ .records = refusal, .failed = true, .text = "503: no lane" },
        .{ .records = refusal ++ answer, .failed = false, .text = "fine", .used = 7 },
        .{ .records = answer ++ refusal, .failed = true, .text = "503: no lane", .used = 7 },
        .{ .records = "{\"type\":\"provider\",\"event\":{\"err\":\"500 down\"}}\n", .failed = true, .text = "500 down" },
    }) |case| {
        var buf: [4096]u8 = undefined;
        var w = iog.writerFixed(&buf);
        var ch = Channel{ .alloc = a, .writer = &w };
        var stream = EventWriter.init(a, &ch, "r");
        defer stream.deinit();
        try stream.writer.writeAll(case.records);
        const turn = try stream.finish();
        defer a.free(turn.text);
        try std.testing.expectEqual(case.failed, turn.failed);
        try std.testing.expectEqual(case.used, turn.usage.input);
        try std.testing.expectEqualStrings(case.text, turn.text);
    }
}

test "RETRY a child that waits to ask again says so, with the reason" {
    const a = std.testing.allocator;
    var buf: [8192]u8 = undefined;
    var w = iog.writerFixed(&buf);
    var ch = Channel{ .alloc = a, .writer = &w };
    var stream = EventWriter.init(a, &ch, "r");
    defer stream.deinit();
    stream.report = true;
    try stream.writer.writeAll("{\"type\":\"auto_retry_end\",\"success\":true,\"attempt\":1}\n" ++
        "{\"type\":\"auto_retry_start\",\"attempt\":2,\"maxAttempts\":8,\"delayMs\":3200,\"errorMessage\":\"503: {\\\"message\\\":\\\"All lanes are busy\\\",\\\"type\\\":\\\"api_error\\\"}\"}\n" ++
        "{\"type\":\"turn_start\"}\n" ++
        "{\"type\":\"auto_retry_end\",\"success\":true,\"attempt\":2}\n");
    var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, w.buffered(), "\n"), '\n');
    for ([_]agent.Activity{ .{ .tool = agent.Activity.retrying, .detail = "in 4s: All lanes are busy" }, .{} }) |expected| {
        const frame = try agent.decodeSlice(a, lines.next() orelse return error.MissingFrame);
        defer frame.deinit();
        const got = try std.json.parseFromSlice(agent.Activity, a, frame.value.msg.out.text, .{});
        defer got.deinit();
        try std.testing.expectEqualDeep(expected, got.value);
    }
    try std.testing.expect(lines.next() == null);
}

test "PZZ fleet broken preview sink propagates the original error" {
    var w = iog.writerFixed(&.{});
    var ch = Channel{ .alloc = std.testing.allocator, .writer = &w };
    var stream = EventWriter.init(std.testing.allocator, &ch, "r");
    defer stream.deinit();
    try std.testing.expectError(error.WriteFailed, stream.writer.writeAll("{\"type\":\"provider\",\"event\":{\"text\":\"yes\"}}\n"));
    try std.testing.expectError(error.WriteFailed, stream.finish());
}

test "PZZ fleet tool-only answer emits a valid terminal frame without empty output" {
    const a = std.testing.allocator;
    var buf: [2048]u8 = undefined;
    var writer = iog.writerFixed(&buf);
    var channel = Channel{ .alloc = a, .writer = &writer };
    try channel.sendAnswer("tool", "");
    const frame = try agent.decodeSlice(a, std.mem.trimEnd(u8, writer.buffered(), "\n"));
    defer frame.deinit();
    try std.testing.expect(frame.value.msg == .done);
    try std.testing.expectEqualStrings("tool", frame.value.msg.done.id);
    try std.testing.expectEqual(agent.Stop.done, frame.value.msg.done.stop);
}

fn feedInbox(inbox: *Inbox, msgs: []const agent.Msg) !WatchEnd {
    const a = std.testing.allocator;
    var bytes: std.Io.Writer.Allocating = .init(a);
    defer bytes.deinit();
    for (msgs, 1..) |msg, n| {
        const line = try agent.encodeLineAlloc(a, .init(@intCast(n), msg));
        defer a.free(line);
        try bytes.writer.writeAll(line);
    }
    var reader = iog.readerFixed(bytes.writer.buffered());
    return watchFrames(&reader, inbox);
}

test "PZZ fleet child ignores stale cancels during and between runs" {
    const a = std.testing.allocator;
    var buf: [2048]u8 = undefined;
    var writer = iog.writerFixed(&buf);
    var ch = Channel{ .alloc = a, .writer = &writer };
    var inbox = Inbox{ .alloc = a, .channel = &ch };
    defer inbox.deinit();
    try std.testing.expectEqual(WatchEnd.eof, try feedInbox(&inbox, &.{
        .{ .cancel = .{ .id = "missing" } },
        .{ .run = .{ .id = "first", .prompt = "a" } },
        .{ .run = .{ .id = "next", .prompt = "b" } },
        .{ .cancel = .{ .id = "missing" } },
    }));
    try std.testing.expectEqual(@as(usize, 0), writer.buffered().len);
    try std.testing.expectEqualStrings("first", (try inbox.nextRun()).?.id);
    try ch.sendAnswer("first", "ok");
    const size = writer.buffered().len;
    try std.testing.expectEqual(WatchEnd.eof, try feedInbox(&inbox, &.{
        .{ .cancel = .{ .id = "first" } },
    }));
    inbox.finishRun();
    try std.testing.expectEqual(WatchEnd.eof, try feedInbox(&inbox, &.{
        .{ .cancel = .{ .id = "first" } },
    }));
    try std.testing.expectEqual(size, writer.buffered().len);
    try std.testing.expectEqual(WatchEnd.canceled, try feedInbox(&inbox, &.{
        .{ .cancel = .{ .id = "next" } },
    }));
    const last = try agent.decodeSlice(a, std.mem.trimEnd(u8, writer.buffered()[size..], "\n"));
    defer last.deinit();
    try std.testing.expectEqualStrings("next", last.value.msg.done.id);
    try std.testing.expectEqual(agent.Stop.canceled, last.value.msg.done.stop);
}

test "PZZ fleet child reports canceled and overloaded jobs in admission order" {
    const a = std.testing.allocator;
    var buf: [2048]u8 = undefined;
    var writer = iog.writerFixed(&buf);
    var ch = Channel{ .alloc = a, .writer = &writer };
    var inbox = Inbox{ .alloc = a, .channel = &ch, .max_frames = 4 };
    defer inbox.deinit();
    try std.testing.expectEqual(WatchEnd.eof, try feedInbox(&inbox, &.{
        .{ .run = .{ .id = "first", .prompt = "a" } },
        .{ .run = .{ .id = "second", .prompt = "b" } },
        .{ .run = .{ .id = "third", .prompt = "c" } },
        .{ .steer = .{ .id = "third", .text = "accepted" } },
        .{ .steer = .{ .id = "third", .text = "too many" } },
        .{ .run = .{ .id = "fourth", .prompt = "d" } },
        .{ .run = .{ .id = "fifth", .prompt = "e" } },
        .{ .cancel = .{ .id = "second" } },
    }));
    try std.testing.expectEqual(@as(usize, 4), inbox.frames);
    try std.testing.expectEqual(@as(usize, 0), writer.buffered().len);
    const first = (try inbox.nextRun()).?;
    try std.testing.expectEqualStrings("first", first.id);
    try ch.sendAnswer(first.id, "");
    inbox.finishRun();
    try std.testing.expect(!try inbox.cancel("second"));
    try std.testing.expectError(error.InboxFull, inbox.nextRun());
    try std.testing.expectEqual(@as(usize, 0), inbox.frames);
    try std.testing.expectEqual(@as(usize, 0), inbox.bytes);
    var lines = std.mem.tokenizeScalar(u8, writer.buffered(), '\n');
    for (0..4) |i| {
        const frame = try agent.decodeSlice(a, lines.next() orelse return error.MissingTerminal);
        defer frame.deinit();
        switch (i) {
            0, 1 => {
                try std.testing.expect(frame.value.msg == .done);
                const done = frame.value.msg.done;
                try std.testing.expectEqualStrings(if (i == 0) "first" else "second", done.id);
                try std.testing.expectEqual(if (i == 0) agent.Stop.done else agent.Stop.canceled, done.stop);
            },
            else => {
                try std.testing.expect(frame.value.msg == .err);
                const err = frame.value.msg.err;
                try std.testing.expectEqualStrings("child_overloaded", err.code);
                if (i == 2) {
                    try std.testing.expectEqualStrings("third", err.id.?);
                } else {
                    try std.testing.expect(err.id == null and err.fatal);
                }
            },
        }
    }
    try std.testing.expect(lines.next() == null);
}

test "PZZ fleet child releases decoded capacity and rejects aggregate steer overflow" {
    const a = std.testing.allocator;
    var buf: [2048]u8 = undefined;
    var writer = iog.writerFixed(&buf);
    var ch = Channel{ .alloc = a, .writer = &writer };
    var inbox = Inbox{ .alloc = a, .channel = &ch };
    defer inbox.deinit();
    try std.testing.expectEqual(WatchEnd.eof, try feedInbox(&inbox, &.{
        .{ .run = .{ .id = "job", .prompt = "hello", .system_prompt = "role" } },
    }));
    const req = (try inbox.nextRun()).?;
    const run_bytes = inbox.bytes;
    const raw = try agent.encodeLineAlloc(a, .init(2, .{ .steer = .{ .id = "job", .text = "again" } }));
    defer a.free(raw);
    const steer = try agent.decodeSlice(a, raw);
    inbox.max_bytes = run_bytes + steer.arena.queryCapacity();
    try inbox.queue(steer);
    try std.testing.expectEqual(inbox.max_bytes, inbox.bytes);
    const taken = inbox.takeSteer() orelse return error.MissingSteer;
    taken.deinit();
    try std.testing.expectEqual(run_bytes, inbox.bytes);
    try inbox.queue(try agent.decodeSlice(a, raw));
    try inbox.queue(try agent.decodeSlice(a, raw));
    try std.testing.expectEqual(inbox.max_bytes, inbox.bytes);
    try std.testing.expect(inbox.takeSteer() == null);
    try std.testing.expect(try inbox.reject(req.id));
    inbox.finishRun();
    try std.testing.expectEqual(@as(usize, 0), inbox.bytes);
    try std.testing.expectEqual(@as(usize, 0), inbox.frames);
    try std.testing.expect(try inbox.nextRun() == null);
    const frame = try agent.decodeSlice(a, std.mem.trimEnd(u8, writer.buffered(), "\n"));
    defer frame.deinit();
    try std.testing.expect(frame.value.msg == .err);
    try std.testing.expectEqualStrings("job", frame.value.msg.err.id.?);
    try std.testing.expectEqualStrings("child_overloaded", frame.value.msg.err.code);
}

test "PZZ fleet child still reads cancellation through a full inbox" {
    const a = std.testing.allocator;
    var buf: [2048]u8 = undefined;
    var writer = iog.writerFixed(&buf);
    var ch = Channel{ .alloc = a, .writer = &writer };
    var inbox = Inbox{ .alloc = a, .channel = &ch, .max_frames = 2 };
    defer inbox.deinit();
    try std.testing.expectEqual(WatchEnd.canceled, try feedInbox(&inbox, &.{
        .{ .run = .{ .id = "first", .prompt = "a" } },
        .{ .steer = .{ .id = "first", .text = "already queued" } },
        .{ .run = .{ .id = "excess", .prompt = "b" } },
        .{ .cancel = .{ .id = "excess" } },
        .{ .cancel = .{ .id = "first" } },
    }));
    try std.testing.expect(try inbox.nextRun() == null);
    try std.testing.expect(inbox.takeSteer() == null);
    const frame = try agent.decodeSlice(a, std.mem.trimEnd(u8, writer.buffered(), "\n"));
    defer frame.deinit();
    try std.testing.expect(frame.value.msg == .done);
    try std.testing.expectEqualStrings("first", frame.value.msg.done.id);
    try std.testing.expectEqual(agent.Stop.canceled, frame.value.msg.done.stop);
}
