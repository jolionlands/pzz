//! Child agent RPC protocol: spawn, message framing, version negotiation.

const std = @import("std");

const iog = @import("iog");

const wake_pair = @import("wake_pair.zig");

const agent_win = @import("agent_win.zig");

const permission = @import("permission.zig");

const signing = @import("signing.zig");

const event_loop = @import("event_loop.zig");

const fs_secure = @import("fs_secure.zig");

const EventLoop = event_loop.EventLoop;

const testing = std.testing;

/// True on Windows: the agent RPC runs on Win32 handles, not on file
/// descriptors. src/core/agent_win.zig owns that plumbing.
const is_windows = @import("builtin").os.tag == .windows;

pub const protocol_version: u16 = 1;

pub const hash_hex_len: usize = 64;

pub const version_mismatch_exit_code: u8 = 78;

pub fn driverPathAlloc(alloc: std.mem.Allocator) ![]u8 {
    // 0.17: delegate to iog.selfExePathAlloc (std.process.executablePath), which
    // works on every target. The /proc/self/exe readlink it replaces is Linux-only
    // and broke the Windows test link (std.c.readlink is not available there).
    return iog.selfExePathAlloc(alloc);
}

pub fn exitOnVersionMismatch(err: DecodeError) void {
    if (err != error.UnsupportedVersion) return;

    std.process.exit(version_mismatch_exit_code);
}

/// JSON-line wire frame for parent/child agent RPC.
pub const Frame = struct {
    protocol_version: u16,

    seq: u32,

    msg: Msg,

    pub fn init(seq: u32, msg: Msg) Frame {
        return .{
            .protocol_version = protocol_version,

            .seq = seq,

            .msg = msg,
        };
    }
};

/// Reported usage for one completed assistant message. No estimates are added.
/// Counters saturate so an untrusted cumulative report cannot overflow the job.
pub const Usage = struct {
    input: u64 = 0,
    output: u64 = 0,
    cache_read: u64 = 0,
    cache_write: u64 = 0,
    cost_micro_usd: u64 = 0,

    pub fn add(self: *Usage, other: Usage) void {
        self.input +|= other.input;
        self.output +|= other.output;
        self.cache_read +|= other.cache_read;
        self.cache_write +|= other.cache_write;
        self.cost_micro_usd +|= other.cost_micro_usd;
    }
};

pub const UsageFrame = struct {
    id: []const u8,
    usage: Usage,
};

pub const Msg = union(Tag) {
    hello: Hello,

    run: Run,

    cancel: Cancel,

    steer: Steer,

    out: Out,

    usage: UsageFrame,

    done: Done,

    err: Err,

    pub const Tag = enum {
        hello,

        run,

        cancel,

        steer,

        out,

        usage,

        done,

        err,
    };
};

/// A message the parent hands to a running child (P20): the child is told
/// what to do next without being stopped.
pub const Steer = struct {
    id: []const u8,

    text: []const u8,
};

pub const Role = enum {
    parent,

    child,
};

pub const Hello = struct {
    role: Role,

    agent_id: []const u8,

    policy_hash: []const u8,
};

pub const Run = struct {
    id: []const u8,

    prompt: []const u8,

    /// The profile the child agent plays: the role it works in (P20's
    /// `subagent` tool names one). Null when the caller named none.
    profile: ?[]const u8 = null,

    /// The model the child agent runs on. Null when the caller named none.
    model: ?[]const u8 = null,

    /// The system prompt of the agent definition the parent resolved: its body,
    /// frontmatter removed. Null when the definition has no body.
    system_prompt: ?[]const u8 = null,

    /// `replace` or `append`: how `system_prompt` meets the child's own.
    system_prompt_mode: ?[]const u8 = null,

    /// The thinking level of the definition, when the call named no model.
    thinking: ?[]const u8 = null,

    /// The definition's `tools`: the only tools the child may use, comma
    /// separated, as the child's `--tools` takes them. Null when it names none.
    tools: ?[]const u8 = null,

    /// The definition's `excludeTools`, as the child's `--exclude-tools`.
    exclude_tools: ?[]const u8 = null,

    /// The parent's pi profile directory (absolute): the child runs with it,
    /// so it reads the `models.json`, auth and tool names the parent resolved
    /// the agent against. Null when the parent named none.
    pi_profile: ?[]const u8 = null,

    /// The parent run is native: the child runs native too, whatever pi
    /// profile its environment would select.
    native: bool = false,

    /// The parent's session is private: the child uses private models only.
    private: bool = false,

    /// Per-run controls travel with the RPC request; a reused child can run
    /// different limits on the next job without restarting its process.
    tool_budget_hard: ?f64 = null,
    tool_budget_soft: ?f64 = null,
    tool_budget_block: ?@import("subagent_budget.zig").Block = null,
    deadline_ms: ?i64 = null,
    checkpoint_ms: ?i64 = null,

    /// The parent shows what the child does: the child may send `activity`
    /// output. A parent that does not ask gets none, so a session that was
    /// started before an upgrade never sees a frame it cannot decode.
    activity: bool = false,
};

/// What a child is doing now, for the UI. It travels as the text of an
/// `activity` output and never enters the answer, the usage or the model's
/// context. The two counters end up in the details of the parent's tool result,
/// which only the UI reads. A field added later is skipped by an older parent.
pub const Activity = struct {
    /// The tool the child started last. Empty until the first one.
    tool: []const u8 = "",
    /// The argument that says what the tool works on: a path, a command, a URL.
    detail: []const u8 = "",
    /// Tools started so far, over the whole run.
    tools: u32 = 0,
    /// Tokens of the child's latest provider request, answer included.
    tokens: u64 = 0,

    /// The `tool` of a child that waits to send a failed request again. The
    /// `detail` says when and why.
    pub const retrying = "retry";
};

pub const Cancel = struct {
    id: []const u8,
};

pub const Out = struct {
    id: []const u8,

    kind: OutputKind = .text,

    text: []const u8,
};

pub const OutputKind = enum {
    text,

    info,

    /// Transient answer text. Only a later ordinary output is a result.
    preview,

    /// Transient too: the text is one `Activity` record as JSON.
    activity,

    pub fn transient(self: OutputKind) bool {
        return self == .preview or self == .activity;
    }
};

pub const Done = struct {
    id: []const u8,

    stop: Stop = .done,

    truncated: bool = false,
};

pub const Stop = enum {
    done,

    canceled,

    err,
};

pub const Err = struct {
    id: ?[]const u8 = null,

    code: []const u8,

    message: []const u8,

    fatal: bool = true,
};

pub const Request = struct {
    id: []const u8,

    prompt: []const u8,

    /// The profile the child agent plays (P20). Null when the caller named
    /// none.
    profile: ?[]const u8 = null,

    /// The model the child agent runs on (P20). Null when the caller named
    /// none.
    model: ?[]const u8 = null,

    /// The system prompt of the agent definition the parent resolved: its body,
    /// frontmatter removed. Null when the definition has no body.
    system_prompt: ?[]const u8 = null,

    /// `replace` or `append`: how `system_prompt` meets the child's own.
    system_prompt_mode: ?[]const u8 = null,

    /// The thinking level of the definition, when the call named no model.
    thinking: ?[]const u8 = null,

    /// The definition's `tools`: the only tools the child may use, comma
    /// separated, as the child's `--tools` takes them. Null when it names none.
    tools: ?[]const u8 = null,

    /// The definition's `excludeTools`, as the child's `--exclude-tools`.
    exclude_tools: ?[]const u8 = null,

    /// The parent's pi profile directory (absolute): the child runs with it,
    /// so it reads the `models.json`, auth and tool names the parent resolved
    /// the agent against. Null when the parent named none.
    pi_profile: ?[]const u8 = null,

    /// The parent run is native: the child runs native too, whatever pi
    /// profile its environment would select.
    native: bool = false,

    /// The parent's session is private (`Run.private`).
    private: bool = false,

    tool_budget_hard: ?f64 = null,
    tool_budget_soft: ?f64 = null,
    tool_budget_block: ?@import("subagent_budget.zig").Block = null,
    deadline_ms: ?i64 = null,
    checkpoint_ms: ?i64 = null,
    /// Ask the child to report what it does (`Run.activity`).
    activity: bool = false,
};

pub const Event = union(Tag) {
    ready: Hello,

    out: Out,

    usage: UsageFrame,

    done: Done,

    err: Err,

    pub const Tag = enum {
        ready,

        out,

        usage,

        done,

        err,
    };
};

pub const DecodeError = std.json.ParseError(std.json.Scanner) || error{
    UnsupportedVersion,

    InvalidId,

    InvalidPolicyHash,

    EmptyPrompt,

    EmptyText,

    EmptyCode,

    EmptyMessage,

    EmptyProfile,

    EmptyModel,
};

pub const StubError = DecodeError || error{
    InvalidState,

    UnexpectedMsg,

    UnexpectedRole,

    UnexpectedId,

    SeqOrder,

    PolicyMismatch,
};

pub const Stub = struct {
    agent_id: []const u8,

    policy_hash: []const u8,

    send_seq: u32 = 1,

    recv_seq: u32 = 0,

    state: State = .init,

    run_id: ?[]const u8 = null,

    pub const State = enum {
        init,

        wait_hello,

        idle,

        running,
    };

    pub fn init(agent_id: []const u8, policy_hash: []const u8) DecodeError!Stub {
        try validateId(agent_id);

        try validateHash(policy_hash);

        return .{
            .agent_id = agent_id,

            .policy_hash = policy_hash,
        };
    }

    pub fn activeId(self: Stub) ?[]const u8 {
        return self.run_id;
    }

    pub fn hello(self: *Stub) StubError!Frame {
        if (self.state != .init) return error.InvalidState;

        self.state = .wait_hello;

        return self.next(.{
            .hello = .{
                .role = .parent,

                .agent_id = self.agent_id,

                .policy_hash = self.policy_hash,
            },
        });
    }

    pub fn run(self: *Stub, req: Request) StubError!Frame {
        if (self.state != .idle) return error.InvalidState;

        try validateId(req.id);

        if (req.prompt.len == 0) return error.EmptyPrompt;

        self.state = .running;

        self.run_id = req.id;

        return self.next(.{
            .run = .{
                .id = req.id,

                .prompt = req.prompt,

                .profile = req.profile,

                .model = req.model,
                .system_prompt = req.system_prompt,
                .system_prompt_mode = req.system_prompt_mode,
                .thinking = req.thinking,
                .tools = req.tools,
                .exclude_tools = req.exclude_tools,
                .pi_profile = req.pi_profile,
                .native = req.native,
                .private = req.private,
                .tool_budget_hard = req.tool_budget_hard,
                .tool_budget_soft = req.tool_budget_soft,
                .tool_budget_block = req.tool_budget_block,
                .deadline_ms = req.deadline_ms,
                .checkpoint_ms = req.checkpoint_ms,
                .activity = req.activity,
            },
        });
    }

    /// Hand the running child a message (P20): the child keeps working and
    /// takes the message into account.
    pub fn steer(self: *Stub, text: []const u8) StubError!Frame {
        if (self.state != .running) return error.InvalidState;

        if (text.len == 0) return error.EmptyText;

        const id = self.run_id orelse return error.InvalidState;

        return self.next(.{
            .steer = .{
                .id = id,

                .text = text,
            },
        });
    }

    pub fn cancel(self: *Stub) StubError!Frame {
        if (self.state != .running) return error.InvalidState;

        const id = self.run_id orelse return error.InvalidState;

        return self.next(.{
            .cancel = .{
                .id = id,
            },
        });
    }

    pub fn recv(self: *Stub, frame: Frame) StubError!Event {
        try validateFrame(frame);

        if (frame.seq <= self.recv_seq) return error.SeqOrder;

        self.recv_seq = frame.seq;

        return switch (frame.msg) {
            .hello => |msg| try self.recvHello(msg),

            .out => |out| try self.recvOut(out),

            .usage => |usage| try self.recvUsage(usage),

            .done => |done| try self.recvDone(done),

            .err => |rpc_err| try self.recvErr(rpc_err),

            .run, .cancel, .steer => error.UnexpectedMsg,
        };
    }

    fn next(self: *Stub, msg: Msg) Frame {
        const seq = self.send_seq;

        self.send_seq += 1;

        return Frame.init(seq, msg);
    }

    fn recvHello(self: *Stub, msg: Hello) StubError!Event {
        if (self.state != .wait_hello) return error.UnexpectedMsg;

        if (msg.role != .child) return error.UnexpectedRole;

        if (!signing.ctEql(msg.policy_hash, self.policy_hash)) return error.PolicyMismatch;

        self.state = .idle;

        return .{ .ready = msg };
    }

    fn recvOut(self: *Stub, out: Out) StubError!Event {
        const id = self.run_id orelse return error.InvalidState;

        if (self.state != .running) return error.UnexpectedMsg;

        if (!std.mem.eql(u8, out.id, id)) return error.UnexpectedId;

        return .{ .out = out };
    }

    fn recvUsage(self: *Stub, usage: UsageFrame) StubError!Event {
        const id = self.run_id orelse return error.InvalidState;
        if (self.state != .running) return error.UnexpectedMsg;
        if (!std.mem.eql(u8, usage.id, id)) return error.UnexpectedId;
        return .{ .usage = usage };
    }

    fn recvDone(self: *Stub, done: Done) StubError!Event {
        const id = self.run_id orelse return error.InvalidState;

        if (self.state != .running) return error.UnexpectedMsg;

        if (!std.mem.eql(u8, done.id, id)) return error.UnexpectedId;

        self.state = .idle;

        self.run_id = null;

        return .{ .done = done };
    }

    fn recvErr(self: *Stub, rpc_err: Err) StubError!Event {
        switch (self.state) {
            .wait_hello => {
                if (rpc_err.id != null) return error.UnexpectedId;

                self.state = .init;

                return .{ .err = rpc_err };
            },

            .running => {
                const id = self.run_id orelse return error.InvalidState;

                if (rpc_err.id) |got| {
                    if (!std.mem.eql(u8, got, id)) return error.UnexpectedId;
                } else if (!rpc_err.fatal) {
                    return error.UnexpectedMsg;
                }

                self.state = .idle;

                self.run_id = null;

                return .{ .err = rpc_err };
            },

            else => return error.UnexpectedMsg,
        }
    }
};

/// Maximum RPC frame size (1 MiB). Frames exceeding this are rejected.
pub const max_frame_len: usize = 1 << 20;

/// Measure the serialized JSON, without its newline. Reserve all digits of
/// the sequence number because a queued steer has no sequence assigned yet.
pub fn checkSteerSize(id: []const u8, text: []const u8) error{FrameTooLarge}!void {
    if (id.len > max_frame_len or text.len > max_frame_len - id.len) return error.FrameTooLarge;
    const frame = Frame.init(std.math.maxInt(u32), .{ .steer = .{ .id = id, .text = text } });
    var buf: [256]u8 = undefined;
    var counter = std.Io.Writer.Discarding.init(&buf);
    std.json.Stringify.value(frame, .{}, &counter.writer) catch return error.FrameTooLarge;
    if (counter.fullCount() > max_frame_len) return error.FrameTooLarge;
}

pub const ChildMode = enum {
    echo,

    mismatch,

    empty_hash,

    invalid_hash,

    fd_report,
    fd_report_before_close,

    pgid_report,

    stdout_noise,

    usage,

    oversize,

    ignore_input,

    /// The child answers nothing: the run stays open until the parent stops
    /// it. P20's background job tests need a child that keeps working.
    silent,

    /// P20-A: the child answers a proposal that cites the first evidence id
    /// its task names (`/subagents-refine`'s proposal child), so the
    /// refinement overlay can be exercised without a provider.
    refine,

    /// The child answers with the definition fields of the run it was given
    /// (`def|profile|model|thinking|mode|system_prompt`), so a test can see
    /// what the parent resolved.
    echo_def,

    /// The prompt says what the child does, so that one workflow can have
    /// agents that answer, fail and hang: `SAY:<text to the end of the line>`,
    /// `DIE`, `HANG`, `WRITE` (leaves `shared.txt` uncommitted, before either of the two), `REFUSE` or a model `.../refuses` (its model takes no such request); anything else answers `model|thinking|exclude_tools`.
    scripted,

    /// The child exits when the run arrives, without a frame: the parent's
    /// stream ends before any terminal frame.
    exit_on_run,

    /// PZZ-24: the child writes and commits `shared.txt` in the directory it
    /// was started in and answers `edited:<task>`. Two of these in two
    /// worktrees change the same path and each answers whole.
    edit,
};

/// Test-only: when set, ChildProc.waitRpcMs returns this error without polling.
var test_wait_fault: ?anyerror = null;

/// What the parent may do to a running child while it works (P20).
///
/// The controlled run asks the control between two RPC reads: whether the run
/// must stop, and whether the child has a message to receive. A stop ends the
/// run with `done.stop = .canceled`; a message is sent to the child as a
/// steer frame.
pub const RunControl = struct {
    vt: *const Vt,

    pub const Vt = struct {
        is_canceled: *const fn (self: *RunControl) bool,

        take_steer: *const fn (self: *RunControl) ?[]const u8,
    };

    pub fn isCanceled(self: *RunControl) bool {
        return self.vt.is_canceled(self);
    }

    pub fn takeSteer(self: *RunControl) ?[]const u8 {
        return self.vt.take_steer(self);
    }

    pub fn Bind(comptime T: type, comptime is_canceled_fn: fn (*T) bool, comptime take_steer_fn: fn (*T) ?[]const u8) type {
        return struct {
            pub const vt = Vt{
                .is_canceled = isCanceledFn,

                .take_steer = takeSteerFn,
            };

            fn isCanceledFn(self: *RunControl) bool {
                const parent: *T = @fieldParentPtr("control", self);

                return is_canceled_fn(parent);
            }

            fn takeSteerFn(self: *RunControl) ?[]const u8 {
                const parent: *T = @fieldParentPtr("control", self);

                return take_steer_fn(parent);
            }
        };
    }
};

pub const ChildProc = struct {
    alloc: std.mem.Allocator,

    arena: std.heap.ArenaAllocator,

    proc: std.process.Child,

    stdin_file: std.Io.File,

    /// An interrupted write can leave an incomplete JSON line in the pipe.
    send_failed: bool = false,

    stdout_file: std.Io.File,

    rpc_file: std.Io.File,

    el: EventLoop,

    stub: Stub,

    /// Windows: the Job Object that owns the child process tree, so a
    /// subagent that outlives its run dies with the parent. Empty on POSIX.
    job: agent_win.Job,

    /// Bytes after the last complete frame, retained across control polls.
    rpc_pending: std.ArrayListUnmanaged(u8) = .empty,

    /// Grace period before SIGTERM→SIGKILL escalation (ms).
    pub const kill_grace_ms: u32 = 150;

    /// How long a controlled run waits for the next RPC frame before it asks
    /// its control whether the run must stop (ms).
    pub const control_poll_ms: i64 = 50;

    /// Number of WNOHANG polls during grace period.
    const kill_polls: u32 = 15;

    /// Sleep between polls (ms).
    const poll_sleep_ms: u64 = 10;

    pub const RunResult = struct {
        out: ?Out = null,

        usage: Usage = .{},

        done: ?Done = null,

        err: ?Err = null,

        stdout: ?[]const u8 = null,

        /// Path to secure artifact file containing full child stdout.
        artifact_path: ?[]const u8 = null,
    };

    /// Spawn a child agent process (real pz binary).
    pub fn spawnAgent(
        alloc: std.mem.Allocator,
        agent_id: []const u8,
        policy_hash: []const u8,
    ) !ChildProc {
        return spawnAgentIn(alloc, agent_id, policy_hash, null);
    }

    /// Spawn a child agent process in `cwd` (null keeps the parent's working
    /// directory). A subagent with `worktree: true` runs in its worktree.
    pub fn spawnAgentIn(
        alloc: std.mem.Allocator,
        agent_id: []const u8,
        policy_hash: []const u8,
        cwd: ?[]const u8,
    ) !ChildProc {
        var arena = std.heap.ArenaAllocator.init(alloc);

        errdefer arena.deinit();

        return spawnWithArgv(alloc, &arena, agent_id, policy_hash, null, cwd);
    }

    /// Spawn a child agent process with the `pz` binary at `path`.
    ///
    /// A run starts the binary it runs in; a test starts the binary the build
    /// produced, so the child agent mode is exercised as it ships.
    pub fn spawnAgentAt(
        alloc: std.mem.Allocator,
        path: []const u8,
        agent_id: []const u8,
        policy_hash: []const u8,
    ) !ChildProc {
        var arena = std.heap.ArenaAllocator.init(alloc);

        errdefer arena.deinit();

        return spawnWithArgv(alloc, &arena, agent_id, policy_hash, path, null);
    }

    pub fn spawnHarness(
        alloc: std.mem.Allocator,
        harness_path: []const u8,
        mode: ChildMode,
        agent_id: []const u8,
        policy_hash: []const u8,
    ) !ChildProc {
        return spawnHarnessIn(alloc, harness_path, mode, agent_id, policy_hash, null);
    }

    /// Spawn the test harness in `cwd`, the way a real child runs in its
    /// worktree.
    pub fn spawnHarnessIn(
        alloc: std.mem.Allocator,
        harness_path: []const u8,
        mode: ChildMode,
        agent_id: []const u8,
        policy_hash: []const u8,
        cwd: ?[]const u8,
    ) !ChildProc {
        var arena = std.heap.ArenaAllocator.init(alloc);

        errdefer arena.deinit();

        return spawnWithHarnessArgv(alloc, &arena, harness_path, mode, agent_id, policy_hash, cwd);
    }

    fn spawnWithHarnessArgv(
        alloc: std.mem.Allocator,
        arena: *std.heap.ArenaAllocator,
        harness_path: []const u8,
        mode: ChildMode,
        agent_id: []const u8,
        policy_hash: []const u8,
        cwd: ?[]const u8,
    ) !ChildProc {
        const builtin = @import("builtin");

        const is_posix = builtin.os.tag != .windows and builtin.os.tag != .wasi;

        if (!is_posix) {

            // Windows: the RPC channel is a Win32 pipe pair, not a file

            // descriptor. The child end is inheritable and its handle value

            // travels to the child as the last argv element; the child reads

            // the same value back and writes to the same pipe.

            var pipe = try agent_win.Pipe.create();

            errdefer pipe.close();

            const rpc_handle_str = try std.fmt.allocPrint(arena.allocator(), "{d}", .{@intFromPtr(pipe.write.?)});

            const argv = [_][]const u8{
                harness_path,

                @tagName(mode),

                agent_id,

                policy_hash,

                rpc_handle_str,
            };

            return finishSpawnWindows(alloc, arena, &argv, &pipe, agent_id, policy_hash, cwd);
        }

        // 0.17: posix.pipe2/posix.close removed; raw linux syscall + libc close.

        var rpc_pipe: [2]std.posix.fd_t = undefined;

        const pipe_rc = std.os.linux.pipe2(&rpc_pipe, .{ .CLOEXEC = true });

        if (std.os.linux.errno(pipe_rc) != .SUCCESS) return error.AgentRpcPipeFailed;

        const rpc_r: std.posix.fd_t = rpc_pipe[0];

        const rpc_w: std.posix.fd_t = rpc_pipe[1];

        errdefer _ = std.c.close(rpc_r);

        errdefer _ = std.c.close(rpc_w);

        const rpc_fd_str = try std.fmt.allocPrint(arena.allocator(), "{d}", .{rpc_w});

        const argv = [_][]const u8{
            harness_path,

            @tagName(mode),

            agent_id,

            policy_hash,

            rpc_fd_str,
        };

        return finishSpawn(alloc, arena, &argv, rpc_r, rpc_w, agent_id, policy_hash, cwd);
    }

    fn spawnWithArgv(
        alloc: std.mem.Allocator,
        arena: *std.heap.ArenaAllocator,
        agent_id: []const u8,
        policy_hash: []const u8,
        driver_path: ?[]const u8,
        cwd: ?[]const u8,
    ) !ChildProc {
        const builtin = @import("builtin");

        const is_posix = builtin.os.tag != .windows and builtin.os.tag != .wasi;

        if (!is_posix) {

            // Windows: the RPC channel is a Win32 pipe pair. The child end's

            // handle value replaces the POSIX descriptor number in the child

            // argv; see spawnWithHarnessArgv and src/core/agent_win.zig.

            var pipe = try agent_win.Pipe.create();

            errdefer pipe.close();

            const driver = if (driver_path) |path| try alloc.dupe(u8, path) else try driverPathAlloc(alloc);

            defer alloc.free(driver);

            const a = arena.allocator();

            const rpc_handle_str = try std.fmt.allocPrint(a, "{d}", .{@intFromPtr(pipe.write.?)});

            const drv = try a.dupe(u8, driver);

            const argv = [_][]const u8{
                drv,

                "--child",

                agent_id,

                policy_hash,

                rpc_handle_str,

                // The child starts with this run's permission mode, whichever
                // tool or command starts it.
                "--permission-mode",

                permission.name(permission.current()),
            };

            return finishSpawnWindows(alloc, arena, &argv, &pipe, agent_id, policy_hash, cwd);
        }

        // 0.17: posix.pipe2/posix.close removed; raw linux syscall + libc close.

        var rpc_pipe: [2]std.posix.fd_t = undefined;

        const pipe_rc = std.os.linux.pipe2(&rpc_pipe, .{ .CLOEXEC = true });

        if (std.os.linux.errno(pipe_rc) != .SUCCESS) return error.AgentRpcPipeFailed;

        const rpc_r: std.posix.fd_t = rpc_pipe[0];

        const rpc_w: std.posix.fd_t = rpc_pipe[1];

        errdefer _ = std.c.close(rpc_r);

        errdefer _ = std.c.close(rpc_w);

        const driver = if (driver_path) |path| try alloc.dupe(u8, path) else try driverPathAlloc(alloc);

        defer alloc.free(driver);

        const a = arena.allocator();

        const rpc_fd_str = try std.fmt.allocPrint(a, "{d}", .{rpc_w});

        const drv = try a.dupe(u8, driver);

        const argv = [_][]const u8{
            drv,

            "--child",

            agent_id,

            policy_hash,

            rpc_fd_str,

            // The child starts with this run's permission mode, whichever
            // tool or command starts it.
            "--permission-mode",

            permission.name(permission.current()),
        };

        return finishSpawn(alloc, arena, &argv, rpc_r, rpc_w, agent_id, policy_hash, cwd);
    }

    fn finishSpawn(
        alloc: std.mem.Allocator,
        arena: *std.heap.ArenaAllocator,
        argv: []const []const u8,
        rpc_r: std.posix.fd_t,
        rpc_w: std.posix.fd_t,
        agent_id: []const u8,
        policy_hash: []const u8,
        cwd: ?[]const u8,
    ) !ChildProc {
        const builtin = @import("builtin");

        const is_posix = builtin.os.tag != .windows and builtin.os.tag != .wasi;

        // The first .ignore spawn in Zig 0.17 opens a cached /dev/null
        // after the parent's close-on-exec sweep. Pass a close-on-exec
        // file instead. Only the dup onto stderr should survive exec.
        const sink = try std.Io.Dir.openFileAbsolute(iog.get(), "/dev/null", .{ .mode = .write_only });
        defer sink.close(iog.get());

        // Keep both ends close-on-exec in the parent. Zig clears the
        // writer's flag only in the forked child, so overlapping launches
        // cannot inherit each other's writers or close the selected one.
        const inherit = [_]std.Io.File{.{ .handle = rpc_w, .flags = .{ .nonblocking = false } }};
        var spawn_opts: std.process.SpawnOptions = .{
            .inherit_files = &inherit,
            .argv = argv,

            .stdin = .pipe,

            .stdout = .pipe,

            .stderr = .{ .file = sink },
        };

        if (is_posix) spawn_opts.pgid = 0;
        if (cwd) |dir| spawn_opts.cwd = .{ .path = dir };

        const stub = try Stub.init(agent_id, policy_hash);
        const rpc_file: std.Io.File = .{ .handle = rpc_r, .flags = .{ .nonblocking = false } };
        var el = try EventLoop.init();
        errdefer el.deinit();
        try el.register(rpc_r, .read);

        try markOpenFdsCloexec();
        var proc = try std.process.spawn(iog.get(), spawn_opts);
        errdefer proc.kill(iog.get());

        const stdin_file = proc.stdin orelse return error.BrokenPipe;

        const stdout_file = proc.stdout orelse return error.BrokenPipe;

        try setNonBlock(stdin_file.handle);
        try setNonBlock(stdout_file.handle);

        // Until all setup succeeds, proc owns stdio and the caller's
        // errdefers own both RPC descriptors. Transfer each exactly once.
        proc.stdin = null;

        proc.stdout = null;

        _ = std.c.close(rpc_w);

        var out: ChildProc = undefined;

        out.alloc = alloc;

        out.arena = arena.*;

        out.proc = proc;

        out.stdin_file = stdin_file;
        out.send_failed = false;

        out.stdout_file = stdout_file;

        out.rpc_file = rpc_file;

        out.rpc_pending = .empty;

        out.el = el;

        out.stub = stub;

        return out;
    }

    /// Windows: spawn the child with the RPC pipe as an inherited handle and
    /// bind the child tree to a Job Object.
    ///
    /// The child end of the RPC pipe is the one extra handle the child
    /// inherits; std.process.spawn marks it inheritable across the
    /// CreateProcess call and restores the flag afterwards. Windows hands an
    /// inherited handle to the child under the same value, so the handle
    /// value in the argv names the same pipe in the child.
    fn finishSpawnWindows(
        alloc: std.mem.Allocator,
        arena: *std.heap.ArenaAllocator,
        argv: []const []const u8,
        pipe: *agent_win.Pipe,
        agent_id: []const u8,
        policy_hash: []const u8,
        cwd: ?[]const u8,
    ) !ChildProc {

        // The job object comes first: a child that cannot be bound to it

        // must never be left running.

        const stub = try Stub.init(agent_id, policy_hash);
        var job = try agent_win.Job.create();

        errdefer job.close();

        const inherit = [_]std.Io.File{.{ .handle = pipe.write.?, .flags = .{ .nonblocking = false } }};

        var spawn_opts: std.process.SpawnOptions = .{
            .argv = argv,

            .stdin = .pipe,

            .stdout = .pipe,

            .stderr = .ignore,

            .inherit_files = &inherit,
        };
        if (cwd) |dir| spawn_opts.cwd = .{ .path = dir };

        var proc = try std.process.spawn(iog.get(), spawn_opts);

        errdefer {

            // Fail closed: a setup failure tears the child down instead of

            // leaving a half-started subagent behind. The child may not be

            // in the job yet, so kill the process itself as well.

            if (proc.id) |h| agent_win.test_torn_down_pid = agent_win.processId(h);
            job.terminate();
            proc.kill(iog.get());
        }

        // The parent must not hold the child end open: the child would never

        // see EOF on its side.

        pipe.closeWrite();

        // Bind the child to the job: JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE tears

        // the whole tree down with the parent.

        const proc_handle = proc.id orelse return error.AgentJobAssignFailed;

        job.assign(proc_handle) catch |err| {
            agent_win.test_torn_down_pid = agent_win.processId(proc_handle);

            return err;
        };

        const stdin_file = proc.stdin orelse return error.BrokenPipe;
        try nonblockingWindowsInput(stdin_file.handle);

        const stdout_file = proc.stdout orelse return error.BrokenPipe;

        const rpc_file: std.Io.File = .{ .handle = pipe.read.?, .flags = .{ .nonblocking = false } };

        var el = try EventLoop.init();

        errdefer el.deinit();

        // The RPC pipe is not a socket: the event loop reads it through its

        // reader-thread bridge (src/core/event_loop.zig).

        try el.register(rpc_file.handle, .read);

        proc.stdin = null;
        proc.stdout = null;
        var out: ChildProc = undefined;

        out.alloc = alloc;

        out.arena = arena.*;

        out.proc = proc;

        out.stdin_file = stdin_file;
        out.send_failed = false;

        out.stdout_file = stdout_file;

        out.rpc_file = rpc_file;

        out.el = el;

        out.stub = stub;

        out.job = job;

        out.rpc_pending = .empty;

        return out;
    }

    pub fn deinit(self: *ChildProc) void {
        if (is_windows) {

            // The event loop owns the reader-thread bridge that drains the

            // RPC pipe: stop it before the pipe handle closes, so no bridge

            // keeps using a handle value the process may reuse (same

            // contract as src/core/tools/bash.zig).

            self.el.deinit();

            // The job object owns the child tree: killing the job tears every

            // process in it down (JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE).

            self.job.terminate();

            self.job.close();

            self.stdin_file.close(iog.get());

            self.stdout_file.close(iog.get());

            self.rpc_file.close(iog.get());

            killAndWait(&self.proc, &self.el);

            self.arena.deinit();

            return;
        }

        self.stdin_file.close(iog.get());

        self.stdout_file.close(iog.get());

        self.rpc_file.close(iog.get());

        killAndWait(&self.proc, &self.el);

        self.el.deinit();

        self.arena.deinit();
    }

    /// Read what the child wrote to stdout, without blocking.
    ///
    /// POSIX: the stdout pipe is non-blocking, so the read reports
    /// error.WouldBlock when the child has nothing queued.
    ///
    /// Windows: the stdout pipe is an overlapped handle, where a plain read
    /// waits for the next write. PeekNamedPipe reports the bytes that are
    /// already buffered, so the drain stays non-blocking.
    fn readStdoutChunk(self: *ChildProc, buf: []u8) !usize {
        if (is_windows) {
            const avail = agent_win.peekAvailable(self.stdout_file.handle) orelse return 0;

            if (avail == 0) return error.WouldBlock;

            return self.stdout_file.readStreaming(iog.get(), &.{buf[0..@min(buf.len, avail)]});
        }

        return iog.fileRead(self.stdout_file, buf);
    }

    /// Drain child stdout into arena-owned slice (tool output spool).
    pub fn spoolStdout(self: *ChildProc) ![]const u8 {
        const a = self.arena.allocator();

        var list: std.ArrayListUnmanaged(u8) = .empty;

        var buf: [4096]u8 = undefined;

        while (true) {
            const n = self.readStdoutChunk(&buf) catch |err| switch (err) {
                error.WouldBlock => break,

                // 0.17: readStreaming signals EOF via error.EndOfStream (never n == 0).
                error.EndOfStream => break,

                else => return err,
            };

            if (n == 0) break;

            try list.appendSlice(a, buf[0..n]);
        }

        return try list.toOwnedSlice(a);
    }

    /// Drain child stdout to a secure artifact file under `dir`.
    /// Returns the arena-owned artifact filename and a bounded in-memory
    /// tail for the tool result.  Caller must eventually clean up the
    /// artifact via `cleanupArtifacts`.
    pub fn spoolToFile(self: *ChildProc, dir: std.Io.Dir, tail_cap: usize) !SpoolResult {
        const a = self.arena.allocator();

        // Generate a filename-safe artifact name that is unique per child.

        var child_id_buf: [24]u8 = undefined;
        var name_buf: [48]u8 = undefined;

        const child_id = try childArtifactId(&child_id_buf, &self.proc);
        const name = try std.fmt.bufPrint(&name_buf, "agent-{s}.stdout", .{child_id});

        var file = try fs_secure.createConfined(dir, name, .{ .truncate = true });

        errdefer {
            file.close(iog.get());

            dir.deleteFile(iog.get(), name) catch {}; // cleanup: propagation impossible

        }

        var total: usize = 0;

        var tail: std.ArrayListUnmanaged(u8) = .empty;

        var buf: [4096]u8 = undefined;

        while (true) {
            const n = self.readStdoutChunk(&buf) catch |err| switch (err) {
                error.WouldBlock => break,

                // 0.17: readStreaming signals EOF via error.EndOfStream (never n == 0).
                error.EndOfStream => break,

                else => {
                    file.close(iog.get());

                    dir.deleteFile(iog.get(), name) catch {}; // cleanup: propagation impossible

                    return err;
                },
            };

            if (n == 0) break;

            const chunk = buf[0..n];

            try file.writeStreamingAll(iog.get(), chunk);

            total += n;

            // Keep a rolling tail window.

            try tail.appendSlice(a, chunk);

            if (tail.items.len > tail_cap) {
                const excess = tail.items.len - tail_cap;

                std.mem.copyForwards(u8, tail.items[0..tail_cap], tail.items[excess..]);

                tail.shrinkRetainingCapacity(tail_cap);
            }
        }

        try file.sync(iog.get());

        file.close(iog.get());

        return .{
            .artifact = try a.dupe(u8, name),

            .tail = try tail.toOwnedSlice(a),

            .total = total,
        };
    }

    pub const SpoolResult = struct {
        artifact: []const u8,

        tail: []const u8,

        total: usize,
    };

    /// Hello handshake deadline (ms).
    pub const hello_deadline_ms: i64 = 5_000;

    /// Default run completion deadline (ms). Caller may override via runReqTimeout.
    pub const default_run_deadline_ms: i64 = 5 * 60 * 1_000;

    /// Cancel acknowledgment deadline (ms). After expiry, escalate to SIGKILL.
    pub const cancel_deadline_ms: i64 = 2_000;

    pub fn connect(self: *ChildProc) !Hello {
        return self.connectControlled(std.math.maxInt(i64), null);
    }

    /// The handshake and run share the job's absolute deadline (Unix ms).
    pub fn connectControlled(self: *ChildProc, deadline_ms: i64, control: ?*RunControl) !Hello {
        const deadline = @min(deadline_ms, iog.unixMilli() +| hello_deadline_ms);
        try checkControl(deadline, control);
        var next = self.stub;
        try self.sendChecked(try next.hello(), deadline, control);
        self.stub = next;

        const ev = try self.recvEvent(deadline, control, null);

        return switch (ev) {
            .ready => |ready| ready,

            else => error.UnexpectedMsg,
        };
    }

    pub fn runReq(self: *ChildProc, req: Request) !RunResult {
        return self.runReqTimeout(req, default_run_deadline_ms);
    }

    pub fn runReqTimeout(self: *ChildProc, req: Request, timeout_ms: i64) !RunResult {
        const deadline = iog.unixMilli() +| timeout_ms;
        try self.sendRun(req, deadline, null);

        var res: RunResult = .{};

        while (true) {
            const ev = try self.recvEvent(deadline, null, null);

            switch (ev) {
                .out => |out| res.out = out,

                .usage => |usage| res.usage.add(usage.usage),

                .done => |done| {
                    res.done = done;

                    return res;
                },

                .err => |rpc_err| {
                    res.err = rpc_err;

                    return res;
                },

                else => return error.UnexpectedMsg,
            }
        }
    }

    /// Like `runReqTimeout` but feeds each RPC event to a `ProgressStream`,
    /// enabling incremental progress reporting while the child runs.
    pub fn runReqStreaming(self: *ChildProc, req: Request, timeout_ms: i64, ps: *ProgressStream) !RunResult {
        const deadline = iog.unixMilli() +| timeout_ms;
        try self.sendRun(req, deadline, null);

        var res: RunResult = .{};

        while (true) {
            const ev = try self.recvEvent(deadline, null, null);

            _ = ps.feed(ev);

            switch (ev) {
                .out => |out| res.out = out,

                .usage => |usage| res.usage.add(usage.usage),

                .done => |done| {
                    res.done = done;

                    return res;
                },

                .err => |rpc_err| {
                    res.err = rpc_err;

                    return res;
                },

                else => return error.UnexpectedMsg,
            }
        }
    }

    /// Like `runReqStreaming`, but the caller can stop the run and hand the
    /// child a message while it works (P20).
    ///
    /// The RPC channel is read in short slices: between two reads the run
    /// asks `control` whether it must stop and whether the child has a
    /// message. A stop ends the run with `done.stop = .canceled`; a message
    /// is sent to the child as a steer frame.
    pub fn runReqControlled(
        self: *ChildProc,
        req: Request,
        timeout_ms: i64,
        ps: *ProgressStream,
        control: ?*RunControl,
    ) !RunResult {
        return self.runControlled(req, iog.unixMilli() +| timeout_ms, ps, control);
    }

    /// Use the deadline already charged for spawn and handshake. The child
    /// expects a relative duration on the wire, and may have a tighter limit.
    pub fn runReqControlledUntil(
        self: *ChildProc,
        req: Request,
        deadline_ms: i64,
        ps: *ProgressStream,
        control: ?*RunControl,
    ) !RunResult {
        var bounded = req;
        if (req.deadline_ms) |ms| bounded.deadline_ms = @min(ms, deadline_ms -| iog.unixMilli());
        return self.runControlled(bounded, deadline_ms, ps, control);
    }

    fn runControlled(self: *ChildProc, req: Request, deadline: i64, ps: *ProgressStream, control: ?*RunControl) !RunResult {
        var res: RunResult = .{};
        const canceled: Done = .{ .id = req.id, .stop = .canceled };
        if (control) |ctl| if (ctl.isCanceled()) return .{ .done = canceled };
        if (iog.unixMilli() >= deadline) return error.Timeout;
        self.sendRun(req, deadline, control) catch |err| switch (err) {
            error.Canceled => return .{ .done = canceled },
            else => return err,
        };

        while (true) {
            const ev = self.recvEvent(deadline, control, ps) catch |err| switch (err) {
                error.Canceled => {
                    res.done = canceled;
                    return res;
                },
                else => return err,
            };

            _ = ps.feed(ev);

            switch (ev) {
                .out => |out| res.out = out,

                .usage => |usage| res.usage.add(usage.usage),

                .done => |done| {
                    res.done = done;

                    return res;
                },

                .err => |rpc_err| {
                    res.err = rpc_err;

                    return res;
                },

                else => return error.UnexpectedMsg,
            }
        }
    }

    pub fn cancelReq(self: *ChildProc) !Done {
        const deadline = iog.unixMilli() +| cancel_deadline_ms;
        return self.cancelUntil(deadline) catch |err| {
            if (err == error.Timeout) self.killEscalate();
            return err;
        };
    }

    fn cancelUntil(self: *ChildProc, deadline: i64) !Done {
        try self.sendChecked(try self.stub.cancel(), deadline, null);

        while (true) {
            const ev = try self.recvEvent(deadline, null, null);

            switch (ev) {
                .done => |done| return done,

                .err => |rpc_err| return if (rpc_err.fatal) error.UnexpectedMsg else error.UnexpectedMsg,

                else => {}, // .ready, .out: intermediate events skipped while draining to completion

            }
        }
    }

    /// SIGKILL the child process group immediately.
    fn killEscalate(self: *ChildProc) void {
        const b = @import("builtin");

        if (b.os.tag == .windows) {

            // Windows: the job object holds the whole child tree, so the

            // escalation kills the tree, not just the direct child.

            self.job.terminate();

            return;
        }

        if (b.os.tag == .windows or b.os.tag == .wasi) return;

        if (self.proc.id) |kid| {
            _ = std.posix.kill(-kid, std.posix.SIG.KILL) catch {};
        } // cleanup: propagation impossible

    }

    fn sendRun(self: *ChildProc, req: Request, deadline: i64, control: ?*RunControl) !void {
        var next = self.stub;
        try self.sendChecked(try next.run(req), deadline, control);
        self.stub = next;
    }

    fn checkControl(deadline: i64, control: ?*RunControl) !void {
        if (control) |ctl| if (ctl.isCanceled()) return error.Canceled;
        if (iog.unixMilli() >= deadline) return error.Timeout;
    }

    fn sendChecked(self: *ChildProc, frame: Frame, deadline: i64, control: ?*RunControl) !void {
        if (self.send_failed) return error.BrokenPipe;
        try checkControl(deadline, control);
        const raw = try encodeLineAlloc(self.alloc, frame);
        defer self.alloc.free(raw);
        if (raw.len - 1 > max_frame_len) return error.FrameTooLarge;

        var sent: usize = 0;
        errdefer {
            // A partial JSON record cannot be followed by another frame.
            if (sent != 0) self.send_failed = true;
        }
        while (sent < raw.len) {
            try checkControl(deadline, control);
            const bytes = raw[sent..];
            if (is_windows) {
                const n = self.writeWindows(bytes) catch |err| {
                    self.send_failed = true;
                    return err;
                };
                if (n != 0) {
                    sent += n;
                    continue;
                }
            } else {
                const rc = std.c.write(self.stdin_file.handle, bytes.ptr, @min(bytes.len, 64 * 1024));
                if (rc > 0) {
                    sent += @intCast(rc);
                    continue;
                }
                if (rc == 0) return error.BrokenPipe;
                switch (std.posix.errno(rc)) {
                    .INTR => continue,
                    .AGAIN => {},
                    .PIPE => return error.BrokenPipe,
                    else => return error.WriteFailed,
                }
            }
            const remaining = deadline -| iog.unixMilli();
            if (remaining <= 0) return error.Timeout;
            if (is_windows) {
                const delay: u64 = @intCast(@min(remaining, poll_sleep_ms));
                try iog.sleepNs(delay * std.time.ns_per_ms);
            } else {
                const posix = std.posix;
                var fds = [1]posix.pollfd{.{ .fd = self.stdin_file.handle, .events = posix.POLL.OUT, .revents = 0 }};
                _ = try posix.poll(&fds, @intCast(@min(remaining, control_poll_ms)));
                if (fds[0].revents & (posix.POLL.HUP | posix.POLL.ERR | posix.POLL.NVAL) != 0) return error.BrokenPipe;
            }
        }
    }

    /// Zig opens the parent end for writing data and attributes. Querying
    /// FilePipeLocalInformation also needs read access. Instead make this
    /// synchronous byte-stream handle complete writes with the space available.
    fn nonblockingWindowsInput(handle: std.os.windows.HANDLE) !void {
        const win = std.os.windows;
        const PipeInformation = extern struct { read_mode: u32, completion_mode: u32 };
        const complete_operation = 1;
        var mode: PipeInformation = .{ .read_mode = 0, .completion_mode = complete_operation };
        var iosb: win.IO_STATUS_BLOCK = undefined;
        const status = win.ntdll.NtSetInformationFile(handle, &iosb, &mode, @sizeOf(PipeInformation), .Pipe);
        if (status != .SUCCESS) return error.AgentPipeModeFailed;
    }

    /// A full pipe may accept zero bytes. sendChecked polls the deadline
    /// and cancellation before resuming at the exact byte offset.
    fn writeWindows(self: *ChildProc, bytes: []const u8) !usize {
        const win = std.os.windows;
        var iosb: win.IO_STATUS_BLOCK = undefined;
        // The child may have sent its hello without reading ours. On a
        // 4 KiB pipe a full-buffer request can then make no progress.
        const count: u32 = @intCast(@min(bytes.len, 2048));
        switch (win.ntdll.NtWriteFile(self.stdin_file.handle, null, null, null, &iosb, bytes.ptr, count, null, null)) {
            .SUCCESS => return iosb.Information,
            .PIPE_BUSY => return 0,
            .PIPE_BROKEN, .PIPE_DISCONNECTED, .PIPE_CLOSING => return error.BrokenPipe,
            else => return error.WriteFailed,
        }
    }

    fn recv(self: *ChildProc) !Frame {
        return self.recvDeadline(std.math.maxInt(i64));
    }

    /// Validate every frame, including transient ones, before exposing its
    /// text. Only ordinary events borrow the child's arena. A long stream of
    /// previews must cost no more than one decoded frame at a time.
    fn recvEvent(self: *ChildProc, deadline: i64, control: ?*RunControl, previews: ?*ProgressStream) !Event {
        const a = self.arena.allocator();
        // Preview callbacks may allocate from the same backing allocator.
        // Keep decoded records in reusable scratch until an event survives.
        var scratch = std.heap.ArenaAllocator.init(self.alloc);
        defer scratch.deinit();
        while (true) : (_ = scratch.reset(.retain_capacity)) {
            var parsed = try self.recvControlled(scratch.allocator(), deadline, control);
            defer parsed.deinit();
            var ev = try self.stub.recv(parsed.value);
            switch (ev) {
                .ready => |*ready| {
                    ready.agent_id = try a.dupe(u8, ready.agent_id);
                    ready.policy_hash = try a.dupe(u8, ready.policy_hash);
                },
                .out => |*out| {
                    if (out.kind.transient()) {
                        if (previews) |stream| switch (out.kind) {
                            .activity => if (stream.activity_fn) |push| {
                                const record = try std.json.parseFromSlice(Activity, scratch.allocator(), out.text, .{ .ignore_unknown_fields = true });
                                try push(stream.cb, record.value);
                            },
                            else => if (stream.preview_fn) |push| try push(stream.cb, out.text),
                        };
                        continue;
                    }
                    out.id = try a.dupe(u8, out.id);
                    out.text = try a.dupe(u8, out.text);
                },
                // recvUsage verified this exact id and left the run active.
                .usage => |*usage| usage.id = self.stub.activeId() orelse return error.InvalidState,
                .done => |*done| done.id = try a.dupe(u8, done.id),
                .err => |*rpc_err| {
                    if (rpc_err.id) |id| rpc_err.id = try a.dupe(u8, id);
                    rpc_err.code = try a.dupe(u8, rpc_err.code);
                    rpc_err.message = try a.dupe(u8, rpc_err.message);
                },
            }
            return ev;
        }
    }

    /// Check control between frames even if the child keeps the pipe full.
    /// During hello the child cannot take a steer yet, so leave it queued.
    fn recvControlled(self: *ChildProc, scratch: std.mem.Allocator, deadline: i64, control: ?*RunControl) !std.json.Parsed(Frame) {
        const ctl = control orelse return self.recvOwnedDeadline(scratch, deadline);
        while (true) {
            try checkControl(deadline, ctl);
            if (self.stub.state == .running) {
                if (ctl.takeSteer()) |text| {
                    try self.sendChecked(try self.stub.steer(text), deadline, ctl);
                }
            }
            const slice = @min(deadline, iog.unixMilli() +| control_poll_ms);
            return self.recvOwnedDeadline(scratch, slice) catch |err| switch (err) {
                error.Timeout => continue,
                else => return err,
            };
        }
    }

    fn recvDeadline(self: *ChildProc, deadline: i64) !Frame {
        return (try self.recvOwnedDeadline(self.arena.allocator(), deadline)).value;
    }

    /// One read per readiness notification. A child can stop mid-line, so
    /// keep the prefix and return to the timed wait for each new chunk.
    fn recvOwnedDeadline(self: *ChildProc, alloc: std.mem.Allocator, deadline: i64) !std.json.Parsed(Frame) {
        var chunk: [4096]u8 = undefined;
        var scanned: usize = 0;

        while (true) {
            const remain = deadline -| iog.unixMilli();
            if (remain <= 0) return error.Timeout;

            if (std.mem.indexOfScalarPos(u8, self.rpc_pending.items, scanned, '\n')) |idx| {
                if (idx > max_frame_len) return error.FrameTooLarge;
                const parsed = try decodeSlice(alloc, self.rpc_pending.items[0..idx]);

                const rest = self.rpc_pending.items[idx + 1 ..];

                std.mem.copyForwards(u8, self.rpc_pending.items[0..rest.len], rest);

                self.rpc_pending.shrinkRetainingCapacity(rest.len);

                return parsed;
            }

            scanned = self.rpc_pending.items.len;
            if (scanned > max_frame_len) return error.FrameTooLarge;
            // A bridge wake can arrive after its data was drained. An empty
            // wait is not a timeout. Recheck the same absolute deadline above.
            if (!try self.waitRpcMs(@intCast(@min(remain, std.math.maxInt(i32))))) continue;

            // The bridge reads the POSIX pipe directly. On Windows it drains
            // the queue filled by the event loop's reader thread.
            const n = self.el.bridgeRead(self.rpc_file.handle, &chunk) catch |err| switch (err) {

                // The bridge has nothing queued yet: wait again.

                error.WouldBlock => continue,

                // The reader thread hit a hard error: the channel is dead.

                error.BridgeFailed => return error.EndOfStream,

                else => return err,
            };

            if (n == 0) return error.EndOfStream;

            try self.rpc_pending.appendSlice(self.arena.allocator(), chunk[0..n]);
        }
    }

    fn waitRpcMs(self: *ChildProc, timeout_ms: i32) !bool {
        // Test seam: lets a test make the event-loop wait fail on demand.
        if (@import("builtin").is_test) if (test_wait_fault) |err| return err;

        var ev_buf: [event_loop.max_events]event_loop.Event = undefined;

        const events = try self.el.wait(timeout_ms, &ev_buf);

        for (events) |ev| {
            if (ev.fd == self.rpc_file.handle and ev.readable) return true;
        }

        // An internal wake has no readable descriptor. Never read a
        // blocking pipe until another wait confirms that it is ready.
        return false;
    }
};

/// Filename-safe identifier that is unique per child process on every
/// platform, used to name a child's spool artifact file.
///
/// Windows: `std.process.Child.id` is a process HANDLE, not a pid, so the pid
/// is read back from the handle with `GetProcessId`.  If that call fails (0)
/// or the child has no handle yet, the handle value - or the address of the
/// `Child` - is formatted as hex, which stays unique among the live children
/// of this process.
/// POSIX: `Child.id` is the pid itself.
fn childArtifactId(buf: []u8, child: *const std.process.Child) ![]const u8 {
    const win_ext = struct {
        extern "kernel32" fn GetProcessId(hProcess: std.os.windows.HANDLE) callconv(.winapi) std.os.windows.DWORD;
    };
    switch (@import("builtin").os.tag) {
        .windows => {
            const handle = child.id orelse return std.fmt.bufPrint(buf, "h{x}", .{@intFromPtr(child)});
            const pid = win_ext.GetProcessId(handle);
            if (pid == 0) return std.fmt.bufPrint(buf, "h{x}", .{@intFromPtr(handle)});
            return std.fmt.bufPrint(buf, "{d}", .{pid});
        },
        else => {
            const pid = child.id orelse return std.fmt.bufPrint(buf, "h{x}", .{@intFromPtr(child)});
            return std.fmt.bufPrint(buf, "{d}", .{pid});
        },
    }
}

/// SIGTERM the process group, poll for exit, escalate to SIGKILL.
/// When `el` is non-null, uses event-loop wait instead of a sleeping poll.
fn killAndWait(child: *std.process.Child, el: ?*EventLoop) void {
    const builtin = @import("builtin");

    if (builtin.os.tag == .windows or builtin.os.tag == .wasi) {
        _ = child.wait(iog.get()) catch {}; // cleanup: propagation impossible

        return;
    }

    const pid = child.id orelse return;

    // TERM the process group.

    std.posix.kill(-pid, std.posix.SIG.TERM) catch |err| switch (err) {
        error.ProcessNotFound => {
            _ = child.wait(iog.get()) catch {}; // cleanup: propagation impossible

            return;
        },

        else => {
            _ = child.wait(iog.get()) catch {}; // cleanup: propagation impossible

            return;
        },
    };

    // Poll with WNOHANG during grace period.

    var polls: u32 = 0;

    var ev_buf: [event_loop.max_events]event_loop.Event = undefined;

    while (polls < ChildProc.kill_polls) : (polls += 1) {

        // 0.17: posix.waitpid removed; linux.waitpid(pid, *status, flags) returns the pid (0 = still running under WNOHANG).

        var wstatus: i32 = 0;

        const res = std.os.linux.waitpid(pid, &wstatus, @intCast(std.c.W.NOHANG));

        if (res != 0) {
            child.id = undefined;

            return;
        }

        if (el) |loop| {
            _ = loop.wait(@intCast(ChildProc.poll_sleep_ms), &ev_buf) catch |err| {
                std.log.warn("killAndWait: event-loop wait failed during child cleanup: {s}", .{@errorName(err)});
            }; // cleanup: propagation impossible in deinit; failure logged above

        } else {

            // 0.17: sleep is Cancelable; a cancelled sleep means the grace
            // period is over, so escalate to SIGKILL below instead of spinning.
            iog.sleepNs(ChildProc.poll_sleep_ms * std.time.ns_per_ms) catch break;
        }
    }

    // Escalate to SIGKILL on the process group.

    std.posix.kill(-pid, std.posix.SIG.KILL) catch |err| switch (err) {
        error.ProcessNotFound => {},

        else => {}, // cleanup: SIGKILL best-effort, propagation impossible in deinit

    };

    _ = child.wait(iog.get()) catch {}; // cleanup: propagation impossible

}

fn setNonBlock(fd: std.posix.fd_t) !void {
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

fn linuxFdRange(first: std.posix.fd_t, last: std.posix.fd_t, flags: std.os.linux.CLOSE_RANGE) !void {
    const rc = std.os.linux.close_range(first, last, flags);
    switch (std.os.linux.errno(rc)) {
        .SUCCESS => {},
        .INVAL => return error.InvalidCloseRange,
        .NOSYS => return error.UnsupportedKernel,
        else => |err| return std.posix.unexpectedErrno(err),
    }
}

test "Linux close range syscall errors propagate in a libc build" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    try testing.expectError(error.InvalidCloseRange, linuxFdRange(4, 3, .{ .UNSHARE = false, .CLOEXEC = false }));
}

/// Keep open non-stdio descriptors out of bundled helpers on POSIX.
pub fn markOpenFdsCloexec() !void {
    if (@import("builtin").os.tag == .linux) {
        try linuxFdRange(3, std.math.maxInt(std.posix.fd_t), .{ .UNSHARE = false, .CLOEXEC = true });
        return;
    }

    const lim = try std.posix.getrlimit(.NOFILE);

    const max_fd: usize = @intCast(lim.cur);

    var fd: usize = 3;

    while (fd < max_fd) : (fd += 1) {
        const raw_fd: std.posix.fd_t = @intCast(fd);

        const flags_rc = std.posix.system.fcntl(raw_fd, std.posix.F.GETFD, @as(c_int, 0));

        switch (std.posix.errno(flags_rc)) {
            .SUCCESS => {
                const flags: c_int = @intCast(flags_rc);

                _ = std.posix.system.fcntl(raw_fd, std.posix.F.SETFD, flags | @as(c_int, std.posix.FD_CLOEXEC));
            },

            .BADF => {},

            else => |err| return std.posix.unexpectedErrno(err),
        }
    }
}

/// Close inherited fds >= 3, optionally keeping one fd open.
pub fn closeInheritedFds(keep_fd: ?std.posix.fd_t) !void {
    if (@import("builtin").os.tag == .windows or @import("builtin").os.tag == .wasi) return;

    if (@import("builtin").os.tag == .linux) {
        // The child may inherit descriptors above a lowered soft limit. Close
        // the complete table with no allocation between fork and exec.
        const linux = std.os.linux;
        const flags: linux.CLOSE_RANGE = .{ .UNSHARE = false, .CLOEXEC = false };
        if (keep_fd) |fd| {
            if (fd >= 3) {
                if (fd > 3) {
                    try linuxFdRange(3, fd - 1, flags);
                }
                if (fd < std.math.maxInt(std.posix.fd_t)) {
                    try linuxFdRange(fd + 1, std.math.maxInt(std.posix.fd_t), flags);
                }
                return;
            }
        }
        try linuxFdRange(3, std.math.maxInt(std.posix.fd_t), flags);
        return;
    }

    const lim = try std.posix.getrlimit(.NOFILE);

    const max_fd: usize = @intCast(lim.cur);

    var fd: usize = 3;

    while (fd < max_fd) : (fd += 1) {
        if (keep_fd) |k| {
            if (@as(usize, @intCast(k)) == fd) continue;
        }

        switch (std.posix.errno(std.posix.system.close(@intCast(fd)))) {
            .SUCCESS, .BADF => {},

            else => |err| return std.posix.unexpectedErrno(err),
        }
    }
}

pub fn encodeAlloc(alloc: std.mem.Allocator, frame: Frame) error{OutOfMemory}![]u8 {
    var out = frame;

    out.protocol_version = protocol_version;

    return std.json.Stringify.valueAlloc(alloc, out, .{});
}

pub fn encodeLineAlloc(alloc: std.mem.Allocator, frame: Frame) error{OutOfMemory}![]u8 {
    var buf_w: std.Io.Writer.Allocating = .init(alloc);
    defer buf_w.deinit();
    var out = frame;
    out.protocol_version = protocol_version;
    // This writer only grows memory. Encode straight into the line and
    // report allocation failures distinctly from errors on the actual pipe.
    std.json.Stringify.value(out, .{}, &buf_w.writer) catch return error.OutOfMemory;
    buf_w.writer.writeByte('\n') catch return error.OutOfMemory;
    return buf_w.toOwnedSlice();
}

pub fn decodeSlice(alloc: std.mem.Allocator, raw: []const u8) DecodeError!std.json.Parsed(Frame) {
    var parsed = try std.json.parseFromSlice(Frame, alloc, raw, .{
        .allocate = .alloc_always,
    });

    errdefer parsed.deinit();

    try validateFrame(parsed.value);

    return parsed;
}

fn validateFrame(frame: Frame) DecodeError!void {
    if (frame.protocol_version != protocol_version) return error.UnsupportedVersion;

    try validate(frame);
}

fn validate(frame: Frame) DecodeError!void {
    switch (frame.msg) {
        .hello => |hello| {
            try validateId(hello.agent_id);

            try validateHash(hello.policy_hash);
        },

        .run => |run| {
            try validateId(run.id);

            if (run.prompt.len == 0) return error.EmptyPrompt;

            if (run.profile) |profile| if (profile.len == 0) return error.EmptyProfile;

            if (run.model) |model| if (model.len == 0) return error.EmptyModel;
        },

        .cancel => |cancel| try validateId(cancel.id),

        .steer => |steer| {
            try validateId(steer.id);

            if (steer.text.len == 0) return error.EmptyText;
        },

        .out => |out| {
            try validateId(out.id);

            if (out.text.len == 0) return error.EmptyText;
        },

        .usage => |usage| try validateId(usage.id),

        .done => |done| try validateId(done.id),

        .err => |rpc_err| {
            if (rpc_err.id) |id| try validateId(id);

            if (rpc_err.code.len == 0) return error.EmptyCode;

            if (rpc_err.message.len == 0) return error.EmptyMessage;
        },
    }
}

fn validateId(id: []const u8) DecodeError!void {
    if (id.len == 0) return error.InvalidId;
}

fn validateHash(hash: []const u8) DecodeError!void {
    if (hash.len != hash_hex_len) return error.InvalidPolicyHash;

    for (hash) |c| {
        switch (c) {
            '0'...'9', 'a'...'f' => {},

            else => return error.InvalidPolicyHash,
        }
    }
}

fn propId(raw: []const u8) []const u8 {
    return if (raw.len == 0) "a" else raw;
}

fn propHash(buf: *[hash_hex_len]u8, a: u64, b: u64, c: u64, d: u64) void {
    var x = a ^ std.math.rotl(u64, b, 13) ^ std.math.rotl(u64, c, 29) ^ std.math.rotl(u64, d, 47);

    for (buf, 0..) |*dst, i| {
        x ^= 0x9e3779b97f4a7c15 +% @as(u64, @intCast(i));

        x = std.math.rotl(u64, x *% 0xbf58476d1ce4e5b9, 7);

        dst.* = "0123456789abcdef"[@intCast(x & 0x0f)];
    }
}

fn mutateValidHash(buf: *[hash_hex_len]u8, flip: u8) void {
    const idx: usize = @intCast(flip % hash_hex_len);

    buf[idx] = if (buf[idx] == 'f') '0' else 'f';
}

fn mutateInvalidHash(buf: *[hash_hex_len]u8, flip: u8) void {
    const idx: usize = @intCast(flip % hash_hex_len);

    buf[idx] = 'x';
}

/// Status of an individual agent execution.
pub const AgentStatus = enum {
    running,

    done,

    err,

    canceled,

    pub fn fromEvent(ev: Event) AgentStatus {
        return switch (ev) {
            .out, .usage => .running,

            .done => |d| switch (d.stop) {
                .done => .done,

                .canceled => .canceled,

                .err => .err,
            },

            .err => .err,

            .ready => .running,
        };
    }

    pub fn terminal(self: AgentStatus) bool {
        return self != .running;
    }

    pub fn fromRunResult(res: ChildProc.RunResult) AgentStatus {
        if (res.err != null) return .err;

        if (res.done) |d| return switch (d.stop) {
            .done => .done,

            .canceled => .canceled,

            .err => .err,
        };

        return .err;
    }
};

/// Per-agent tracking entry for parallel execution.
pub const AgentEntry = struct {
    id: []const u8,

    status: AgentStatus = .running,

    out_bytes: usize = 0,

    usage: Usage = .{},

    last_line: ?[]const u8 = null,

    started_ms: i64 = 0,

    ended_ms: i64 = 0,
};

/// Progress event emitted by `ProgressStream`.
pub const ProgressEvent = union(ProgressTag) {
    out: ProgressOut,

    usage: Usage,

    done: ProgressDone,

    err: ProgressErr,

    pub const ProgressOut = struct {
        agent_id: []const u8,

        text: []const u8,
    };

    pub const ProgressDone = struct {
        agent_id: []const u8,

        status: AgentStatus,
    };

    pub const ProgressErr = struct {
        agent_id: []const u8,

        code: []const u8,

        message: []const u8,
    };
};

pub const ProgressTag = enum {
    out,

    usage,

    done,

    err,
};

/// Callback type for progress events.
pub const ProgressCb = struct {
    vt: *const Vt,

    pub const Vt = struct {
        push: *const fn (self: *ProgressCb, ev: ProgressEvent) void,
    };

    pub fn push(self: *ProgressCb, ev: ProgressEvent) void {
        self.vt.push(self, ev);
    }

    pub fn Bind(comptime T: type, comptime push_fn: fn (*T, ProgressEvent) void) type {
        return struct {
            pub const vt = Vt{
                .push = pushFn,
            };

            fn pushFn(cb: *ProgressCb, ev: ProgressEvent) void {
                const self: *T = @fieldParentPtr("cb", cb);

                push_fn(self, ev);
            }
        };
    }
};

/// Non-blocking progress stream that wraps a `Stub` and forwards
/// decoded RPC events to a `ProgressCb`. Designed for use by the
/// agent tool handler to emit incremental status while the child runs.
pub const ProgressStream = struct {
    stub: *Stub,

    agent_id: []const u8,

    cb: *ProgressCb,

    /// Controlled runs only. Text is borrowed until the callback returns.
    preview_fn: ?*const fn (*ProgressCb, []const u8) anyerror!void = null,

    /// Controlled runs only, like `preview_fn`: what the child does now.
    activity_fn: ?*const fn (*ProgressCb, Activity) anyerror!void = null,

    status: AgentStatus = .running,

    pub fn init(stub: *Stub, agent_id: []const u8, cb: *ProgressCb) ProgressStream {
        return .{
            .stub = stub,

            .agent_id = agent_id,

            .cb = cb,
        };
    }

    /// Feed a decoded RPC event into the stream. Updates status and
    /// emits to the callback. Returns the new status.
    pub fn feed(self: *ProgressStream, ev: Event) AgentStatus {
        if (ev == .out and ev.out.kind.transient()) return self.status;
        self.status = AgentStatus.fromEvent(ev);

        switch (ev) {
            .out => |o| self.cb.push(.{ .out = .{
                .agent_id = self.agent_id,

                .text = o.text,
            } }),

            .usage => |u| self.cb.push(.{ .usage = u.usage }),

            .done => |d| self.cb.push(.{ .done = .{
                .agent_id = self.agent_id,

                .status = AgentStatus.fromEvent(.{ .done = d }),
            } }),

            .err => |e| self.cb.push(.{ .err = .{
                .agent_id = self.agent_id,

                .code = e.code,

                .message = e.message,
            } }),

            .ready => {},
        }

        return self.status;
    }

    pub fn isDone(self: *const ProgressStream) bool {
        return self.status.terminal();
    }
};

/// Tracks multiple concurrent agents and aggregates their status.
pub const MultiTracker = struct {
    entries: [max_agents]AgentEntry = undefined,

    len: u8 = 0,

    pub const max_agents: u8 = 8;

    pub fn add(self: *MultiTracker, id: []const u8, now_ms: i64) error{Overflow}!u8 {
        if (self.len >= max_agents) return error.Overflow;

        const idx = self.len;

        self.entries[idx] = .{
            .id = id,

            .started_ms = now_ms,
        };

        self.len += 1;

        return idx;
    }

    pub fn update(self: *MultiTracker, idx: u8, ev: ProgressEvent, now_ms: i64) void {
        if (idx >= self.len) return;

        var e = &self.entries[idx];

        switch (ev) {
            .out => |o| {
                e.out_bytes += o.text.len;

                e.last_line = lastLine(o.text);
            },

            .usage => |u| e.usage.add(u),

            .done => |d| {
                e.status = d.status;

                e.ended_ms = now_ms;
            },

            .err => {
                e.status = .err;

                e.ended_ms = now_ms;
            },
        }
    }

    pub fn allDone(self: *const MultiTracker) bool {
        for (self.entries[0..self.len]) |e| {
            if (!e.status.terminal()) return false;
        }

        return self.len > 0;
    }

    pub fn countByStatus(self: *const MultiTracker, s: AgentStatus) u8 {
        var n: u8 = 0;

        for (self.entries[0..self.len]) |e| {
            if (e.status == s) n += 1;
        }

        return n;
    }

    pub fn get(self: *const MultiTracker, idx: u8) ?AgentEntry {
        if (idx >= self.len) return null;

        return self.entries[idx];
    }
};

fn lastLine(text: []const u8) ?[]const u8 {
    if (text.len == 0) return null;

    const trimmed = std.mem.trimEnd(u8, text, "\n");

    if (trimmed.len == 0) return null;

    if (std.mem.lastIndexOfScalar(u8, trimmed, '\n')) |pos| {
        return trimmed[pos + 1 ..];
    }

    return trimmed;
}

/// Background agent: spawns a child on a monitor thread, posts progress
/// to a thread-safe callback, and collects the final result.
pub const BgAgent = struct {
    alloc: std.mem.Allocator,

    agent_id: []const u8,

    policy_hash: []const u8,

    status: std.atomic.Value(u8) = std.atomic.Value(u8).init(@backingInt(AgentStatus.running)),

    result: ?ChildProc.RunResult = null,

    /// Arena detached from child proc, keeps result slices alive.
    result_arena: ?std.heap.ArenaAllocator = null,

    err_msg: ?[]u8 = null,

    thr: ?std.Thread = null,

    wake_w: std.posix.fd_t,

    wake_r: std.posix.fd_t,

    pub fn init(alloc: std.mem.Allocator, agent_id: []const u8, policy_hash: []const u8) !BgAgent {
        const wake = try wake_pair.make();

        errdefer {
            wake_pair.close(wake[0]);

            wake_pair.close(wake[1]);
        }

        return .{
            .alloc = alloc,

            .agent_id = agent_id,

            .policy_hash = policy_hash,

            .wake_r = wake[0],

            .wake_w = wake[1],
        };
    }

    pub fn deinit(self: *BgAgent) void {
        if (self.thr) |thr| thr.join();

        if (self.result_arena) |*a| a.deinit();

        wake_pair.close(self.wake_r);

        wake_pair.close(self.wake_w);

        if (self.err_msg) |m| self.alloc.free(m);
    }

    /// Spawn the child and start the monitor thread.
    pub fn start(self: *BgAgent, prompt: []const u8, cb: *ProgressCb) !void {
        const ctx = try self.alloc.create(ThreadCtx);

        errdefer self.alloc.destroy(ctx);

        const prompt_copy = try self.alloc.dupe(u8, prompt);

        errdefer self.alloc.free(prompt_copy);

        ctx.* = .{
            .bg = self,

            .prompt = prompt_copy,

            .cb = cb,
        };

        self.thr = try std.Thread.spawn(.{}, monitorThread, .{ctx});
    }

    pub fn getStatus(self: *const BgAgent) AgentStatus {
        return @fromBackingInt(@intCast(self.status.load(.acquire)));
    }

    pub fn isDone(self: *const BgAgent) bool {
        return self.getStatus().terminal();
    }

    /// Join the monitor thread and return the result. Call only after `isDone()`.
    pub fn join(self: *BgAgent) ?ChildProc.RunResult {
        if (self.thr) |thr| {
            thr.join();

            self.thr = null;
        }

        return self.result;
    }

    const ThreadCtx = struct {
        bg: *BgAgent,

        prompt: []u8,

        cb: *ProgressCb,
    };

    fn monitorThread(ctx: *ThreadCtx) void {
        defer ctx.bg.alloc.destroy(ctx);

        defer ctx.bg.alloc.free(ctx.prompt);

        defer ctx.bg.nudge();

        var child = ChildProc.spawnAgent(
            ctx.bg.alloc,

            ctx.bg.agent_id,

            ctx.bg.policy_hash,
        ) catch |err| {
            ctx.bg.setErr(err);

            return;
        };

        _ = child.connect() catch |err| {
            child.deinit();

            ctx.bg.setErr(err);

            return;
        };

        var ps = ProgressStream.init(&child.stub, ctx.bg.agent_id, ctx.cb);

        const res = child.runReqStreaming(
            .{ .id = "bg-0", .prompt = ctx.prompt },

            ChildProc.default_run_deadline_ms,

            &ps,
        ) catch |err| {
            child.deinit();

            ctx.bg.setErr(err);

            return;
        };

        // Detach the arena from child so result slices stay valid.

        // Manually clean up child resources without freeing the arena.

        ctx.bg.result_arena = child.arena;

        child.stdin_file.close(iog.get());

        child.stdout_file.close(iog.get());

        child.rpc_file.close(iog.get());

        killAndWait(&child.proc, &child.el);

        child.el.deinit();

        ctx.bg.result = res;

        ctx.bg.status.store(@backingInt(AgentStatus.fromRunResult(res)), .release);
    }

    fn setErr(self: *BgAgent, err: anyerror) void {
        self.err_msg = std.fmt.allocPrint(self.alloc, "{s}", .{@errorName(err)}) catch null; // OOM: monitor thread, void return — error status still set below

        self.status.store(@backingInt(AgentStatus.err), .release);
    }

    fn nudge(self: *BgAgent) void {
        wake_pair.signal(self.wake_w); // cleanup: propagation impossible

    }
};

/// Pool of concurrent background agents with bounded capacity.
pub const BgPool = struct {
    alloc: std.mem.Allocator,

    agents: [MultiTracker.max_agents]?*BgAgent = @splat(null),

    len: u8 = 0,

    tracker: MultiTracker = .{},

    pub fn init(alloc: std.mem.Allocator) BgPool {
        return .{ .alloc = alloc };
    }

    pub fn deinit(self: *BgPool) void {
        var i: u8 = 0;

        while (i < self.len) : (i += 1) {
            if (self.agents[i]) |a| {
                a.deinit();

                self.alloc.destroy(a);
            }
        }
    }

    /// Spawn a new background agent. Returns its index.
    pub fn spawn(
        self: *BgPool,
        agent_id: []const u8,
        policy_hash: []const u8,
        prompt: []const u8,
        cb: *ProgressCb,
    ) !u8 {
        if (self.len >= MultiTracker.max_agents) return error.Overflow;

        const now = iog.unixMilli();

        const idx = try self.tracker.add(agent_id, now);

        const bg = try self.alloc.create(BgAgent);

        errdefer self.alloc.destroy(bg);

        bg.* = try BgAgent.init(self.alloc, agent_id, policy_hash);

        errdefer bg.deinit();

        try bg.start(prompt, cb);

        self.agents[idx] = bg;

        self.len += 1;

        return idx;
    }

    /// Poll all agents, update tracker, return true if all done.
    pub fn pollAll(self: *BgPool) bool {
        const now = iog.unixMilli();

        var i: u8 = 0;

        while (i < self.len) : (i += 1) {
            if (self.agents[i]) |a| {
                const s = a.getStatus();

                if (s.terminal() and !self.tracker.entries[i].status.terminal()) {
                    self.tracker.entries[i].status = s;

                    self.tracker.entries[i].ended_ms = now;
                }
            }
        }

        return self.tracker.allDone();
    }

    pub fn allDone(self: *const BgPool) bool {
        return self.tracker.allDone();
    }

    pub fn get(self: *const BgPool, idx: u8) ?*BgAgent {
        if (idx >= self.len) return null;

        return self.agents[idx];
    }
};

test "frame hello roundtrip enforces protocol version" {
    const OhSnap = @import("ohsnap");

    const oh = OhSnap{};

    const hash =
        "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";

    const frame = Frame.init(7, .{
        .hello = .{
            .role = .child,

            .agent_id = "agent-core",

            .policy_hash = hash,
        },
    });

    const raw = try encodeAlloc(testing.allocator, frame);

    defer testing.allocator.free(raw);

    var parsed = try decodeSlice(testing.allocator, raw);

    defer parsed.deinit();

    try testing.expectEqual(@as(u16, protocol_version), parsed.value.protocol_version);

    try testing.expectEqual(@as(u32, 7), parsed.value.seq);

    try oh.snap(@src(),
        \\core.agent.Msg
        \\  .hello: core.agent.Hello
        \\    .role: core.agent.Role
        \\      .child
        \\    .agent_id: []const u8
        \\      "agent-core"
        \\    .policy_hash: []const u8
        \\      "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
    ).expectEqual(parsed.value.msg);
}

test "decode rejects missing protocol version" {
    const raw =
        "{\"seq\":1,\"msg\":{\"run\":{\"id\":\"job-1\",\"prompt\":\"hi\"}}}";

    try testing.expectError(error.MissingField, decodeSlice(testing.allocator, raw));
}

test "decode rejects future protocol version" {
    const raw =
        "{\"protocol_version\":9,\"seq\":1,\"msg\":{\"run\":{\"id\":\"job-1\",\"prompt\":\"hi\"}}}";

    try testing.expectError(error.UnsupportedVersion, decodeSlice(testing.allocator, raw));
}

test "driver path resolves current executable" {
    const path = try driverPathAlloc(testing.allocator);

    defer testing.allocator.free(path);

    try testing.expect(path.len > 0);

    try testing.expect(std.fs.path.isAbsolute(path));
}

test "decode rejects unknown fields" {
    const raw =
        "{\"protocol_version\":1,\"seq\":1,\"msg\":{\"done\":{\"id\":\"job-1\",\"truncated\":false}},\"extra\":true}";

    try testing.expectError(error.UnknownField, decodeSlice(testing.allocator, raw));
}

test "decode rejects invalid policy hash" {
    const raw =
        "{\"protocol_version\":1,\"seq\":1,\"msg\":{\"hello\":{\"role\":\"child\",\"agent_id\":\"agent-core\",\"policy_hash\":\"deadbeef\"}}}";

    try testing.expectError(error.InvalidPolicyHash, decodeSlice(testing.allocator, raw));
}

test "decode rejects empty run prompt" {
    const raw =
        "{\"protocol_version\":1,\"seq\":1,\"msg\":{\"run\":{\"id\":\"job-1\",\"prompt\":\"\"}}}";

    try testing.expectError(error.EmptyPrompt, decodeSlice(testing.allocator, raw));
}

test "info output and truncation survive roundtrip" {
    const OhSnap = @import("ohsnap");

    const oh = OhSnap{};

    const frame = Frame.init(3, .{
        .out = .{
            .id = "job-7",

            .kind = .info,

            .text = "delegated to child agent",
        },
    });

    const out_raw = try encodeLineAlloc(testing.allocator, frame);

    defer testing.allocator.free(out_raw);

    try testing.expectEqual(@as(u8, '\n'), out_raw[out_raw.len - 1]);

    var out_parsed = try decodeSlice(testing.allocator, out_raw[0 .. out_raw.len - 1]);

    defer out_parsed.deinit();

    try oh.snap(@src(),
        \\core.agent.Msg
        \\  .out: core.agent.Out
        \\    .id: []const u8
        \\      "job-7"
        \\    .kind: core.agent.OutputKind
        \\      .info
        \\    .text: []const u8
        \\      "delegated to child agent"
    ).expectEqual(out_parsed.value.msg);

    const done = Frame.init(4, .{
        .done = .{
            .id = "job-7",

            .stop = .done,

            .truncated = true,
        },
    });

    const done_raw = try encodeAlloc(testing.allocator, done);

    defer testing.allocator.free(done_raw);

    var done_parsed = try decodeSlice(testing.allocator, done_raw);

    defer done_parsed.deinit();

    try oh.snap(@src(),
        \\core.agent.Msg
        \\  .done: core.agent.Done
        \\    .id: []const u8
        \\      "job-7"
        \\    .stop: core.agent.Stop
        \\      .done
        \\    .truncated: bool = true
    ).expectEqual(done_parsed.value.msg);
}

// The definition's tool lists and the parent's profile cross the RPC: the
// stub copies them into the run frame, and they survive the JSON the child
// reads. Dropping one of the copies left the child with every tool, or in
// another profile, and no test noticed.
test "a run frame carries the tool lists and the pi profile through the stub and JSON" {
    const hash = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";
    var stub = try Stub.init("tool-parent", hash);
    _ = try stub.hello();
    _ = try stub.recv(Frame.init(4, .{ .hello = .{ .role = .child, .agent_id = "agent-child", .policy_hash = hash } }));
    const frame = try stub.run(.{
        .id = "job-1",
        .prompt = "p",
        .tools = "read,grep",
        .exclude_tools = "bash",
        .pi_profile = "/profiles/isolated",
    });
    const raw = try encodeAlloc(testing.allocator, frame);
    defer testing.allocator.free(raw);
    var parsed = try decodeSlice(testing.allocator, raw);
    defer parsed.deinit();
    const got = switch (parsed.value.msg) {
        .run => |value| value,
        else => return error.TestUnexpectedResult,
    };
    try testing.expectEqualStrings("read,grep", got.tools orelse return error.TestUnexpectedResult);
    try testing.expectEqualStrings("bash", got.exclude_tools orelse return error.TestUnexpectedResult);
    try testing.expectEqualStrings("/profiles/isolated", got.pi_profile orelse return error.TestUnexpectedResult);
    try testing.expect(!got.native);

    // A native parent: the frame says so, and names no profile.
    var native_stub = try Stub.init("tool-parent", hash);
    _ = try native_stub.hello();
    _ = try native_stub.recv(Frame.init(4, .{ .hello = .{ .role = .child, .agent_id = "agent-child", .policy_hash = hash } }));
    const native_raw = try encodeAlloc(testing.allocator, try native_stub.run(.{ .id = "job-2", .prompt = "p", .native = true }));
    defer testing.allocator.free(native_raw);
    var native_parsed = try decodeSlice(testing.allocator, native_raw);
    defer native_parsed.deinit();
    switch (native_parsed.value.msg) {
        .run => |value| {
            try testing.expect(value.native);
            try testing.expect(value.pi_profile == null);
        },
        else => return error.TestUnexpectedResult,
    }
}

test "stub handshake run output done flow" {
    const OhSnap = @import("ohsnap");

    const oh = OhSnap{};

    const hash =
        "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";

    var stub = try Stub.init("tool-parent", hash);

    const hello = try stub.hello();

    try testing.expectEqual(@as(u32, 1), hello.seq);

    try testing.expectEqual(Stub.State.wait_hello, stub.state);

    try testing.expect(stub.activeId() == null);

    try oh.snap(@src(),
        \\core.agent.Msg
        \\  .hello: core.agent.Hello
        \\    .role: core.agent.Role
        \\      .parent
        \\    .agent_id: []const u8
        \\      "tool-parent"
        \\    .policy_hash: []const u8
        \\      "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
    ).expectEqual(hello.msg);

    const ready = try stub.recv(Frame.init(4, .{
        .hello = .{
            .role = .child,

            .agent_id = "agent-child",

            .policy_hash = hash,
        },
    }));

    try testing.expectEqual(Stub.State.idle, stub.state);

    try oh.snap(@src(),
        \\core.agent.Event
        \\  .ready: core.agent.Hello
        \\    .role: core.agent.Role
        \\      .child
        \\    .agent_id: []const u8
        \\      "agent-child"
        \\    .policy_hash: []const u8
        \\      "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
    ).expectEqual(ready);

    const run = try stub.run(.{
        .id = "job-1",

        .prompt = "delegate this",
    });

    try testing.expectEqual(@as(u32, 2), run.seq);

    try testing.expectEqual(Stub.State.running, stub.state);

    try testing.expectEqualStrings("job-1", stub.activeId().?);

    try oh.snap(@src(),
        \\core.agent.Msg
        \\  .run: core.agent.Run
        \\    .id: []const u8
        \\      "job-1"
        \\    .prompt: []const u8
        \\      "delegate this"
        \\    .profile: ?[]const u8
        \\      null
        \\    .model: ?[]const u8
        \\      null
        \\    .system_prompt: ?[]const u8
        \\      null
        \\    .system_prompt_mode: ?[]const u8
        \\      null
        \\    .thinking: ?[]const u8
        \\      null
        \\    .tools: ?[]const u8
        \\      null
        \\    .exclude_tools: ?[]const u8
        \\      null
        \\    .pi_profile: ?[]const u8
        \\      null
        \\    .native: bool = false
        \\    .private: bool = false
        \\    .tool_budget_hard: ?f64
        \\      null
        \\    .tool_budget_soft: ?f64
        \\      null
        \\    .tool_budget_block: ?core.subagent_budget.Block
        \\      null
        \\    .deadline_ms: ?i64
        \\      null
        \\    .checkpoint_ms: ?i64
        \\      null
        \\    .activity: bool = false
    ).expectEqual(run.msg);

    const out_ev = try stub.recv(Frame.init(5, .{
        .out = .{
            .id = "job-1",

            .kind = .info,

            .text = "delegated to child agent",
        },
    }));

    try oh.snap(@src(),
        \\core.agent.Event
        \\  .out: core.agent.Out
        \\    .id: []const u8
        \\      "job-1"
        \\    .kind: core.agent.OutputKind
        \\      .info
        \\    .text: []const u8
        \\      "delegated to child agent"
    ).expectEqual(out_ev);

    const done_ev = try stub.recv(Frame.init(6, .{
        .done = .{
            .id = "job-1",

            .stop = .done,

            .truncated = false,
        },
    }));

    try testing.expectEqual(Stub.State.idle, stub.state);

    try testing.expect(stub.activeId() == null);

    try oh.snap(@src(),
        \\core.agent.Event
        \\  .done: core.agent.Done
        \\    .id: []const u8
        \\      "job-1"
        \\    .stop: core.agent.Stop
        \\      .done
        \\    .truncated: bool = false
    ).expectEqual(done_ev);
}

test "stub rejects run before child hello" {
    const hash =
        "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";

    var stub = try Stub.init("tool-parent", hash);

    try testing.expectError(error.InvalidState, stub.run(.{
        .id = "job-1",

        .prompt = "delegate this",
    }));
}

test "stub cancel keeps run live until terminal frame" {
    const OhSnap = @import("ohsnap");

    const oh = OhSnap{};

    const hash =
        "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";

    var stub = try Stub.init("tool-parent", hash);

    _ = try stub.hello();

    _ = try stub.recv(Frame.init(1, .{
        .hello = .{
            .role = .child,

            .agent_id = "agent-child",

            .policy_hash = hash,
        },
    }));

    _ = try stub.run(.{
        .id = "job-2",

        .prompt = "delegate this too",
    });

    const cancel = try stub.cancel();

    try testing.expectEqual(@as(u32, 3), cancel.seq);

    try testing.expectEqual(Stub.State.running, stub.state);

    try testing.expectEqualStrings("job-2", stub.activeId().?);

    try oh.snap(@src(),
        \\core.agent.Msg
        \\  .cancel: core.agent.Cancel
        \\    .id: []const u8
        \\      "job-2"
    ).expectEqual(cancel.msg);

    const done_ev = try stub.recv(Frame.init(2, .{
        .done = .{
            .id = "job-2",

            .stop = .canceled,

            .truncated = true,
        },
    }));

    try testing.expectEqual(Stub.State.idle, stub.state);

    try testing.expect(stub.activeId() == null);

    try oh.snap(@src(),
        \\core.agent.Event
        \\  .done: core.agent.Done
        \\    .id: []const u8
        \\      "job-2"
        \\    .stop: core.agent.Stop
        \\      .canceled
        \\    .truncated: bool = true
    ).expectEqual(done_ev);
}

test "stub rejects mismatched run id" {
    const hash =
        "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";

    var stub = try Stub.init("tool-parent", hash);

    _ = try stub.hello();

    _ = try stub.recv(Frame.init(1, .{
        .hello = .{
            .role = .child,

            .agent_id = "agent-child",

            .policy_hash = hash,
        },
    }));

    _ = try stub.run(.{
        .id = "job-3",

        .prompt = "delegate again",
    });

    try testing.expectError(error.UnexpectedId, stub.recv(Frame.init(2, .{
        .out = .{
            .id = "job-x",

            .kind = .text,

            .text = "wrong job",
        },
    })));
}

test "stub rejects out of order inbound seq" {
    const hash =
        "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";

    var stub = try Stub.init("tool-parent", hash);

    _ = try stub.hello();

    _ = try stub.recv(Frame.init(7, .{
        .hello = .{
            .role = .child,

            .agent_id = "agent-child",

            .policy_hash = hash,
        },
    }));

    _ = try stub.run(.{
        .id = "job-4",

        .prompt = "delegate seq",
    });

    try testing.expectError(error.SeqOrder, stub.recv(Frame.init(7, .{
        .out = .{
            .id = "job-4",

            .kind = .text,

            .text = "late frame",
        },
    })));
}

test "spawned child handshake and run succeed" {
    const OhSnap = @import("ohsnap");

    const build_options = @import("build_options");

    const oh = OhSnap{};

    const hash =
        "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";

    var child = try ChildProc.spawnHarness(testing.allocator, build_options.agent_child_harness_path, .echo, "agent-child", hash);

    defer child.deinit();

    const ready = try child.connect();

    const res = try child.runReq(.{
        .id = "job-1",

        .prompt = "delegate this",
    });

    const Snap = struct {
        ready: Hello,

        out: ?Out,

        done: ?Done,
    };

    try oh.snap(@src(),
        \\core.agent.test.spawned child handshake and run succeed.Snap
        \\  .ready: core.agent.Hello
        \\    .role: core.agent.Role
        \\      .child
        \\    .agent_id: []const u8
        \\      "agent-child"
        \\    .policy_hash: []const u8
        \\      "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
        \\  .out: ?core.agent.Out
        \\    .id: []const u8
        \\      "job-1"
        \\    .kind: core.agent.OutputKind
        \\      .info
        \\    .text: []const u8
        \\      "echo:delegate this"
        \\  .done: ?core.agent.Done
        \\    .id: []const u8
        \\      "job-1"
        \\    .stop: core.agent.Stop
        \\      .done
        \\    .truncated: bool = false
    ).expectEqual(Snap{
        .ready = ready,

        .out = res.out,

        .done = res.done,
    });
}

test "spawned child rejects mismatched policy hash" {
    const build_options = @import("build_options");

    const hash =
        "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";

    var child = try ChildProc.spawnHarness(testing.allocator, build_options.agent_child_harness_path, .mismatch, "agent-child", hash);

    defer child.deinit();

    try testing.expectError(error.PolicyMismatch, child.connect());
}

test "spawned child rejects empty policy hash" {
    const build_options = @import("build_options");

    const hash =
        "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";

    var child = try ChildProc.spawnHarness(testing.allocator, build_options.agent_child_harness_path, .empty_hash, "agent-child", hash);

    defer child.deinit();

    try testing.expectError(error.InvalidPolicyHash, child.connect());
}

test "spawned child rejects invalid policy hash" {
    const build_options = @import("build_options");

    const hash =
        "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";

    var child = try ChildProc.spawnHarness(testing.allocator, build_options.agent_child_harness_path, .invalid_hash, "agent-child", hash);

    defer child.deinit();

    try testing.expectError(error.InvalidPolicyHash, child.connect());
}

test "spawned child accepts inherited policy hash" {
    const OhSnap = @import("ohsnap");

    const build_options = @import("build_options");

    const oh = OhSnap{};

    const hash =
        "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";

    var child = try ChildProc.spawnHarness(testing.allocator, build_options.agent_child_harness_path, .echo, "agent-child", hash);

    defer child.deinit();

    const hello = try child.connect();

    const res = try child.runReq(.{
        .id = "job-echo",

        .prompt = "inherit",
    });

    const Snap = struct {
        hello: Hello,

        out: ?Out,

        done: ?Done,
    };

    try oh.snap(@src(),
        \\core.agent.test.spawned child accepts inherited policy hash.Snap
        \\  .hello: core.agent.Hello
        \\    .role: core.agent.Role
        \\      .child
        \\    .agent_id: []const u8
        \\      "agent-child"
        \\    .policy_hash: []const u8
        \\      "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
        \\  .out: ?core.agent.Out
        \\    .id: []const u8
        \\      "job-echo"
        \\    .kind: core.agent.OutputKind
        \\      .info
        \\    .text: []const u8
        \\      "echo:inherit"
        \\  .done: ?core.agent.Done
        \\    .id: []const u8
        \\      "job-echo"
        \\    .stop: core.agent.Stop
        \\      .done
        \\    .truncated: bool = false
    ).expectEqual(Snap{
        .hello = hello,

        .out = res.out,

        .done = res.done,
    });
}

test "spawned child inherits only stdio and rpc fds" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;

    // POSIX fd-inheritance probe: /dev/null open + waitpid fd reporting have

    // no direct windows equivalent (handle inheritance differs).

    const build_options = @import("build_options");

    const hash =
        "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";

    // Occupy the low descriptors so the RPC pipe is above the probe's old

    // fd 63 ceiling. Keep every descriptor open until the child has reported.

    var held: [65]c_int = undefined;

    var held_len: usize = 0;

    defer {
        for (held[0..held_len]) |fd| _ = std.c.close(fd);
    }

    while (held_len < held.len) {
        const fd = std.c.open("/dev/null", .{ .ACCMODE = .RDONLY }, @as(c_uint, 0));

        if (fd < 0) return error.SystemResources;

        held[held_len] = fd;

        held_len += 1;

        if (fd >= 64) break;
    }

    // One deliberately high inherited descriptor exercises the production
    // close range without opening thousands of files.
    const high_fd: ?std.posix.fd_t = if (@import("builtin").os.tag == .linux) blk: {
        const rc = std.posix.system.fcntl(held[0], std.posix.F.DUPFD, @as(c_int, 2048));
        switch (std.posix.errno(rc)) {
            .SUCCESS => break :blk @intCast(rc),
            else => |err| return std.posix.unexpectedErrno(err),
        }
    } else null;
    defer if (high_fd) |fd| {
        _ = std.c.close(fd);
    };

    for ([_]ChildMode{ .fd_report, .fd_report_before_close }) |mode| {
        var child = try ChildProc.spawnHarness(testing.allocator, build_options.agent_child_harness_path, mode, "agent-child", hash);

        defer child.deinit();

        _ = try child.connect();

        const res = try child.runReq(.{
            .id = "job-fd",

            .prompt = "list fds",
        });

        const out = res.out orelse return error.TestUnexpectedResult;

        // Child should have: 0 (stdin), 1 (stdout), 2 (stderr/null), and the RPC write fd.

        // The leaked fd must not appear.

        var has_rpc = false;

        var it = std.mem.tokenizeScalar(u8, out.text, ',');

        while (it.next()) |tok| {
            const fd_val = std.fmt.parseInt(i32, tok, 10) catch return error.TestUnexpectedResult;

            if (fd_val != 0 and fd_val != 1 and fd_val != 2) {

                // Must be the RPC fd, and only one extra.

                if (has_rpc) return error.TestUnexpectedResult;

                try testing.expect(fd_val > 64);

                has_rpc = true;
            }

            if (high_fd) |fd| try testing.expect(fd_val != fd);

            for (held[0..held_len]) |held_fd| {
                if (fd_val > 2 and fd_val == held_fd) return error.TestUnexpectedResult;
            }
        }

        try testing.expect(has_rpc);
    }
}

test "spawned child runs in its own process group" {
    const build_options = @import("build_options");

    if (@import("builtin").os.tag == .windows or @import("builtin").os.tag == .wasi) return;

    const hash =
        "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";

    var child = try ChildProc.spawnHarness(testing.allocator, build_options.agent_child_harness_path, .pgid_report, "agent-child", hash);

    defer child.deinit();

    _ = try child.connect();

    const res = try child.runReq(.{
        .id = "job-pgid",

        .prompt = "report pgid",
    });

    const out = res.out orelse return error.TestUnexpectedResult;

    var it = std.mem.tokenizeScalar(u8, out.text, ' ');

    const pid_raw = it.next() orelse return error.TestUnexpectedResult;

    const pgid_raw = it.next() orelse return error.TestUnexpectedResult;

    const pid = try std.fmt.parseInt(i32, pid_raw["pid=".len..], 10);

    const pgid = try std.fmt.parseInt(i32, pgid_raw["pgid=".len..], 10);

    try testing.expectEqual(pid, pgid);

    try testing.expect(pgid != std.c.getpid());
}

test "property: valid ids and hashes validate" {
    const zc = @import("zcheck");

    try zc.check(struct {
        fn prop(args: struct {
            id: zc.String,

            a: u64,

            b: u64,

            c: u64,

            d: u64,
        }) bool {
            var hash: [hash_hex_len]u8 = undefined;

            propHash(&hash, args.a, args.b, args.c, args.d);

            validateId(propId(args.id.slice())) catch return false;

            validateHash(hash[0..]) catch return false;

            return true;
        }
    }.prop, .{
        .iterations = 500,

        .seed = 0xa93e_7101,
    });
}

test "property: mutated hello hash is rejected or mismatched" {
    const zc = @import("zcheck");

    try zc.check(struct {
        fn prop(args: struct {
            id: zc.String,

            a: u64,

            b: u64,

            c: u64,

            d: u64,

            flip: u8,

            invalid: bool,
        }) bool {
            const id = propId(args.id.slice());

            var want: [hash_hex_len]u8 = undefined;

            propHash(&want, args.a, args.b, args.c, args.d);

            var got = want;

            if (args.invalid) {
                mutateInvalidHash(&got, args.flip);
            } else {
                mutateValidHash(&got, args.flip);
            }

            var stub = Stub.init(id, want[0..]) catch return false;

            _ = stub.hello() catch return false;

            const frame = Frame.init(1, .{
                .hello = .{
                    .role = .child,

                    .agent_id = id,

                    .policy_hash = got[0..],
                },
            });

            if (args.invalid) {
                return validateFrame(frame) catch |err| err == error.InvalidPolicyHash;
            }

            validateFrame(frame) catch return false;

            return stub.recv(frame) catch |err| err == error.PolicyMismatch;
        }
    }.prop, .{
        .iterations = 500,

        .seed = 0xa93e_7102,
    });
}

test "property: mutated run frames reject empty id or prompt" {
    const zc = @import("zcheck");

    try zc.check(struct {
        fn prop(args: struct {
            id: zc.String,

            prompt: zc.String,

            clear_id: bool,
        }) bool {
            const good_id = propId(args.id.slice());

            const good_prompt = propId(args.prompt.slice());

            validateFrame(Frame.init(1, .{
                .run = .{
                    .id = good_id,

                    .prompt = good_prompt,
                },
            })) catch return false;

            const bad = if (args.clear_id)
                Frame.init(1, .{
                    .run = .{
                        .id = "",

                        .prompt = good_prompt,
                    },
                })
            else
                Frame.init(1, .{
                    .run = .{
                        .id = good_id,

                        .prompt = "",
                    },
                });

            return validateFrame(bad) catch |err|
                err == if (args.clear_id) error.InvalidId else error.EmptyPrompt;
        }
    }.prop, .{
        .iterations = 500,

        .seed = 0xa93e_7103,
    });
}

test "property: decodeSlice survives crap-and-mutate hello frames" {
    const zc = @import("zcheck");

    const pbt = @import("prop_test.zig");

    try zc.check(struct {
        fn prop(args: struct {
            id: zc.String,

            a: u64,

            b: u64,

            c: u64,

            d: u64,

            seed: u64,

            slack: u8,
        }) bool {
            var arena = std.heap.ArenaAllocator.init(testing.allocator);

            defer arena.deinit();

            const alloc = arena.allocator();

            var hash: [hash_hex_len]u8 = undefined;

            propHash(&hash, args.a, args.b, args.c, args.d);

            const raw = encodeLineAlloc(alloc, Frame.init(1, .{
                .hello = .{
                    .role = .child,

                    .agent_id = propId(args.id.slice()),

                    .policy_hash = hash[0..],
                },
            })) catch return false;

            const lim = raw.len + @as(usize, args.slack % 8);

            const bad = pbt.Mut.crapOrMutateAlloc(alloc, raw, args.seed, lim) catch return false;

            _ = decodeSlice(alloc, bad) catch |err| return err != error.OutOfMemory;

            return true;
        }
    }.prop, .{
        .iterations = 500,

        .seed = 0xa93e_7104,
    });
}

test "tool stdout does not corrupt RPC channel" {
    const build_options = @import("build_options");

    const hash =
        "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";

    var child = try ChildProc.spawnHarness(testing.allocator, build_options.agent_child_harness_path, .stdout_noise, "agent-child", hash);

    defer child.deinit();

    _ = try child.connect();

    const res = try child.runReq(.{
        .id = "job-noise",

        .prompt = "make noise",
    });

    // RPC frames arrive intact despite stdout noise.

    const out = res.out orelse return error.TestUnexpectedResult;

    try testing.expectEqualStrings("rpc:make noise", out.text);

    try testing.expect(res.done != null);

    // Stdout contains the tool output noise, not RPC data.

    const spool = try child.spoolStdout();

    try testing.expect(spool.len > 0);

    try testing.expect(std.mem.indexOf(u8, spool, "TOOL_OUTPUT_NOISE") != null);
}

test "spoolToFile writes artifact and returns tail" {
    const build_options = @import("build_options");

    const hash =
        "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";

    var child = try ChildProc.spawnHarness(testing.allocator, build_options.agent_child_harness_path, .stdout_noise, "agent-child", hash);

    defer child.deinit();

    _ = try child.connect();

    _ = try child.runReq(.{ .id = "job-spool", .prompt = "noise" });

    // The cleanup scan walks the directory, so it must be opened for

    // iteration (the option is what std.Io.Dir.iterate needs on windows).

    var tmp = std.testing.tmpDir(.{ .iterate = true });

    defer tmp.cleanup();

    const sr = try child.spoolToFile(tmp.dir, 32);

    try testing.expect(sr.total > 0);

    try testing.expect(sr.tail.len <= 32);

    try testing.expect(sr.artifact.len > 0);

    // Artifact file contains full output.

    const on_disk = try tmp.dir.readFileAlloc(iog.get(), sr.artifact, testing.allocator, .limited(64 * 1024));

    defer testing.allocator.free(on_disk);

    try testing.expectEqual(sr.total, on_disk.len);

    try testing.expect(std.mem.indexOf(u8, on_disk, "TOOL_OUTPUT_NOISE") != null);

    // Cleanup removes the artifact.

    fs_secure.cleanupAgentArtifacts(tmp.dir);

    try testing.expectError(error.FileNotFound, tmp.dir.statFile(iog.get(), sr.artifact, .{}));
}

test "recvDeadline propagates a failed event-loop wait instead of reading on" {
    const build_options = @import("build_options");

    const hash = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";

    var child = try ChildProc.spawnHarness(testing.allocator, build_options.agent_child_harness_path, .echo, "agent-child", hash);
    defer child.deinit();

    // The child's ready frame is already on its way, so before the fix the
    // ignored wait error let the read succeed and connect() returned a Hello.
    test_wait_fault = error.Unexpected;
    defer test_wait_fault = null;
    try testing.expectError(error.Unexpected, child.connect());
}

test "oversized RPC frame is rejected" {
    const build_options = @import("build_options");

    const hash =
        "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";

    var child = try ChildProc.spawnHarness(testing.allocator, build_options.agent_child_harness_path, .oversize, "agent-child", hash);

    defer child.deinit();

    _ = try child.connect();

    // The child sends a frame larger than max_frame_len. Parent must reject.

    const err = child.runReq(.{
        .id = "job-big",

        .prompt = "overflow",
    });

    try testing.expectError(error.FrameTooLarge, err);
}

test "progress stream fires callback on child output" {
    const OhSnap = @import("ohsnap");

    const oh = OhSnap{};

    const hash =
        "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";

    var stub = try Stub.init("parent", hash);

    _ = try stub.hello();

    _ = try stub.recv(Frame.init(1, .{
        .hello = .{ .role = .child, .agent_id = "child", .policy_hash = hash },
    }));

    _ = try stub.run(.{ .id = "j1", .prompt = "go" });

    const Collector = struct {
        cb: ProgressCb = .{ .vt = &Bind.vt },

        events: [8]ProgressTag = undefined,

        n: u8 = 0,

        fn push(self: *@This(), ev: ProgressEvent) void {
            if (self.n < 8) {
                self.events[self.n] = std.meta.activeTag(ev);

                self.n += 1;
            }
        }

        const Bind = ProgressCb.Bind(@This(), push);
    };

    var col = Collector{};

    var ps = ProgressStream.init(&stub, "child", &col.cb);

    const ev_out = try stub.recv(Frame.init(2, .{
        .out = .{ .id = "j1", .kind = .text, .text = "hello" },
    }));

    _ = ps.feed(ev_out);

    try testing.expect(!ps.isDone());

    const ev_done = try stub.recv(Frame.init(3, .{
        .done = .{ .id = "j1", .stop = .done },
    }));

    _ = ps.feed(ev_done);

    try testing.expect(ps.isDone());

    try testing.expectEqual(@as(u8, 2), col.n);

    const Snap = struct { e0: ProgressTag, e1: ProgressTag };

    try oh.snap(@src(),
        \\core.agent.test.progress stream fires callback on child output.Snap
        \\  .e0: core.agent.ProgressTag
        \\    .out
        \\  .e1: core.agent.ProgressTag
        \\    .done
    ).expectEqual(Snap{ .e0 = col.events[0], .e1 = col.events[1] });
}

test "multi tracker aggregates parallel agent status" {
    const OhSnap = @import("ohsnap");

    const oh = OhSnap{};

    var mt = MultiTracker{};

    const idx0 = try mt.add("scout", 100);

    const idx1 = try mt.add("critic", 100);

    try testing.expect(!mt.allDone());

    try testing.expectEqual(@as(u8, 2), mt.countByStatus(.running));

    mt.update(idx0, .{ .out = .{ .agent_id = "scout", .text = "line1\nline2\n" } }, 110);

    mt.update(idx0, .{ .done = .{ .agent_id = "scout", .status = .done } }, 120);

    try testing.expect(!mt.allDone());

    try testing.expectEqual(@as(u8, 1), mt.countByStatus(.done));

    mt.update(idx1, .{ .err = .{ .agent_id = "critic", .code = "fail", .message = "boom" } }, 130);

    try testing.expect(mt.allDone());

    const e0 = mt.get(idx0).?;

    const e1 = mt.get(idx1).?;

    const Snap = struct {
        s0: AgentStatus,

        bytes0: usize,

        last0: ?[]const u8,

        s1: AgentStatus,
    };

    try oh.snap(@src(),
        \\core.agent.test.multi tracker aggregates parallel agent status.Snap
        \\  .s0: core.agent.AgentStatus
        \\    .done
        \\  .bytes0: usize = 12
        \\  .last0: ?[]const u8
        \\    "line2"
        \\  .s1: core.agent.AgentStatus
        \\    .err
    ).expectEqual(Snap{
        .s0 = e0.status,

        .bytes0 = e0.out_bytes,

        .last0 = e0.last_line,

        .s1 = e1.status,
    });
}

test "multi tracker overflow at max agents" {
    var mt = MultiTracker{};

    var i: u8 = 0;

    while (i < MultiTracker.max_agents) : (i += 1) {
        _ = try mt.add("a", 0);
    }

    try testing.expectError(error.Overflow, mt.add("overflow", 0));
}

test "lastLine extracts final line" {
    try testing.expectEqualStrings("c", lastLine("a\nb\nc\n").?);

    try testing.expectEqualStrings("only", lastLine("only").?);

    try testing.expect(lastLine("") == null);

    try testing.expect(lastLine("\n") == null);

    try testing.expectEqualStrings("b", lastLine("a\nb").?);
}

test "BgPool lifecycle: init, inject agents, poll to done" {
    const alloc = testing.allocator;

    var pool = BgPool.init(alloc);

    defer pool.deinit();

    // Empty pool is not "all done" (len == 0).

    try testing.expect(!pool.allDone());

    // Create two BgAgents with wake pipes, inject into pool manually.

    var agents: [2]*BgAgent = undefined;

    for (&agents) |*slot| {
        const bg = try alloc.create(BgAgent);

        bg.* = try BgAgent.init(alloc, "test-agent", &@as([64]u8, @splat('0')));

        const idx = try pool.tracker.add("test-agent", 0);

        pool.agents[idx] = bg;

        pool.len += 1;

        slot.* = bg;
    }

    // Both agents are running — pollAll should return false.

    try testing.expect(!pool.pollAll());

    try testing.expect(!pool.allDone());

    // Transition first agent to done.

    agents[0].status.store(@backingInt(AgentStatus.done), .release);

    try testing.expect(!pool.pollAll());

    // Transition second agent to err.

    agents[1].status.store(@backingInt(AgentStatus.err), .release);

    try testing.expect(pool.pollAll());

    try testing.expect(pool.allDone());

    // Verify per-agent status via get.

    try testing.expectEqual(AgentStatus.done, pool.get(0).?.getStatus());

    try testing.expectEqual(AgentStatus.err, pool.get(1).?.getStatus());

    try testing.expect(pool.get(2) == null);
}

test "windows: the child answers through the inherited RPC pipe" {

    // The child is the real pz binary in agent-child mode. On windows the

    // RPC channel is a Win32 pipe: the child end is inheritable and its

    // handle value travels in the child argv, so the frame the child writes

    // comes back through the same pipe.

    if (!is_windows) return error.SkipZigTest;

    const build_options = @import("build_options");

    const hash =
        "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";

    var child = try ChildProc.spawnHarness(testing.allocator, build_options.agent_child_harness_path, .echo, "agent-child", hash);

    defer child.deinit();

    const ready = try child.connect();

    try testing.expectEqualStrings("agent-child", ready.agent_id);

    try testing.expectEqualStrings(hash, ready.policy_hash);

    // The request travels to the child over the stdin pipe and the answer

    // comes back over the inherited RPC handle.

    // Cross several 4 KiB pipe buffers and verify every byte, including
    // the boundary between a short write and the next attempt.
    var prompt: [12345]u8 = undefined;
    for (&prompt, 0..) |*b, i| b.* = 'a' + @as(u8, @intCast(i % 26));
    const res = try child.runReqTimeout(.{ .id = "job-handle", .prompt = &prompt }, 10_000);
    const text = (res.out orelse return error.MissingAnswer).text;
    try testing.expect(std.mem.startsWith(u8, text, "echo:"));
    try testing.expectEqualStrings(&prompt, text["echo:".len..]);

    try testing.expect(res.done != null);
}

test "windows: the RPC pipe gives the child an inheritable handle and the parent reads the frame" {
    if (!is_windows) return error.SkipZigTest;

    if (is_windows) {
        const build_options = @import("build_options");

        const hash =
            "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";

        // The pipe pair is built the way the spawn path builds it.

        var pipe = try agent_win.Pipe.create();

        defer pipe.close();

        // Only the child end may be inherited; the parent end must not leak

        // into the child.

        try testing.expect(agent_win.isInheritable(pipe.write.?));

        try testing.expect(!agent_win.isInheritable(pipe.read.?));

        const handle_str = try std.fmt.allocPrint(testing.allocator, "{d}", .{@intFromPtr(pipe.write.?)});

        defer testing.allocator.free(handle_str);

        const argv = [_][]const u8{
            build_options.agent_child_harness_path,

            "hello",

            "agent-child",

            hash,

            handle_str,
        };

        const inherit = [_]std.Io.File{.{ .handle = pipe.write.?, .flags = .{ .nonblocking = false } }};

        var proc = try std.process.spawn(iog.get(), .{
            .argv = &argv,

            .stdin = .pipe,

            .stdout = .pipe,

            .stderr = .ignore,

            .inherit_files = &inherit,
        });

        defer {
            if (proc.stdin) |f| f.close(iog.get());

            if (proc.stdout) |f| f.close(iog.get());

            proc.stdin = null;

            proc.stdout = null;

            if (proc.id != null) proc.kill(iog.get());
        }

        // The parent must not hold the child end open.

        pipe.closeWrite();

        // The frame the child wrote through the inherited handle.

        var buf: [4096]u8 = undefined;

        const rpc_file = std.Io.File{ .handle = pipe.read.?, .flags = .{ .nonblocking = false } };

        var reader = rpc_file.readerStreaming(iog.get(), &buf);

        const raw = (reader.interface.takeDelimiter('\n') catch |err| return err) orelse return error.TestUnexpectedResult;

        const parsed = try decodeSlice(testing.allocator, raw);

        defer parsed.deinit();

        switch (parsed.value.msg) {
            .hello => |hello| {
                try testing.expectEqualStrings("agent-child", hello.agent_id);

                try testing.expectEqualStrings(hash, hello.policy_hash);
            },

            else => return error.TestUnexpectedResult,
        }
    }
}

test "windows: a failed job assignment fails the spawn and leaves no child behind" {

    // Fail closed: a setup failure after the child started must be an error,

    // and the child must be torn down instead of left running.

    if (!is_windows) return error.SkipZigTest;

    const build_options = @import("build_options");

    const hash =
        "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";

    agent_win.test_fail_job_assign = true;

    agent_win.test_torn_down_pid = null;

    defer agent_win.test_fail_job_assign = false;

    const err = ChildProc.spawnHarness(testing.allocator, build_options.agent_child_harness_path, .echo, "agent-child", hash);

    try testing.expectError(error.AgentJobAssignFailed, err);

    const pid = agent_win.test_torn_down_pid orelse return error.TestUnexpectedResult;

    try testing.expect(!agent_win.processAlive(pid));
}

test "windows: a failed pipe creation fails the spawn before any child starts" {
    if (!is_windows) return error.SkipZigTest;

    const build_options = @import("build_options");

    const hash =
        "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";

    agent_win.test_fail_pipe_create = true;

    agent_win.test_torn_down_pid = null;

    defer agent_win.test_fail_pipe_create = false;

    const err = ChildProc.spawnHarness(testing.allocator, build_options.agent_child_harness_path, .echo, "agent-child", hash);

    try testing.expectError(error.AgentRpcPipeFailed, err);

    // Nothing was started, so there is no child to tear down.

    try testing.expect(agent_win.test_torn_down_pid == null);
}

test "P20 RPC usage: an actual usage frame is accepted before the terminal frame" {
    const raw =
        \\{"protocol_version":1,"seq":2,"msg":{"usage":{"id":"usage-job","usage":{"input":7,"output":3,"cache_read":2,"cache_write":1,"cost_micro_usd":1500}}}}
    ;
    var parsed = try decodeSlice(testing.allocator, raw);
    defer parsed.deinit();
    try testing.expectEqualStrings("usage", @tagName(parsed.value.msg));
    const again = try encodeAlloc(testing.allocator, parsed.value);
    defer testing.allocator.free(again);
    try testing.expectEqualStrings(raw, again);
}

test "P20 RPC usage: a report keeps the request live and reaches its progress callback" {
    const hash = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";
    var stub = try Stub.init("parent", hash);
    _ = try stub.hello();
    _ = try stub.recv(Frame.init(1, .{ .hello = .{ .role = .child, .agent_id = "child", .policy_hash = hash } }));
    _ = try stub.run(.{ .id = "usage-job", .prompt = "go" });
    try testing.expectError(error.UnexpectedId, stub.recv(Frame.init(2, .{ .usage = .{ .id = "other-job", .usage = .{ .input = 999 } } })));
    const Collector = struct {
        cb: ProgressCb = .{ .vt = &Bind.vt },
        total: Usage = .{},
        reports: usize = 0,
        const Bind = ProgressCb.Bind(@This(), push);
        fn push(self: *@This(), ev: ProgressEvent) void {
            switch (ev) {
                .usage => |u| {
                    self.total.add(u);
                    self.reports += 1;
                },
                else => {},
            }
        }
    };
    var collector = Collector{};
    var progress = ProgressStream.init(&stub, "child", &collector.cb);
    const ev = try stub.recv(Frame.init(3, .{ .usage = .{ .id = "usage-job", .usage = .{ .input = 7, .output = 3, .cost_micro_usd = 1500 } } }));
    try testing.expectEqual(AgentStatus.running, progress.feed(ev));
    try testing.expectEqual(Stub.State.running, stub.state);
    try testing.expectEqual(@as(usize, 1), collector.reports);
    try testing.expectEqual(@as(u64, 7), collector.total.input);
    try testing.expectEqual(@as(u64, 3), collector.total.output);
    try testing.expectEqual(@as(u64, 1500), collector.total.cost_micro_usd);
    const done = try stub.recv(Frame.init(4, .{ .done = .{ .id = "usage-job" } }));
    try testing.expectEqual(AgentStatus.done, progress.feed(done));
    try testing.expectError(error.InvalidState, stub.recv(Frame.init(5, .{ .usage = .{ .id = "usage-job", .usage = .{} } })));
}

test "P20 RPC usage: child reports accumulate without consuming output or completion" {
    const build_options = @import("build_options");
    if (build_options.agent_child_harness_path.len == 0) return error.SkipZigTest;
    const hash = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";
    var child = try ChildProc.spawnHarness(testing.allocator, build_options.agent_child_harness_path, .usage, "usage-child", hash);
    defer child.deinit();
    _ = try child.connect();
    const result = try child.runReq(.{ .id = "usage-live", .prompt = "work" });
    try testing.expectEqualStrings("echo:work", result.out.?.text);
    try testing.expectEqual(Stop.done, result.done.?.stop);
    try testing.expectEqual(@as(u64, 12), result.usage.input);
    try testing.expectEqual(@as(u64, 5), result.usage.output);
    try testing.expectEqual(@as(u64, 3), result.usage.cache_read);
    try testing.expectEqual(@as(u64, 1), result.usage.cache_write);
    try testing.expectEqual(@as(u64, 2000), result.usage.cost_micro_usd);
}

const FleetRpcProbe = struct {
    control: RunControl = .{ .vt = &RunControl.Bind(@This(), isCanceled, takeSteer).vt },
    cb: ProgressCb = .{ .vt = &ProgressCb.Bind(@This(), push).vt },
    canceled: bool = false,
    steered: bool = false,
    reports: usize = 0,
    outputs: usize = 0,
    finishes: usize = 0,
    previews: usize = 0,
    keep: ?std.mem.Allocator = null,
    source: ?*ChildProc = null,
    stop_after_checks: ?usize = null,

    fn isCanceled(self: *@This()) bool {
        if (self.stop_after_checks) |*left| {
            if (left.* == 0) return true;
            left.* -= 1;
        }
        return self.canceled;
    }

    fn takeSteer(self: *@This()) ?[]const u8 {
        if (self.reports != 1 or self.steered) return null;
        self.steered = true;
        return "redirect";
    }

    fn push(self: *@This(), ev: ProgressEvent) void {
        switch (ev) {
            .usage => {
                self.reports += 1;
                if (self.reports == 2) self.canceled = true;
            },
            .out => self.outputs += 1,
            .done, .err => self.finishes += 1,
        }
    }

    const draft: Msg = .{ .out = .{ .id = "live", .kind = .preview, .text = "draft " ++ @as([114]u8, @splat('x')) } };

    fn preview(cb: *ProgressCb, text: []const u8) anyerror!void {
        const self: *@This() = @fieldParentPtr("cb", cb);
        try testing.expectEqualStrings(draft.out.text, text);
        // A live callback may allocate in the same session between decode
        // and deinit. That prevents an arena from reclaiming the last frame.
        if (self.keep) |a| (try a.create(u8)).* = text[0];
        self.previews += 1;
        const child = self.source orelse return;
        // Supply one frame at a time so the input buffer stays bounded too.
        const seq = child.stub.recv_seq + 1;
        if (self.previews < 1_000) return FleetRpcPipe.queue(child, seq, draft);
        try FleetRpcPipe.queue(child, seq, .{ .usage = .{ .id = "live", .usage = .{ .output = 17 } } });
        try FleetRpcPipe.queue(child, seq + 1, .{ .out = .{ .id = "live", .text = "final answer" } });
        try FleetRpcPipe.queue(child, seq + 2, .{ .done = .{ .id = "live" } });
    }

    fn stopPreview(cb: *ProgressCb, text: []const u8) anyerror!void {
        try preview(cb, text);
        const self: *@This() = @fieldParentPtr("cb", cb);
        self.canceled = true;
    }

    fn rejectPreview(cb: *ProgressCb, text: []const u8) anyerror!void {
        try preview(cb, text);
        return error.PreviewRejected;
    }
};

test "PZZ fleet RPC stops before hello and request without dispatching either" {
    const path = @import("build_options").agent_child_harness_path;
    if (path.len == 0) return error.SkipZigTest;
    const hash = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";
    var child = try ChildProc.spawnHarness(testing.allocator, path, .echo, "early", hash);
    defer child.deinit();
    var probe = FleetRpcProbe{ .canceled = true };
    const deadline = iog.unixMilli() + 5_000;
    try testing.expectError(error.Canceled, child.connectControlled(deadline, &probe.control));
    probe.canceled = false;
    try testing.expectError(error.Timeout, child.connectControlled(iog.unixMilli(), &probe.control));
    try testing.expectEqual(Stub.State.init, child.stub.state);
    _ = try child.connectControlled(deadline, &probe.control);

    var ps = ProgressStream.init(&child.stub, "early", &probe.cb);
    const req: Request = .{ .id = "skip", .prompt = "do not send" };
    probe.canceled = true;
    const stopped = try child.runReqControlled(req, 5_000, &ps, &probe.control);
    try testing.expectEqual(Stop.canceled, stopped.done.?.stop);
    try testing.expectEqualStrings(req.id, stopped.done.?.id);
    probe.canceled = false;
    try testing.expectError(error.Timeout, child.runReqControlledUntil(req, iog.unixMilli(), &ps, &probe.control));
    try testing.expectEqual(Stub.State.idle, child.stub.state);
    const result = try child.runReqControlledUntil(.{ .id = "sent", .prompt = "only this" }, deadline, &ps, &probe.control);
    try testing.expectEqualStrings("echo:only this", result.out.?.text);
}

test "PZZ fleet RPC steers then cancels between consecutive progress frames" {
    const path = @import("build_options").agent_child_harness_path;
    if (path.len == 0) return error.SkipZigTest;
    const hash = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";
    var child = try ChildProc.spawnHarness(testing.allocator, path, .usage, "busy", hash);
    defer child.deinit();
    var probe = FleetRpcProbe{};
    const deadline = iog.unixMilli() + 5_000;
    _ = try child.connectControlled(deadline, &probe.control);
    var ps = ProgressStream.init(&child.stub, "busy", &probe.cb);
    const res = try child.runReqControlledUntil(.{ .id = "busy", .prompt = "work" }, deadline, &ps, &probe.control);
    try testing.expectEqual(Stop.canceled, res.done.?.stop);
    try testing.expectEqual(@as(u64, 12), res.usage.input);
    try testing.expect(res.out == null);
    // The harness sends both reports, output and completion back-to-back.
    // Its reply to the steer proves that the parent wrote the frame.
    const out = try child.recvDeadline(deadline);
    try testing.expectEqualStrings("echo:work", out.msg.out.text);
    const done = try child.recvDeadline(deadline);
    try testing.expectEqual(Stop.done, done.msg.done.stop);
    const steer = try child.recvDeadline(deadline);
    try testing.expectEqualStrings("steer:redirect", steer.msg.out.text);
}

// Loop the parent's writes back to its RPC reader for wire-level checks.
const FleetRpcPipe = struct {
    fn init(child: *ChildProc) !void {
        const hash = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";
        child.stub = try Stub.init("wire", hash);
        _ = try child.stub.hello();
        _ = try child.stub.recv(Frame.init(1, .{ .hello = .{ .role = .child, .agent_id = "wire", .policy_hash = hash } }));
        const pipe: [2]std.posix.fd_t = if (is_windows) blk: {
            const pair = try agent_win.Pipe.create();
            break :blk .{ pair.read.?, pair.write.? };
        } else try wake_pair.make();
        child.rpc_file = .{ .handle = pipe[0], .flags = .{ .nonblocking = !is_windows } };
        child.stdin_file = .{ .handle = pipe[1], .flags = .{ .nonblocking = !is_windows } };
        child.send_failed = false;
        errdefer child.rpc_file.close(iog.get());
        errdefer child.stdin_file.close(iog.get());
        if (is_windows) try ChildProc.nonblockingWindowsInput(child.stdin_file.handle);
        child.alloc = testing.allocator;
        child.el = try EventLoop.init();
        errdefer child.el.deinit();
        try child.el.register(pipe[0], .read);
        child.arena = std.heap.ArenaAllocator.init(child.alloc);
        child.rpc_pending = .empty;
    }

    fn queue(child: *ChildProc, seq: u32, msg: Msg) !void {
        const raw = try encodeLineAlloc(testing.allocator, Frame.init(seq, msg));
        defer testing.allocator.free(raw);
        try child.rpc_pending.appendSlice(child.arena.allocator(), raw);
    }

    fn deinit(child: *ChildProc) void {
        child.el.deinit();
        child.arena.deinit();
        child.rpc_file.close(iog.get());
        child.stdin_file.close(iog.get());
    }
};

test "PZZ fleet RPC an internal wake cannot expire the read deadline" {
    var child: ChildProc = undefined;
    try FleetRpcPipe.init(&child);
    defer FleetRpcPipe.deinit(&child);

    // An internal wake can follow data already consumed from the bridge.
    // The wake has no RPC bytes and the peer is still connected.
    const deadline = iog.unixMilli() + 80;
    child.el.wake();
    try testing.expectError(error.Timeout, child.recvDeadline(deadline));
    try testing.expect(iog.unixMilli() >= deadline);

    const raw = try encodeLineAlloc(testing.allocator, Frame.init(2, .{ .done = .{ .id = "awake" } }));
    defer testing.allocator.free(raw);
    try child.stdin_file.writeStreamingAll(iog.get(), raw);
    const frame = try child.recvDeadline(iog.unixMilli() + 1_000);
    try testing.expectEqualStrings("awake", frame.msg.done.id);
}

test "PZZ fleet RPC retains a partial frame across a control poll" {
    var child: ChildProc = undefined;
    try FleetRpcPipe.init(&child);
    defer FleetRpcPipe.deinit(&child);
    const raw = try encodeLineAlloc(testing.allocator, Frame.init(2, .{ .done = .{ .id = "fragment" } }));
    defer testing.allocator.free(raw);
    try child.stdin_file.writeStreamingAll(iog.get(), raw[0..10]);
    try testing.expectError(error.Timeout, child.recvDeadline(iog.unixMilli() + ChildProc.control_poll_ms));
    try child.stdin_file.writeStreamingAll(iog.get(), raw[10..]);
    const frame = try child.recvDeadline(iog.unixMilli() + 1_000);
    try testing.expectEqualStrings("fragment", frame.msg.done.id);
}

test "PZZ fleet RPC sends the remaining budget only for a shared deadline" {
    var child: ChildProc = undefined;
    try FleetRpcPipe.init(&child);
    defer FleetRpcPipe.deinit(&child);
    var probe = FleetRpcProbe{};
    var ps = ProgressStream.init(&child.stub, "wire", &probe.cb);
    const req: Request = .{ .id = "limits", .prompt = "work", .deadline_ms = 30_000 };
    const deadline = iog.unixMilli() + 5_000;
    for ([_]bool{ true, false }, 2..) |shared, seq| {
        // Queue the child's terminal frame first, leaving the parent's
        // outgoing request in the pipe for inspection.
        try FleetRpcPipe.queue(&child, @intCast(seq), .{ .done = .{ .id = req.id } });
        if (shared) {
            _ = try child.runReqControlledUntil(req, deadline, &ps, &probe.control);
        } else {
            _ = try child.runReqControlled(req, 5_000, &ps, &probe.control);
        }
        const wire = try child.recvDeadline(deadline);
        const ms = wire.msg.run.deadline_ms.?;
        if (shared) {
            try testing.expect(ms > 0 and ms <= 5_000);
        } else {
            try testing.expectEqual(req.deadline_ms.?, ms);
        }
    }
}

test "PZZ activity reaches its own callback and never the result" {
    const Probe = struct {
        cb: ProgressCb = .{ .vt = &ProgressCb.Bind(@This(), push).vt },
        tools: u32 = 0,
        outputs: usize = 0,

        fn push(self: *@This(), ev: ProgressEvent) void {
            if (ev == .out) self.outputs += 1;
        }
        fn activity(cb: *ProgressCb, now: Activity) anyerror!void {
            const self: *@This() = @fieldParentPtr("cb", cb);
            try testing.expectEqualStrings("read", now.tool);
            try testing.expectEqualStrings("src/a.zig", now.detail);
            self.tools = now.tools;
        }
    };
    const said = "{\"tool\":\"read\",\"detail\":\"src/a.zig\",\"tools\":3,\"tokens\":9,\"later\":true}";
    for ([_]bool{ true, false }) |listening| {
        var child: ChildProc = undefined;
        try FleetRpcPipe.init(&child);
        defer FleetRpcPipe.deinit(&child);
        var probe = Probe{};
        var ps = ProgressStream.init(&child.stub, "wire", &probe.cb);
        if (listening) ps.activity_fn = Probe.activity;
        const req: Request = .{ .id = "busy", .prompt = "work", .activity = true };
        try FleetRpcPipe.queue(&child, 2, .{ .out = .{ .id = "busy", .kind = .activity, .text = said } });
        try FleetRpcPipe.queue(&child, 3, .{ .out = .{ .id = "busy", .text = "answer" } });
        try FleetRpcPipe.queue(&child, 4, .{ .done = .{ .id = "busy" } });
        const res = try child.runReqControlledUntil(req, iog.unixMilli() + 5_000, &ps, null);
        try testing.expectEqualStrings("answer", res.out.?.text);
        try testing.expectEqual(@as(usize, 1), probe.outputs);
        try testing.expectEqual(@as(u32, if (listening) 3 else 0), probe.tools);
        // The parent's own request asked for it.
        const wire = try child.recvDeadline(iog.unixMilli() + 5_000);
        try testing.expect(wire.msg.run.activity);
    }
}

test "PZZ fleet RPC keeps a thousand previews out of results, usage and retained memory" {
    var child: ChildProc = undefined;
    try FleetRpcPipe.init(&child);
    defer FleetRpcPipe.deinit(&child);
    var probe = FleetRpcProbe{ .source = &child };
    var ps = ProgressStream.init(&child.stub, "wire", &probe.cb);
    ps.preview_fn = FleetRpcProbe.preview;
    try FleetRpcPipe.queue(&child, 2, FleetRpcProbe.draft);
    const result = try child.runReqControlled(.{ .id = "live", .prompt = "work" }, 10_000, &ps, null);
    try testing.expectEqual(AgentStatus.done, ps.feed(.{ .out = FleetRpcProbe.draft.out }));
    try testing.expectEqual(@as(usize, 1_000), probe.previews);
    try testing.expectEqual(@as(usize, 1), probe.outputs);
    try testing.expectEqual(@as(usize, 1), probe.reports);
    try testing.expectEqual(@as(usize, 1), probe.finishes);
    try testing.expectEqual(@as(u64, 17), result.usage.output);
    try testing.expectEqualStrings("final answer", result.out.?.text);
    try testing.expectEqualStrings("live", result.done.?.id);
    try testing.expectEqual(AgentStatus.done, ps.status);
    try testing.expect(child.arena.queryCapacity() < 16 * 1024);
}

test "PZZ fleet RPC reuses frame storage when preview callbacks allocate in the session" {
    var session = std.heap.ArenaAllocator.init(testing.allocator);
    defer session.deinit();
    var child: ChildProc = undefined;
    try FleetRpcPipe.init(&child);
    defer FleetRpcPipe.deinit(&child);
    child.alloc = session.allocator();
    var probe = FleetRpcProbe{ .source = &child, .keep = child.alloc };
    var ps = ProgressStream.init(&child.stub, "wire", &probe.cb);
    ps.preview_fn = FleetRpcProbe.preview;
    try FleetRpcPipe.queue(&child, 2, FleetRpcProbe.draft);
    const result = try child.runReqControlled(.{ .id = "live", .prompt = "work" }, 10_000, &ps, null);
    try testing.expectEqual(@as(usize, 1_000), probe.previews);
    try testing.expectEqualStrings("final answer", result.out.?.text);
    try testing.expect(session.queryCapacity() < 64 * 1024);
}

test "PZZ fleet RPC cancellation after a preview never returns the draft" {
    var child: ChildProc = undefined;
    try FleetRpcPipe.init(&child);
    defer FleetRpcPipe.deinit(&child);
    var probe = FleetRpcProbe{};
    var ps = ProgressStream.init(&child.stub, "wire", &probe.cb);
    ps.preview_fn = FleetRpcProbe.stopPreview;
    try FleetRpcPipe.queue(&child, 2, FleetRpcProbe.draft);
    try FleetRpcPipe.queue(&child, 3, .{ .done = .{ .id = "live" } });
    const result = try child.runReqControlled(.{ .id = "live", .prompt = "work" }, 5_000, &ps, &probe.control);
    try testing.expectEqual(Stop.canceled, result.done.?.stop);
    try testing.expect(result.out == null);
    try testing.expectEqual(@as(usize, 1), probe.previews);
    try testing.expectEqual(@as(usize, 0), probe.outputs);
    try testing.expectEqual(@as(usize, 0), probe.finishes);
}

test "PZZ fleet RPC legacy and detached runs discard previews even without a final answer" {
    for (0..3) |mode| {
        var child: ChildProc = undefined;
        try FleetRpcPipe.init(&child);
        defer FleetRpcPipe.deinit(&child);
        var probe = FleetRpcProbe{};
        var ps = ProgressStream.init(&child.stub, "wire", &probe.cb);
        if (mode == 1) ps.preview_fn = FleetRpcProbe.preview;
        try FleetRpcPipe.queue(&child, 2, FleetRpcProbe.draft);
        try FleetRpcPipe.queue(&child, 3, .{ .done = .{ .id = "live" } });
        const req: Request = .{ .id = "live", .prompt = "work" };
        const result = switch (mode) {
            0 => try child.runReqTimeout(req, 5_000),
            1 => try child.runReqStreaming(req, 5_000, &ps),
            else => try child.runReqControlled(req, 5_000, &ps, null),
        };
        try testing.expectEqual(Stop.done, result.done.?.stop);
        try testing.expect(result.out == null);
        try testing.expectEqual(@as(usize, 0), probe.previews);
        try testing.expectEqual(@as(usize, 0), probe.outputs);
    }
}

test "PZZ fleet RPC validates preview ownership before propagating callback errors" {
    for ([_]bool{ false, true }) |wrong_id| {
        var child: ChildProc = undefined;
        try FleetRpcPipe.init(&child);
        defer FleetRpcPipe.deinit(&child);
        var probe = FleetRpcProbe{};
        var ps = ProgressStream.init(&child.stub, "wire", &probe.cb);
        ps.preview_fn = FleetRpcProbe.rejectPreview;
        var draft = FleetRpcProbe.draft;
        if (wrong_id) draft.out.id = "other";
        try FleetRpcPipe.queue(&child, 2, draft);
        const result = child.runReqControlled(.{ .id = "live", .prompt = "work" }, 5_000, &ps, null);
        try testing.expectError(if (wrong_id) error.UnexpectedId else error.PreviewRejected, result);
        try testing.expectEqual(@as(usize, @intFromBool(!wrong_id)), probe.previews);
        try testing.expectEqual(@as(usize, 0), probe.outputs);
    }
}

test "PZZ fleet RPC preserves the terminal error after discarding a preview" {
    var child: ChildProc = undefined;
    try FleetRpcPipe.init(&child);
    defer FleetRpcPipe.deinit(&child);
    try FleetRpcPipe.queue(&child, 2, FleetRpcProbe.draft);
    try FleetRpcPipe.queue(&child, 3, .{ .err = .{ .id = "live", .code = "stopped", .message = "interrupted" } });
    const result = try child.runReqTimeout(.{ .id = "live", .prompt = "work" }, 5_000);
    try testing.expect(result.out == null);
    try testing.expectEqualStrings("live", result.err.?.id.?);
    try testing.expectEqualStrings("stopped", result.err.?.code);
    try testing.expectEqualStrings("interrupted", result.err.?.message);
}

test "P20 RPC limits: actual request encodes every run control" {
    const OhSnap = @import("ohsnap");
    const oh = OhSnap{};
    const hash = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";
    var stub = try Stub.init("parent", hash);
    _ = try stub.hello();
    _ = try stub.recv(Frame.init(1, .{ .hello = .{ .role = .child, .agent_id = "child", .policy_hash = hash } }));
    const frame = try stub.run(.{
        .id = "limited",
        .prompt = "work",
        .tool_budget_hard = 3,
        .tool_budget_soft = 2,
        .tool_budget_block = .all,
        .deadline_ms = 3000,
        .checkpoint_ms = 500,
    });
    const wire = try encodeAlloc(testing.allocator, frame);
    defer testing.allocator.free(wire);
    var decoded = try decodeSlice(testing.allocator, wire);
    defer decoded.deinit();
    const run = decoded.value.msg.run;
    try testing.expectEqual(@as(?f64, 3), run.tool_budget_hard);
    try testing.expectEqual(@as(?f64, 2), run.tool_budget_soft);
    try testing.expectEqual(@as(?i64, 3000), run.deadline_ms);
    try testing.expectEqual(@as(?i64, 500), run.checkpoint_ms);
    try oh.snap(@src(),
        \\?core.subagent_budget.Block
        \\  .all: void = void
    ).expectEqual(run.tool_budget_block);
}

test "PZZ fleet RPC stops sending when a child handshakes and then ignores input" {
    const path = @import("build_options").agent_child_harness_path;
    if (path.len == 0) return error.SkipZigTest;
    const hash = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";
    const large = try testing.allocator.alloc(u8, 512 * 1024);
    defer testing.allocator.free(large);
    @memset(large, 'p');
    for ([_]bool{ false, true }) |cancel| {
        var child = try ChildProc.spawnHarness(testing.allocator, path, .ignore_input, "full", hash);
        defer child.deinit();
        _ = try child.connect();
        var probe: FleetRpcProbe = .{};
        var ps = ProgressStream.init(&child.stub, "full", &probe.cb);
        const req: Request = .{ .id = "blocked", .prompt = large };
        const start = iog.unixMilli();
        if (cancel) {
            probe.stop_after_checks = 4;
            const result = try child.runReqControlled(req, 10_000, &ps, &probe.control);
            try testing.expectEqual(Stop.canceled, result.done.?.stop);
            try testing.expect(child.send_failed);
            // The canceled line was only partly written. Retrying must fail
            // without appending a new JSON frame to that prefix.
            try testing.expectError(error.BrokenPipe, child.runReqTimeout(.{ .id = "retry", .prompt = "no" }, 500));
        } else {
            try testing.expectError(error.Timeout, child.runReqControlled(req, 500, &ps, &probe.control));
        }
        try testing.expect(iog.unixMilli() - start < 3000);
    }
}

test "PZZ fleet RPC steer sizing accounts for escapes, id and the largest sequence" {
    const id = "job-\"\\\n";
    const escaped = "draft\x01\n\\\"";
    const base = try encodeAlloc(testing.allocator, Frame.init(std.math.maxInt(u32), .{ .steer = .{ .id = id, .text = escaped } }));
    defer testing.allocator.free(base);
    const text = try testing.allocator.alloc(u8, escaped.len + max_frame_len - base.len + 1);
    defer testing.allocator.free(text);
    @memcpy(text[0..escaped.len], escaped);
    @memset(text[escaped.len..], 'x');
    try checkSteerSize(id, text[0 .. text.len - 1]);
    try testing.expectError(error.FrameTooLarge, checkSteerSize(id, text));
}

test "PZZ fleet RPC refuses oversized encoded requests before writing and accepts a large replacement" {
    const path = @import("build_options").agent_child_harness_path;
    if (path.len == 0) return error.SkipZigTest;
    const hash = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";
    var child = try ChildProc.spawnHarness(testing.allocator, path, .echo, "limits", hash);
    defer child.deinit();
    _ = try child.connect();
    const text = try testing.allocator.alloc(u8, max_frame_len / 2);
    defer testing.allocator.free(text);
    @memset(text, '"');
    const req: Request = .{ .id = "size", .prompt = text };
    try testing.expectError(error.FrameTooLarge, child.runReqTimeout(req, 5_000));
    try testing.expectEqual(Stub.State.idle, child.stub.state);
    @memset(text, 'x');
    const result = try child.runReqTimeout(req, 10_000);
    try testing.expectEqualStrings("echo:", result.out.?.text[0..5]);
    try testing.expectEqualStrings(text, result.out.?.text[5..]);
}

test "PZZ fleet RPC usage borrows the verified active request id" {
    var child: ChildProc = undefined;
    try FleetRpcPipe.init(&child);
    defer FleetRpcPipe.deinit(&child);
    const id = "active";
    _ = try child.stub.run(.{ .id = id, .prompt = "work" });
    try FleetRpcPipe.queue(&child, 2, .{ .usage = .{ .id = id, .usage = .{ .input = 5 } } });
    const ev = try child.recvEvent(iog.unixMilli() + 5_000, null, null);
    try testing.expect(ev.usage.id.ptr == child.stub.activeId().?.ptr);
    try testing.expectEqual(@as(u64, 5), ev.usage.usage.input);
    try FleetRpcPipe.queue(&child, 3, .{ .usage = .{ .id = "other", .usage = .{} } });
    try testing.expectError(error.UnexpectedId, child.recvEvent(iog.unixMilli() + 5_000, null, null));
}

fn checkRpcDescriptors(path: []const u8) !void {
    const hash = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";
    var child = try ChildProc.spawnHarness(testing.allocator, path, .fd_report_before_close, "parallel", hash);
    defer child.deinit();
    _ = try child.connect();
    const res = try child.runReqTimeout(.{ .id = "fds", .prompt = "list" }, 5_000);
    const out = res.out orelse return error.TestUnexpectedResult;
    var extra: usize = 0;
    var it = std.mem.tokenizeScalar(u8, out.text, ',');
    while (it.next()) |token| {
        if (try std.fmt.parseInt(i32, token, 10) > 2) extra += 1;
    }
    if (extra != 1) std.debug.print("Unexpected child descriptors: {s}\n", .{out.text});
    try testing.expectEqual(@as(usize, 1), extra);
}

test "PZZ fleet RPC the first POSIX spawn inherits only its own writer before cleanup" {
    if (is_windows) return error.SkipZigTest;
    const path = @import("build_options").agent_child_harness_path;
    if (path.len == 0) return error.SkipZigTest;
    try checkRpcDescriptors(path);
}

test "PZZ fleet RPC concurrent POSIX spawns inherit only their own RPC writer" {
    if (is_windows) return error.SkipZigTest;
    const path = @import("build_options").agent_child_harness_path;
    if (path.len == 0) return error.SkipZigTest;
    const Attempt = struct {
        ready: std.Io.Event = .unset,
        failure: ?anyerror = null,

        fn main(self: *@This(), start: *std.Io.Event) void {
            self.ready.set(iog.get());
            start.waitUncancelable(iog.get());
            checkRpcDescriptors(path) catch |err| {
                self.failure = err;
            };
        }
    };
    var attempts: [4]Attempt = @splat(.{});
    var start: std.Io.Event = .unset;
    var threads: [attempts.len]std.Thread = undefined;
    var started: usize = 0;
    {
        defer {
            start.set(iog.get());
            for (threads[0..started]) |thread| thread.join();
        }
        for (&attempts) |*attempt| {
            threads[started] = try std.Thread.spawn(.{}, Attempt.main, .{ attempt, &start });
            started += 1;
        }
        for (&attempts) |*attempt| attempt.ready.waitUncancelable(iog.get());
    }
    for (&attempts) |*attempt| if (attempt.failure) |err| return err;
}
