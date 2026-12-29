//! The turn state a machine protocol run owns: the turn context, its stdin
//! reader, the worker that runs one turn and the caches those four need.
//!
//! `--mode rpc` and the ACP agent mode (`docs/rpc-mode.md`) drive turns from a
//! pipe instead of from a terminal, so both need the same six pieces built in
//! the same order. They keep their own output sink, queue and protocol loop;
//! everything between the reader and the worker lives here so the two modes
//! cannot drift apart.
const std = @import("std");
const cli = @import("cli.zig");
const core = @import("../core/core.zig");
const RuntimePolicy = @import("runtime_policy.zig").RuntimePolicy;

/// What one mode hands over when it opens its turn state. `mode` is the sink
/// the turn events go to; the caller owns it and keeps it alive until `deinit`.
pub const Spec = struct {
    home: []const u8,
    pi: bool,
    pi_keep_failed: bool,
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
    max_turns: u16,
    audit_hooks: audit_hooks_mod.AuditHooks,
    skip_prompt_guard: bool,
    native_route: ?*core.NativeRoute,
    file_args: []const []const u8,
    stdin_text: ?[]const u8,
    in: *std.Io.Reader,
    catalog: ?*const models_json.Registry = null,
    run_config: ?*const cli.Run = null,
};

pub const TurnState = struct {
    alloc: std.mem.Allocator,
    cmd_cache: core.loop.CmdCache = undefined,
    approval_bind: core.policy.ApprovalBind = undefined,
    approval_loc: ?core.loop.CmdCache.Loc = null,
    input: RpcInput = undefined,
    tctx: TurnCtx = undefined,
    turn: RpcTurn = undefined,
    /// Where the caller's retry wait lives once a Pi profile names one.
    retry_wait: core.loop.RetryWait = .{},

    /// Build the six pieces in the order the RPC loop already used: the caches
    /// first (the turn context points at them), then the turn context, then the
    /// reader, then the worker. Only `start` can fail here.
    pub fn init(alloc: std.mem.Allocator, spec: Spec) !TurnState {
        var self = TurnState{ .alloc = alloc };
        errdefer self.deinit();
        var opened = false;
        errdefer if (opened) self.input.deinit();
        self.cmd_cache = core.loop.CmdCache.init(alloc);
        self.approval_bind = try loadApprovalBindAlloc(alloc, spec.home);
        self.approval_loc = try getApprovalLocAlloc(alloc);
        self.tctx = TurnCtx{
            .alloc = alloc,
            .pi_turns = spec.pi,
            .pi_keep_failed = spec.pi_keep_failed,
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
        // A Pi-profile run keeps its retry budget in the loop that outlives the
        // worker, so the context points at the caller's wait, not its own.
        if (spec.pi) self.tctx.pi_retry.retry_wait = &self.retry_wait;
        self.input = .{ .alloc = alloc, .in = spec.in, .pi = spec.pi };
        try self.input.start();
        opened = true;
        self.turn = RpcTurn{
            .input = &self.input,
            .tctx = &self.tctx,
            .catalog = spec.catalog,
            .run_config = spec.run_config,
        };
        return self;
    }

    /// Undo `init` in the reverse of the order the callers freed those pieces:
    /// the worker (which joins it) and the reader before the caches.
    pub fn deinit(self: *TurnState) void {
        self.turn.deinit();
        self.input.deinit();
        freeApprovalLoc(self.alloc, self.approval_loc);
        self.approval_bind.deinit(self.alloc);
        self.cmd_cache.deinit();
    }
};