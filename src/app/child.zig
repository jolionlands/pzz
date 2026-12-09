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
//! the turn the `run` frame names, and ends the turn with an `out` frame (the
//! answer) and a `done` frame.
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

    /// A new run starts: its own answer, error or cancel must be sent, even
    /// though the previous run of a reused child already ended.
    fn beginRun(self: *Channel) !void {
        self.mu.lock(iog.get()) catch return error.LockFailed;
        defer self.mu.unlock(iog.get());
        self.terminal = false;
    }

    /// Sends a frame of the protocol.
    fn send(self: *Channel, msg: agent.Msg) !void {
        self.mu.lock(iog.get()) catch return error.LockFailed;
        defer self.mu.unlock(iog.get());
        try self.sendLocked(msg);
    }

    /// Sends the frame that ends a canceled run. A run that was answered
    /// before the cancel arrived keeps its answer.
    fn sendCancel(self: *Channel, id: []const u8) !void {
        self.mu.lock(iog.get()) catch return error.LockFailed;
        defer self.mu.unlock(iog.get());
        if (self.terminal) return;
        self.terminal = true;
        try self.sendLocked(.{ .done = .{ .id = id, .stop = .canceled } });
    }

    /// Sends the answer of the run and the frame that ends it.
    fn sendAnswer(self: *Channel, id: []const u8, text: []const u8) !void {
        self.mu.lock(iog.get()) catch return error.LockFailed;
        defer self.mu.unlock(iog.get());
        if (self.terminal) return;
        self.terminal = true;
        try self.sendLocked(.{ .out = .{ .id = id, .kind = .text, .text = text } });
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

/// The frames the parent sent while the child works.
const Inbox = struct {
    alloc: std.mem.Allocator,
    mu: std.Io.Mutex = .init,
    /// The runs the parent asked for.
    runs: std.ArrayListUnmanaged(agent.Run) = .empty,
    /// The messages the parent steered the child with.
    steers: std.ArrayListUnmanaged([]const u8) = .empty,
    /// True when the parent closed the channel.
    closed: bool = false,

    /// Frees the queues (the frames themselves belong to the watcher's arena).
    fn deinit(self: *Inbox) void {
        self.runs.deinit(self.alloc);
        self.steers.deinit(self.alloc);
    }

    /// A frame that could not be queued is a lost run or steer: the error is
    /// returned so the watcher reports it and the child fails loudly.
    fn pushRun(self: *Inbox, req: agent.Run) !void {
        self.mu.lock(iog.get()) catch return error.LockFailed;
        defer self.mu.unlock(iog.get());
        try self.runs.append(self.alloc, req);
    }

    fn pushSteer(self: *Inbox, text: []const u8) !void {
        self.mu.lock(iog.get()) catch return error.LockFailed;
        defer self.mu.unlock(iog.get());
        try self.steers.append(self.alloc, text);
    }

    /// A failed lock would read as "closed" or "no work" and lose a run, so
    /// every inbox operation returns it instead.
    fn close(self: *Inbox) !void {
        self.mu.lock(iog.get()) catch return error.LockFailed;
        defer self.mu.unlock(iog.get());
        self.closed = true;
    }

    /// The next run the parent asked for, or null when the parent closed the
    /// channel and there is no run left.
    fn nextRun(self: *Inbox) !?agent.Run {
        while (true) {
            self.mu.lock(iog.get()) catch return error.LockFailed;
            if (self.runs.items.len > 0) {
                const req = self.runs.orderedRemove(0);
                self.mu.unlock(iog.get());
                return req;
            }
            if (self.closed) {
                self.mu.unlock(iog.get());
                return null;
            }
            self.mu.unlock(iog.get());
            try iog.sleepNs(2 * std.time.ns_per_ms);
        }
    }

    /// The next message the parent steered the child with, or null.
    fn takeSteer(self: *Inbox) !?[]const u8 {
        self.mu.lock(iog.get()) catch return error.LockFailed;
        defer self.mu.unlock(iog.get());
        if (self.steers.items.len == 0) return null;
        return self.steers.orderedRemove(0);
    }
};

/// What the watcher thread needs.
const WatcherCtx = struct {
    alloc: std.mem.Allocator,
    inbox: *Inbox,
    channel: *Channel,
};

/// Reads the frames the parent writes to the child's stdin.
///
/// The watcher owns the standard input of the child: the turn runs in the
/// main thread, and only the watcher reads what the parent sends, so a
/// cancel is seen while the child works.
fn watcherMain(ctx: *WatcherCtx) void {
    // The frames borrow this arena, and the main thread reads them after the
    // watcher is gone. The arena is therefore never freed: the child exits
    // as soon as the run is over.
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    const alloc = arena.allocator();
    var buf: [4096]u8 = undefined;
    const stdin_file = std.Io.File.stdin();
    var reader = stdin_file.readerStreaming(iog.get(), &buf);
    switch (watchFrames(alloc, &reader.interface, ctx.inbox, ctx.channel)) {
        // The run is over: the parent was told so, and the child stops. The
        // turn in the main thread dies with the process.
        .canceled => std.process.exit(0),
        .eof => {},
    }
}

/// How the watcher loop ended.
const WatchEnd = enum { eof, canceled };

/// The watcher loop over any reader: queues runs and steers, answers a
/// cancel, and closes the inbox when the parent closes the channel.
fn watchFrames(alloc: std.mem.Allocator, reader: *std.Io.Reader, inbox: *Inbox, channel: *Channel) WatchEnd {
    while (true) {
        // takeDelimiter consumes the '\n' it stops at, so the next read
        // starts at the first byte of the next frame.
        const raw = (reader.takeDelimiter('\n') catch break) orelse break;
        if (raw.len == 0) continue;
        // A frame that does not decode may be the run the parent waits on:
        // dropping it would leave the parent waiting for its deadline. The
        // parent is told with a fatal error frame without an id, which ends
        // its current run (`agent.recvErr`).
        const parsed = agent.decodeSlice(alloc, raw) catch |err| {
            channel.send(.{ .err = .{ .code = "bad_frame", .message = @errorName(err), .fatal = true } }) catch |e| dieOn("report a malformed frame", e);
            continue;
        };
        switch (parsed.value.msg) {
            .hello => {},
            .run => |req| inbox.pushRun(req) catch |err| dieOn("queue a run", err),
            .steer => |steer| inbox.pushSteer(steer.text) catch |err| dieOn("queue a steer", err),
            .cancel => |cancel| {
                channel.sendCancel(cancel.id) catch |err| dieOn("send the cancel frame", err);
                return .canceled;
            },
            else => {},
        }
    }
    inbox.close() catch |err| dieOn("close the inbox", err);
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
    /// Last denial text, owned until the next call or deinit.
    denial: ?[]u8 = null,
    /// Deadline checkpoint (`checkpointBeforeDeadlineMs`): once the run is
    /// within `checkpoint_ms` of `deadline_ms`, one steer asks for a wrap-up.
    start_ms: i64 = 0,
    deadline_ms: ?i64 = null,
    checkpoint_ms: ?i64 = null,
    checkpointed: bool = false,
    armed: bool = false,

    fn deinit(self: *LiveHooks) void {
        if (self.nudge) |n| self.alloc.free(n);
        if (self.denial) |d| self.alloc.free(d);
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
        if (self.denial) |old| self.alloc.free(old);
        self.denial = d.block_reason;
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
                        defer self.alloc.free(old);
                        defer self.alloc.free(m);
                        self.nudge = try std.fmt.allocPrint(self.alloc, "{s}\n\n{s}", .{ old, m });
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
    /// The answer of the turn.
    text: []u8 = "",
    /// The provider usage the turn's responses reported.
    usage: agent.Usage = .{},
    /// Why the turn failed, when it failed.
    err: ?[]const u8 = null,
};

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
fn runTurn(alloc: std.mem.Allocator, task: []const u8, req: agent.Run, limits: Args) !Turn {
    var argv: std.ArrayListUnmanaged([]const u8) = .empty;
    defer argv.deinit(alloc);
    // `--mode json` names the mode as `-p` does, and prints the records that
    // carry the usage of each response beside the text (`child_events.zig`).
    try argv.append(alloc, "--mode");
    try argv.append(alloc, "json");
    try argv.append(alloc, "--prompt");
    try argv.append(alloc, task);
    try argv.append(alloc, "--no-session");
    try profileArgs(alloc, &argv, req);
    if (req.model) |name| {
        try argv.append(alloc, "--model");
        try argv.append(alloc, name);
    }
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
            var out: std.Io.Writer.Allocating = .init(alloc);
            defer out.deinit();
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
                return .{ .err = @errorName(err) };
            };
            alloc.free(sid);
            var parsed = try events.parse(alloc, out.written());
            defer parsed.deinit(alloc);
            return .{ .text = try alloc.dupe(u8, parsed.text), .usage = parsed.usage };
        },
        else => return .{ .err = "the child's command line did not name a run" },
    }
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

    var channel = Channel{ .alloc = alloc, .writer = &rpc_writer.interface };

    // The handshake: the parent reads this frame first and compares the
    // policy hash with its own.
    try channel.send(.{ .hello = .{
        .role = .child,
        .agent_id = args.agent_id,
        .policy_hash = resolved.hash_hex[0..],
    } });

    var inbox = Inbox{ .alloc = alloc };
    var watcher_ctx = WatcherCtx{ .alloc = alloc, .inbox = &inbox, .channel = &channel };
    const watcher = try std.Thread.spawn(.{}, watcherMain, .{&watcher_ctx});
    defer watcher.join();

    while (inbox.nextRun() catch |e| dieOn("take the next run", e)) |req| {
        channel.beginRun() catch |e| dieOn("start a run", e);
        const turn = runTurn(alloc, req.prompt, req, limitsForRun(args, req)) catch |err| {
            channel.sendError(req.id, "child_failed", @errorName(err)) catch |e| dieOn("report a failed run", e);
            continue;
        };
        if (turn.err) |message| {
            channel.sendError(req.id, "child_failed", message) catch |e| dieOn("report a failed run", e);
            continue;
        }
        // A message the parent steered the child with is a task of its own:
        // the child takes it into account before it answers.
        var answer = turn.text;
        channel.send(.{ .usage = .{ .id = req.id, .usage = turn.usage } }) catch |e| dieOn("send the usage frame", e);
        while (inbox.takeSteer() catch |e| dieOn("take a steer", e)) |message| {
            const steered = runTurn(alloc, message, req, limitsForRun(args, req)) catch |err| {
                channel.sendError(req.id, "child_failed", @errorName(err)) catch |e| dieOn("report a failed steer", e);
                break;
            };
            if (steered.err) |message_text| {
                channel.sendError(req.id, "child_failed", message_text) catch |e| dieOn("report a failed steer", e);
                break;
            }
            channel.send(.{ .usage = .{ .id = req.id, .usage = steered.usage } }) catch |e| dieOn("send the usage frame", e);
            answer = try std.fmt.allocPrint(alloc, "{s}\n\n{s}", .{ answer, steered.text });
        }
        channel.sendAnswer(req.id, answer) catch |e| dieOn("send the answer", e);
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

test "P20 a reused child answers its second run" {
    const a = std.testing.allocator;
    var buf: [4096]u8 = undefined;
    var w = iog.writerFixed(&buf);
    var ch = Channel{ .alloc = a, .writer = &w };
    // The production run loop opens this boundary after taking each Run.
    try ch.beginRun();
    try ch.sendAnswer("r1", "one");
    try ch.sendError("r1", "late_error", "must not replace its answer");
    try ch.beginRun();
    try ch.sendAnswer("r2", "two");
    try ch.sendAnswer("r2", "duplicate");
    try ch.beginRun();
    try ch.sendError("r3", "child_failed", "x");
    try ch.sendAnswer("r3", "late answer");
    try ch.beginRun();
    try ch.sendError("r4", "child_failed", "y");
    try ch.sendError("r4", "duplicate_error", "must not repeat");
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
    var inbox = Inbox{ .alloc = a };
    defer inbox.deinit();
    var r = iog.readerFixed("{not json\n" ++
        "{\"protocol_version\":99,\"seq\":1,\"msg\":{\"run\":{\"id\":\"r9\",\"prompt\":\"p\"}}}\n");
    // The watcher loop over any reader: a frame that does not decode is an
    // error frame (fatal, id null) so the parent's run ends instead of
    // waiting for its deadline.
    const end = watchFrames(a, &r, &inbox, &ch);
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
    var inbox = Inbox{ .alloc = a };
    defer inbox.deinit();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const run_line = try agent.encodeLineAlloc(arena.allocator(), .init(1, .{ .run = .{ .id = "r1", .prompt = "p" } }));
    const cancel_line = try agent.encodeLineAlloc(arena.allocator(), .init(2, .{ .cancel = .{ .id = "r1" } }));
    const all = try std.mem.concat(arena.allocator(), u8, &.{ run_line, cancel_line });
    var r = iog.readerFixed(all);
    const end = watchFrames(arena.allocator(), &r, &inbox, &ch);
    try std.testing.expectEqual(WatchEnd.canceled, end);
    try std.testing.expectEqual(@as(usize, 1), inbox.runs.items.len);
    try std.testing.expect(std.mem.indexOf(u8, w.buffered(), "\"canceled\"") != null);
}

test "P20 child budget uses the public plugin name rather than the plugin kind" {
    const a = std.testing.allocator;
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
}
