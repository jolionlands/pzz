    var cmd_cache = core.loop.CmdCache.init(alloc);
    defer cmd_cache.deinit();
    const approval_bind = try loadApprovalBindAlloc(alloc, home);
    defer approval_bind.deinit(alloc);
    const approval_loc = try getApprovalLocAlloc(alloc);
    defer freeApprovalLoc(alloc, approval_loc);
    var tctx = TurnCtx{
        .alloc = alloc,
        .pi_turns = run_cmd.profile != null,
        .pi_keep_failed = run_cmd.profile != null and if (native_route) |route| route.piKeepsFailed() else false,
        .pi_retry = run_cmd.pi_retry,
        .pi_queue_modes = run_cmd.pi_queue_modes,
        .pi_compaction = active_compaction,
        .pi_image_auto_resize = run_cmd.pi_image_auto_resize,
        .pi_image_block_files = piImageBlockFiles(&run_cmd),
        .provider = provider,
        .store = store,
        .pol = pol,
        .tools_rt = tools_rt,
        .mode = &sink_impl.mode_sink,
        .max_turns = run_cmd.max_turns,
        .cmd_cache = &cmd_cache,
        .approval_bind = approval_bind,
        .approval_loc = approval_loc,
        .audit_hooks = audit_hooks,
        .skip_prompt_guard = is_oauth,
        .native_route = native_route,
        .file_args = run_cmd.fileArgSlice(),
        .stdin_text = run_cmd.stdin_text,
    };
    var bg_mgr = try bg.Manager.initWithOpts(alloc, .{
        .home = home,
        .tmp_dir = run_cmd.tmp_dir,
        .pz_state_dir = run_cmd.state_dir,
        .xdg_state_home = run_cmd.xdg_state_home,
        .audit_emitter = audit_hooks.audit_emitter,
        .now_ms = audit_hooks.now_ms,
    });
    defer bg_mgr.deinit();
    // The commands that arrive while a turn runs, and the messages they queue.
    var input: RpcInput = .{ .alloc = alloc, .in = in, .pi = run_cmd.profile != null };
    sink_impl.rpc_input = &input;
    try input.start();
    defer input.deinit();
    if (audit_hooks.watchdog_messages) |bridge| {
        _ = bridge.setNotifier(input.watchdogNotifier());
    }
    defer if (audit_hooks.watchdog_messages) |bridge| {
        _ = bridge.setNotifier(null);
    };
    var pending: PendingQueue = .{};
    defer pending.deinit(alloc);
    pending.bind(alloc, &tctx, null);
    if (responder.pi) pending.updates = .{ .mu = &output_mutex, .sink = out, .alloc = alloc };
    var retry_wait: core.loop.RetryWait = .{};
    if (run_cmd.profile != null) tctx.pi_retry.retry_wait = &retry_wait;
    var turn = RpcTurn{ .input = &input, .tctx = &tctx, .events = sink_impl.pi, .catalog = rpc_catalog, .run_config = &run_cmd };
    var shell_task: ?*RpcBash = null;
    defer if (shell_task) |task| task.deinit();
    defer turn.deinit();