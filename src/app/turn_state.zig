//! The turn state a machine protocol run owns: the caches the turn reads its
//! approvals from, the turn context, the stdin reader that feeds it, the shell
//! task that can hold a command between turns and the worker that runs one
//! turn.
//!
//! `--mode rpc` and a future ACP agent mode both drive turns from a pipe
//! instead of from a terminal, so both need these pieces built in the same
//! order and released in the reverse of that order. Each mode keeps its own
//! output sink, event writer, pending queue, background manager and protocol
//! loop; everything between the reader and the worker lives here so the two
//! cannot drift apart.
//!
//! This file only moves those pieces out of `runRpc` (`src/app/runtime.zig`):
//! no behaviour, allocation order or lifetime changes.
const std = @import("std");
const core = @import("../core.zig");
const iog = @import("iog");
const models_json = @import("../core/providers/models_json.zig");
const queue_modes = @import("pi_queue_modes.zig");
const pi_image_settings = @import("pi_image_settings.zig");
const json_event = @import("../modes/json_event.zig");
const RpcBash = @import("rpc_bash.zig").Task;
const RpcInput = @import("rpc_input.zig").RpcInput;
const runtime = @import("runtime.zig");
const AuditHooks = runtime.AuditHooks;
const JsonSink = runtime.JsonSink;
const NativeRoute = runtime.NativeRoute;
const RpcTurn = runtime.RpcTurn;
const RuntimePolicy = runtime.RuntimePolicy;
const TurnCtx = runtime.TurnCtx;

/// What one mode hands over when it opens its turn state. `mode` is the sink
/// the turn events go to, `sink` the sink's own record, and `events` the Pi
/// record writer of a Pi-profile run: the caller owns all three and keeps them
/// alive until `deinit`.
pub const Spec = struct {
    home: ?[]const u8,
    /// Whether the run drives Pi turns. A native run reads the same pieces
    /// without a profile behind them.
    pi: bool,
    pi_retry: core.loop.PiRetry,
    pi_queue_modes: queue_modes.Modes,
    pi_compaction: @import("../core/session/pi_compaction.zig").Settings,
    pi_image_auto_resize: bool,
    pi_image_block_files: pi_image_settings.Files,
    provider: *core.providers.Provider,
    store: *core.session.SessionStore,
    pol: *const RuntimePolicy,
    tools_rt: *core.tools.builtin.Runtime,
    mode: *core.loop.ModeSink,
    sink: *JsonSink,
    max_turns: u16,
    audit_hooks: AuditHooks,
    skip_prompt_guard: bool,
    native_route: ?*NativeRoute,
    file_args: []const []const u8,
    stdin_text: ?[]const u8,
    in: *std.Io.Reader,
    events: ?*json_event.Writer = null,
    catalog: ?*const models_json.Registry = null,
    run_config: ?*const runtime.cli.Run = null,
};

pub const TurnState = struct {
    alloc: std.mem.Allocator,
    cmd_cache: core.loop.CmdCache = undefined,
    approval_bind: core.policy.ApprovalBind = undefined,
    approval_loc: ?core.loop.CmdCache.Loc = null,
    input: RpcInput = undefined,
    tctx: TurnCtx = undefined,
    shell_task: ?*RpcBash = null,
    turn: RpcTurn = undefined,
    /// A retry budget the caller owns is used as it is. Otherwise the turn
    /// context gets its own row, which this struct outlives and releases.
    retry_wait: core.loop.RetryWait = .{},

    /// Build the pieces in the order the RPC loop already used: the caches
    /// first (the turn context points at them), then the turn context, then
    /// the reader, then the worker.
    pub fn init(self: *TurnState, alloc: std.mem.Allocator, spec: Spec) !void {
        self.* = .{ .alloc = alloc };
        errdefer self.cmd_cache.deinit();
        self.cmd_cache = core.loop.CmdCache.init(alloc);
        self.approval_bind = try loadApprovalBindAlloc(alloc, spec.home);
        errdefer self.approval_bind.deinit(alloc);
        self.approval_loc = try getApprovalLocAlloc(alloc);
        errdefer freeApprovalLoc(alloc, self.approval_loc);
        self.tctx = TurnCtx{
            .alloc = alloc,
            .pi_turns = spec.pi,
            .pi_keep_failed = spec.pi and if (spec.native_route) |route| route.piKeepsFailed() else false,
            .pi_retry = spec.pi_retry,
            .pi_queue_modes = spec.pi_queue_modes,
            .pi_compaction = spec.pi_compaction,
            .pi_image_auto_resize = spec.pi_image_auto_resize,
            .pi_image_block_files = spec.pi_image_block_files,
            .provider = spec.provider,
            .store = spec.store,
            .pol = spec.pol,
            .tools_rt = spec.tools_rt,
            .mode = spec.mode,
            .max_turns = spec.max_turns,
            .cmd_cache = &self.cmd_cache,
            .approval_bind = self.approval_bind,
            .approval_loc = self.approval_loc,
            .audit_hooks = spec.audit_hooks,
            .skip_prompt_guard = spec.skip_prompt_guard,
            .native_route = spec.native_route,
            .file_args = spec.file_args,
            .stdin_text = spec.stdin_text,
        };
        // A Pi-profile run keeps its retry budget in the loop that outlives
        // the worker, so its context points at this row and not a private one.
        if (spec.pi) self.tctx.pi_retry.retry_wait = &self.retry_wait;
        self.input = .{ .alloc = alloc, .in = spec.in, .pi = spec.pi };
        // The sink reports the reader's look-ahead window back to it.
        spec.sink.rpc_input = &self.input;
        try self.input.start();
        if (spec.audit_hooks.watchdog_messages) |bridge| {
            _ = bridge.setNotifier(self.input.watchdogNotifier());
        }
        self.turn = RpcTurn{
            .input = &self.input,
            .tctx = &self.tctx,
            .events = spec.events,
            .catalog = spec.catalog,
            .run_config = spec.run_config,
        };
    }

    /// Undo `init` in the reverse of the order the callers freed those pieces:
    /// the worker (which joins it), a shell task, its notifier, the reader,
    /// then the caches.
    pub fn deinit(self: *TurnState) void {
        self.turn.deinit();
        if (self.shell_task) |task| {
            task.deinit();
            self.shell_task = null;
        }
        if (self.tctx.audit_hooks.watchdog_messages) |bridge| {
            _ = bridge.setNotifier(null);
        }
        self.input.deinit();
        freeApprovalLoc(self.alloc, self.approval_loc);
        self.approval_bind.deinit(self.alloc);
        self.cmd_cache.deinit();
    }
};

/// The approval location and bind of the run, moved out of the RPC loop.
fn getApprovalLocAlloc(alloc: std.mem.Allocator) !core.loop.CmdCache.Loc {
    return core.approval_loc.getApprovalLocForVcs(alloc, .all);
}

fn freeApprovalLoc(alloc: std.mem.Allocator, loc: ?core.loop.CmdCache.Loc) void {
    const here = loc orelse return;
    core.approval_loc.freeApprovalLoc(alloc, here);
}

fn loadApprovalBindAlloc(alloc: std.mem.Allocator, home: ?[]const u8) !core.policy.ApprovalBind {
    var rp_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const rp_len = try iog.cwd().realPath(iog.get(), &rp_buf);
    const cwd = try alloc.dupe(u8, rp_buf[0..rp_len]);
    defer alloc.free(cwd);
    return core.policy.loadApprovalBind(alloc, cwd, home);
}