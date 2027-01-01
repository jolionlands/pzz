//! Shared turn state a machine protocol run owns (`--mode rpc` and `--mode acp`).
//!
//! `runRpc` (`runtime.zig`) used to declare this run-level state inline in its
//! prelude in a fixed order, with a `defer` after each piece and with pointers
//! between the pieces (`pending` points at the turn context, `turn` points at
//! the turn context and the stdin reader, the extension UI points at the turn's
//! cancel source). This file owns that same bundle and builds and releases the
//! pieces in the same order, with no change to what is built or when: the
//! pieces stay at fixed addresses for the whole run, so the pointers they hold
//! into each other stay valid until `deinit` releases them in reverse order.
const std = @import("std");
const core = @import("../core.zig");
const iog = @import("iog");
const cli = @import("cli.zig");
const bg = @import("bg.zig");
const rpc_input = @import("rpc_input.zig");
const rpc_ui = @import("rpc_ui.zig");
const rpc_bash = @import("rpc_bash.zig");
const rpc_record = @import("../modes/rpc_record.zig");
const pi_compaction = @import("../core/session/pi_compaction.zig");
const rt = @import("runtime.zig");

pub const RpcInput = rpc_input.RpcInput;
pub const RpcUi = rpc_ui.RpcUi;
pub const RpcBash = rpc_bash.Task;
pub const JsonSink = rt.JsonSink;
pub const AuditHooks = rt.AuditHooks;
pub const NativeRoute = rt.NativeRoute;
pub const RuntimePolicy = rt.RuntimePolicy;
pub const TurnCtx = rt.TurnCtx;
pub const RpcTurn = rt.RpcTurn;
pub const PendingQueue = rt.PendingQueue;

/// The approval bind of the run: the projects the policy trusts for this working
/// directory. The caller releases it with `core.policy.ApprovalBind.deinit`.
pub fn loadApprovalBindAlloc(alloc: std.mem.Allocator, home: ?[]const u8) !core.policy.ApprovalBind {
    var rp_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const rp_len = try iog.cwd().realPath(iog.get(), &rp_buf);
    const cwd = try alloc.dupe(u8, rp_buf[0..rp_len]);
    defer alloc.free(cwd);
    return core.policy.loadApprovalBind(alloc, cwd, home);
}

/// Release the `CmdCache.Loc` `runtime.getApprovalLocAlloc` returned.
pub fn freeApprovalLoc(alloc: std.mem.Allocator, loc: core.loop.CmdCache.Loc) void {
    switch (loc) {
        .cwd => |cwd| alloc.free(cwd),
        .repo_root => |root| alloc.free(root),
    }
}

/// The run-level state of a machine protocol run, in the order `runRpc` used to
/// build it. Every field sits at a fixed address for the whole run.
pub const TurnState = struct {
    alloc: std.mem.Allocator,
    cmd_cache: core.loop.CmdCache,
    approval_bind: core.policy.ApprovalBind,
    approval_loc: core.loop.CmdCache.Loc,
    tctx: TurnCtx,
    bg_mgr: bg.Manager,
    input: RpcInput,
    pending: PendingQueue,
    retry_wait: core.loop.RetryWait,
    turn: RpcTurn,
    ui: RpcUi,
    shell_task: ?*RpcBash,
    audit_hooks: AuditHooks,

    /// Build the state in place, in the order `runRpc` built it, and release
    /// everything already built if a later step fails (the same pieces, in the
    /// same order, the old per-piece `defer`s released on an error return).
    pub fn init(
        self: *TurnState,
        alloc: std.mem.Allocator,
        home: ?[]const u8,
        run_cmd: *const cli.Run,
        sink_impl: *JsonSink,
        output_mutex: *std.Io.Mutex,
        responder: rpc_record.Responder,
        in: *std.Io.Reader,
        out: *std.Io.Writer,
        provider: *core.providers.Provider,
        store: *core.session.SessionStore,
        pol: *const RuntimePolicy,
        tools_rt: *core.tools.builtin.Runtime,
        audit_hooks: AuditHooks,
        is_oauth: bool,
        native_route: ?*NativeRoute,
        active_compaction: pi_compaction.Settings,
    ) !void {
        self.alloc = alloc;
        self.audit_hooks = audit_hooks;
        self.shell_task = null;
        self.cmd_cache = core.loop.CmdCache.init(alloc);
        errdefer self.cmd_cache.deinit();
        self.approval_bind = try loadApprovalBindAlloc(alloc, home);
        errdefer self.approval_bind.deinit(alloc);
        self.approval_loc = try rt.getApprovalLocAlloc(alloc);
        errdefer freeApprovalLoc(alloc, self.approval_loc);
        self.tctx = TurnCtx{
            .alloc = alloc,
            .pi_turns = run_cmd.profile != null,
            .pi_keep_failed = run_cmd.profile != null and if (native_route) |route| route.piKeepsFailed() else false,
            .pi_retry = run_cmd.pi_retry,
            .pi_queue_modes = run_cmd.pi_queue_modes,
            .pi_compaction = active_compaction,
            .pi_image_auto_resize = run_cmd.pi_image_auto_resize,
            .pi_image_block_files = rt.piImageBlockFiles(run_cmd),
            .provider = provider,
            .store = store,
            .pol = pol,
            .tools_rt = tools_rt,
            .mode = &sink_impl.mode_sink,
            .max_turns = run_cmd.max_turns,
            .cmd_cache = &self.cmd_cache,
            .approval_bind = self.approval_bind,
            .approval_loc = self.approval_loc,
            .audit_hooks = audit_hooks,
            .skip_prompt_guard = is_oauth,
            .native_route = native_route,
            .file_args = run_cmd.fileArgSlice(),
            .stdin_text = run_cmd.stdin_text,
        };
        self.bg_mgr = try bg.Manager.initWithOpts(alloc, .{
            .home = home,
            .tmp_dir = run_cmd.tmp_dir,
            .pz_state_dir = run_cmd.state_dir,
            .xdg_state_home = run_cmd.xdg_state_home,
            .audit_emitter = audit_hooks.audit_emitter,
            .now_ms = audit_hooks.now_ms,
        });
        errdefer self.bg_mgr.deinit();
        self.input = .{ .alloc = alloc, .in = in, .pi = run_cmd.profile != null or run_cmd.mode == .acp };
        sink_impl.rpc_input = &self.input;
        try self.input.start();
        errdefer self.input.deinit();
        if (audit_hooks.watchdog_messages) |bridge| {
            _ = bridge.setNotifier(self.input.watchdogNotifier());
        }
        self.pending = .{};
        self.pending.bind(alloc, &self.tctx, null);
        if (responder.pi) self.pending.updates = .{ .mu = output_mutex, .sink = out, .alloc = alloc };
        self.retry_wait = .{};
        if (run_cmd.profile != null) self.tctx.pi_retry.retry_wait = &self.retry_wait;
        const rpc_catalog = if (native_route) |route| route.registry else null;
        self.turn = RpcTurn{
            .input = &self.input,
            .tctx = &self.tctx,
            .events = sink_impl.pi,
            .catalog = rpc_catalog,
            .run_config = run_cmd,
        };
        self.ui = RpcUi{
            .responder = responder,
            .cancel = &self.turn.cancel_src,
            .input_ended = &self.input.ended,
            .timeout_ms = run_cmd.cfg.rpc_ui_timeout_ms,
        };
    }

    /// Release the state in reverse build order. The caller releases `turn`
    /// and `shell_task` first, then restores the tool hooks, then calls this
    /// (the order `runRpc`'s `defer`s ran in).
    pub fn deinit(self: *TurnState) void {
        self.pending.deinit(self.alloc);
        if (self.audit_hooks.watchdog_messages) |bridge| {
            _ = bridge.setNotifier(null);
        }
        self.input.deinit();
        self.bg_mgr.deinit();
        freeApprovalLoc(self.alloc, self.approval_loc);
        self.approval_bind.deinit(self.alloc);
        self.cmd_cache.deinit();
    }
};
