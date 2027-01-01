//! Aggregated test imports for `zig build test`.
comptime {
    // The self-hosted subprocess fixture must be the first selected test.
    _ = @import("core/ext/io_test.zig");
    _ = @import("core/session/memory_store.zig");
    _ = @import("core/tools/plugins/blackhole.zig");
    _ = @import("core/tools/plugins/web_access_video_frames_test.zig");
    _ = @import("core/tools/plugins/web_access_github_issue_test.zig");
    _ = @import("core/tools/pi_proc_tree_test.zig");
    _ = @import("core/tools/plugins/web_access_browser_session_test.zig");
    _ = @import("core/tools/plugins/web_access_cookie_sqlite.zig");
    _ = @import("core/tools/plugins/web_access_gemini_web_test.zig");
    _ = @import("core/tools/plugins/web_access_google_account_test.zig");
    _ = @import("app/cli.zig");
    _ = @import("app/pi_model_choice.zig");
    _ = @import("app/pi_package_dir_test.zig");
    _ = @import("app/config.zig");
    _ = @import("core/plan.zig");
    // P27: the owner's `pi-worktree` commands, native (`src/core/worktree.zig`).
    _ = @import("core/worktree.zig");
    _ = @import("core/ext/apply_patch_gate_test.zig");
    _ = @import("core/ext/apply_patch_gate_extra_test.zig");
    _ = @import("core/tools/plan_shell.zig");
    _ = @import("app/changelog.zig");
    _ = @import("app/tls.zig");
    _ = @import("app/version.zig");
    _ = @import("app/runtime.zig");
    _ = @import("app/tui_keys.zig");
    _ = @import("app/tui_voice.zig");
    _ = @import("app/tui_voice_models.zig");
    _ = @import("app/voice_pipe.zig");
    // Imported here by name, not only through the files that use them: a filtered run
    // (`-Dtest-filter`) analyses little besides the tests it selects, and it finds the tests of
    // a file only when something it analyses names the file. This block is always analysed.
    _ = @import("app/bg.zig");
    _ = @import("app/job_journal.zig");
    _ = @import("app/pi_drift.zig");
    _ = @import("core/tools/path_guard.zig");
    // P19: the owner's `pi-files-widget-overlay` 0.6.2 `/readfiles`, native.
    _ = @import("app/files_activity.zig");
    _ = @import("modes/tui/files_widget.zig");
    _ = @import("modes/tui/startup_anim.zig");
    _ = @import("modes/tui/crest.zig");
    _ = @import("modes/tui/subagents_ui.zig");
    _ = @import("modes/tui/subagents_panel.zig");
    _ = @import("modes/tui/command_center.zig");
    _ = @import("app/center_sessions.zig");
    _ = @import("app/center_index.zig");
    _ = @import("modes/tui/subagents_fleet.zig");
    // P17-D: the changelog viewer and the frame of the pi-blackhole overlays.
    _ = @import("modes/tui/blackhole_changelog_test.zig");
    // P17-D: the settings flow of the package, key by key.
    _ = @import("modes/tui/blackhole_settings_ui_test.zig");
    // P17-D: the settings model, replayed against the package's ConfigManager.
    _ = @import("app/blackhole_settings_test.zig");
    // P25: the owner's `pi-simplify` 0.2.3 `/simplify`, native.
    _ = @import("app/simplify_cmd.zig");
    // P18: the owner's `pi-spark` 0.23.1 package, native.
    _ = @import("app/spark_test.zig");
    // P18: the package, end to end, against a local stub.
    _ = @import("test/p18_spark_test.zig");
    // P18: the package's editor, footer and `write` presentation.
    _ = @import("modes/tui/spark_write.zig");
    _ = @import("modes/tui/spark_editor.zig");
    _ = @import("modes/tui/spark_footer.zig");
    _ = @import("app/update.zig");
    _ = @import("core/loop.zig");
    // X0a extension-host components; real request/runtime wiring is X0b.
    _ = @import("core/ext/test.zig");
    _ = @import("core/ext/active_test.zig");
    _ = @import("core/ext/tools_test.zig");
    _ = @import("core/session.zig");
    _ = @import("core/session/writer.zig");
    _ = @import("core/session/fs_store.zig");
    _ = @import("core/tools/todo.zig");
    _ = @import("core/tools/win_env.zig");
    _ = @import("core/tools/pi_args.zig");
    _ = @import("core/tools/hub_pi.zig");
    // Row P09: the owner's `provider-hub.ts` — the twenty `hub_*` tools,
    // the two `hub-*` commands and the activity capture.
    _ = @import("test/p09_hub_test.zig");
    // Row P09-WIRE: the extension reaches the hub without an mcp.json.
    _ = @import("test/p09_wire_test.zig");
    // Lane HUB-CATALOG: the `hub` provider is the extension's catalog,
    // connection and token, never the profile's `models.json` entry.
    _ = @import("test/hubcat_test.zig");
    // The native Hub preparation the extension's provider is built from.
    // Named here so their tests are in this binary whatever else reaches the
    // files: Zig collects the tests of every file of this module an `@import`
    // by path reaches, but an import in code nothing references reaches none
    // (src/tests_pty.zig).
    _ = @import("core/providers/hub.zig");
    _ = @import("app/hub_startup.zig");
    // B5: the hub's live catalog (fetch, cache, background refresh).
    _ = @import("app/hub_catalog.zig");
    _ = @import("core/tools/builtin.zig");
    _ = @import("core/plan_control.zig");
    _ = @import("core/tools/apply_patch.zig");
    _ = @import("test/session_slice_test.zig");
    _ = @import("core/tools.zig");
    // Row P20: the `pi-subagents` package's `subagent` and `bg_wait` tools.
    _ = @import("core/subagents_test.zig");
    _ = @import("core/short_text.zig");
    _ = @import("core/workflow.zig");
    _ = @import("core/codemode/types.zig");
    _ = @import("core/goal.zig");
    _ = @import("core/model_tags.zig");
    _ = @import("core/workflow_store.zig");
    _ = @import("core/workflow_test.zig");
    _ = @import("modes/tui/agent_view.zig");
    _ = @import("app/turn_notify.zig");
    _ = @import("core/subagent_agents.zig");
    // P20 part B: the package's nineteen slash commands, native.
    _ = @import("app/subagents_cmds.zig");
    _ = @import("app/subagents_refine.zig");
    _ = @import("app/subagents_panels.zig");
    _ = @import("app/subagent_cost.zig");
    // P20 part C: the package's remaining non-interactive commands.
    _ = @import("app/subagent_paths.zig");
    _ = @import("app/subagent_config.zig");
    _ = @import("app/subagent_doctor.zig");
    _ = @import("app/subagent_profiles.zig");
    _ = @import("app/subagent_watchdog_settings.zig");
    _ = @import("app/subagent_watchdog.zig");
    _ = @import("app/subagent_watchdog_lsp.zig");
    _ = @import("app/subagent_watchdog_store.zig");
    _ = @import("app/subagents_p20c_test.zig");
    // SYSPROMPT-LIT: a prompt value that names no file is the text itself.
    _ = @import("test/sysprompt_literal_test.zig");
    // P23 part B: the `pi-web-access` package's four commands, two shortcuts,
    // its `web-search.json` settings and its session/cache retention.
    _ = @import("app/web_access_cmds.zig");
    _ = @import("core/tools/plugins/web_access.zig");
    _ = @import("core/tools/plugins/web_access_activity.zig");
    _ = @import("core/tools/plugins/curator_page.zig");
    _ = @import("core/tools/plugins/curator_server_test.zig");
    // PZZ-22: the permission modes, at the loop and through the real binary.
    _ = @import("core/permission.zig");
    _ = @import("test/permission_loop_test.zig");
    _ = @import("test/permission_mode_run.zig");
    _ = @import("test/full_mode_golden_test.zig");
    // P20C: the child agent mode of pz, end to end, with the real binary.
    _ = @import("test/p20c_child_test.zig");
    // P20 on Windows: the orphan sweep of a run that started a child.
    _ = @import("test/p20_orphan_test.zig");
    // The tool-timing helpers (Pi's `formatToolDuration`/`toolTimerText`) and
    // their oracle corpus live here.
    _ = @import("core/tools/shared.zig");
    _ = @import("core/tools/path_guard_floor_test.zig");
    _ = @import("core/tools/test.zig");
    _ = @import("core/providers/client.zig");
    _ = @import("core/providers/proc_transport.zig");
    _ = @import("core/providers/http_client.zig");
    _ = @import("windows_provider_regression_tests.zig");
    _ = @import("core/providers/net_connect.zig");
    _ = @import("core/providers/net_connect_test.zig");
    _ = @import("core/providers/send_idle_test.zig");
    _ = @import("core/providers/pi_http_error_test.zig");
    _ = @import("core/providers/openai.zig");
    _ = @import("core/providers/models.zig");
    _ = @import("core/providers/transcript.zig");
    _ = @import("core/providers/text.zig");
    _ = @import("core/providers/model_id.zig");
    _ = @import("modes/mode.zig");
    _ = @import("modes/print/run.zig");
    _ = @import("modes/print/errors.zig");
    _ = @import("modes/print/pi_result.zig");
    // CLI-11: Pi 1.4.0's `--mode json` / `--mode rpc` event records.
    _ = @import("modes/json_event.zig");
    // CLI-12: Pi 1.4.0's rpc `{"type":"response",…}` records.
    _ = @import("modes/rpc_record.zig");
    _ = @import("modes/tui/harness.zig");
    _ = @import("modes/tui/transcript.zig");
    _ = @import("modes/tui/cmdpicker.zig");
    _ = @import("modes/tui/input.zig");
    _ = @import("modes/tui/image.zig");
    _ = @import("modes/tui/sixel.zig");
    _ = @import("modes/tui/table_layout.zig");
    _ = @import("modes/tui/vscreen.zig");
    _ = @import("modes/tui/render.zig");
    // IR-1: Pi's regular-mode line-diff writer (`--tui-mode regular`).
    _ = @import("modes/tui/main_screen.zig");
    // IR-6: the transcript's per-block line cache and the frozen tool clock.
    _ = @import("modes/tui/line_cache_test.zig");
    _ = @import("modes/tui/markdown.zig");
    _ = @import("modes/tui/test.zig");
    // F6 (/tree, /fork, /login selectors) is a pure module too: its tests only
    // run when the file is named here.
    _ = @import("modes/tui/pi_sel.zig");
    // Pi-profile tool rendering is a pure module: its tests only run when the
    // file is named here (see the note above about pty_posix.zig).
    _ = @import("modes/tui/tool_view.zig");
    _ = @import("perf/baseline.zig");
    _ = @import("core/skill.zig");
    _ = @import("core/policy.zig");
    _ = @import("core/shell.zig");
    _ = @import("core/lru.zig");
    _ = @import("app/hub_names_test.zig");
    _ = @import("core/names.zig");
    _ = @import("core/prop_test.zig");
    _ = @import("core/json.zig");
    _ = @import("core/pi_stream_json_test.zig");
    _ = @import("core/pi_args_c16_test.zig");
    _ = @import("core/pi_errors_test.zig");
    _ = @import("core/pi_errors_140_test.zig");
    _ = @import("core/url.zig");
    _ = @import("core/audit.zig");
    _ = @import("core/audit_integrity.zig");
    _ = @import("core/syslog.zig");
    _ = @import("core/signing.zig");
    _ = @import("core/agent.zig");
    // vtable.zig deleted — @fieldParentPtr pattern replaced anyopaque vtables
    _ = @import("core/watcher.zig");
    _ = @import("core/event_loop.zig");
    _ = @import("core/image_decode.zig");
    _ = @import("core/tools/web.zig");
    _ = @import("core/tools/plugins/web_fetch_test.zig");
    // P23: the owner's `pi-web-access` package: its four tools, the backends.
    _ = @import("core/tools/plugins/web_access_test.zig");
    // P21: the owner's `pi-advisor-flow` package: its two tools, the Advisor
    // request and its recorded outcomes.
    _ = @import("core/tools/plugins/advisor_test.zig");
    // P21: the package's five commands, its settings file and publication.
    _ = @import("app/advisor_test.zig");
    // P23: the backends over the real transport, one loopback stub per provider.
    // P17: the owner's `pi-blackhole` 0.5.3 package, native: the `recall` tool,
    // the ledger it folds and the paging it answers with.
    _ = @import("core/tools/plugins/blackhole_test.zig");
    // P17-D: the export ranking of the package, replayed against its own TypeScript.
    _ = @import("core/tools/plugins/blackhole_export_test.zig");
    // P17: the regex engine the `recall` search matches its terms with.
    _ = @import("core/regex_test.zig");
    // P17: the `context` hook of the package: the append-chain projection and
    // the retained tool output projection.
    _ = @import("core/om/context_projection_test.zig");
    // P17: the package's four commands, its hooks and its worker policy.
    _ = @import("app/blackhole_test.zig");
    // P17-D: the export corpus, replayed against the package's own corpus builder.
    _ = @import("app/blackhole_corpus_test.zig");
    _ = @import("test/p17_loop_test.zig");
    _ = @import("modes/tui/blackhole_overlay.zig");
    // P23: the backends over the real transport, one loopback stub per provider.
    _ = @import("app/web_access_backends_test.zig");
    _ = @import("core/tools/ssh_run.zig");
    // P13: the owner's `sleep_time.ts` extension tool, native.
    _ = @import("core/tools/plugins/mstore.zig");
    // P05: the owner's `memory.ts` extension tool, native, driven from the
    // committed oracle.
    _ = @import("core/tools/plugins/memory_test.zig");
    // P04: the owner's `laguna-sampling.ts` extension, native.
    _ = @import("core/providers/laguna_sampling.zig");
    _ = @import("test/p04_laguna_test.zig");
    // P10 and P11: the two providers the owner's profile gets from its own
    // TypeScript extension files, qualified against a local stub.
    _ = @import("test/p10_p11_ext_providers_test.zig");
    _ = @import("core/plugins/reddit_test.zig");
    _ = @import("core/plugins/datetime_data_test.zig");
    _ = @import("core/plugins/datetime_test.zig");
    _ = @import("app/plugin_http.zig");
    _ = @import("app/plugin_enable.zig");
    if (@import("builtin").os.tag == .windows) _ = @import("core/tools/path_guard_win.zig");
    _ = @import("core/session/session_file.zig");
    _ = @import("core/session/store.zig");
    _ = @import("core/session/pi_format.zig");
    _ = @import("core/session/pi_interop.zig");
    _ = @import("core/session/pi_compaction_test.zig");
    _ = @import("core/session/compact.zig");
    _ = @import("core/session/pi_interop_compaction_test.zig");
    _ = @import("core/session/pi_compaction_wire_test.zig");
    _ = @import("core/session/empty_replay_test.zig");
    _ = @import("core/session/c06_errored_entry_test.zig");
    _ = @import("core/session/c06_summary_retry_test.zig");
    _ = @import("core/session/document.zig");
    _ = @import("core/session/session_oom_test.zig");
    _ = @import("core/session/history.zig");
    _ = @import("core/session/listing.zig");
    _ = @import("modes/tui/session_load.zig");
    _ = @import("core/session/selector.zig");
    _ = @import("app/session_cmd.zig");
    _ = @import("app/session_view.zig");
    _ = @import("test/cancel_mock.zig");
    _ = @import("test/p44_mcp_exposure.zig");
    _ = @import("test/p44b_mcp_allowlist.zig");
    _ = @import("test/p45_mcp_servers_section.zig");
    _ = @import("test/p46_mcp_resources.zig");
    // SVC-MCP: the owner's service-tool plugin rows through the MCP route.
    _ = @import("test/svcmcp_service_rows.zig");
    _ = @import("test/svcmcp_pi_run.zig");
    // Plan batch 3: MCP servers start on first use, their tools declared from the tool cache.
    _ = @import("test/mcp_lazy_test.zig");
    _ = @import("test/mcp_lazy_run.zig");
    // BMCP-ROUTE: the owner's local Pi extensions start their bmcp servers
    // (rows P01, P02, P03, P06, P12).
    _ = @import("app/bmcp_route.zig");
    _ = @import("test/bmcp_route_pi_run.zig");
    // R01: compound-engineering-pi 0.2.4 selects its skills and prompts and
    // activates no extension (`extensions: []`).
    _ = @import("test/r01_compound_test.zig");
    // P-49: the `codemode` tool surface (description, globals, nested-tool catalogue).
    _ = @import("test/p49_codemode_description.zig");
    // CM-10 item 7: the per-request cost of preparing the codemode loadout.
    _ = @import("test/cm10_cost_test.zig");
    // CM-1: the vendored quickjs-ng engine in the build (1+1, an exception, no leaks).
    _ = @import("test/codemode_smoke_test.zig");
    // CM-3: Pi's TypeScript declaration renderer for nested tools (`src/core/codemode/decl.zig`).
    _ = @import("test/codemode_decl_test.zig");
    // CM-4: result assembly, rendering, truncation and the `codemode-store` value store.
    _ = @import("test/codemode_render_test.zig");
    _ = @import("test/codemode_store_test.zig");
    // CM-2: the engine wrapper — Pi's limits, the interrupt handler, the job queue.
    _ = @import("test/codemode_engine_test.zig");
    // CM-5: `tools.*` and nested dispatch through pz's tool pipeline.
    _ = @import("test/codemode_tools_test.zig");
    // CM-6: the globals a codemode script sees (text, image, console, store, exit, discovery).
    _ = @import("test/codemode_globals_test.zig");
    // CM-7: the `codemode` entry and the executor (`tools/codemode_run.zig`).
    _ = @import("test/codemode_tool_test.zig");
    // CM-8: `codemode.mode`, `autoEnableCodemode` and decision D-11's flip.
    _ = @import("test/codemode_mode_test.zig");
    _ = @import("core/tools/codemode_loadout.zig");
    // CM-9: the Pi-profile wiring (the `codemode` row), the TUI row and the end-to-end test.
    _ = @import("test/codemode_e2e_test.zig");
    _ = @import("test/p48_tool_search.zig");
    _ = @import("test/ansi_ast.zig");
    _ = @import("test/http_mock.zig");
    _ = @import("test/syslog_mock.zig");
    _ = @import("test/provider_mock.zig");
    // Interactive harness: test/pty_harness.zig dispatches to the POSIX
    // forkpty harness or the Windows pipe-pair harness. Only the POSIX side
    // needs the translated C headers (pty_c), so that import stays POSIX-only.
    _ = @import("test/pty_harness.zig");
    // The harness picks its platform file at comptime (its `impl`), and that
    // import counts only once a test uses a declaration that goes through
    // `impl`. The Windows file is named here so its tests are in this binary
    // whatever the tests use.
    if (@import("builtin").os.tag == .windows) _ = @import("test/pty_win.zig");
    // On POSIX the harness's `impl` is pty_posix.zig, and the tests here use
    // the harness, so the test blocks of pty_posix.zig are collected in this
    // binary as well as in src/tests_pty.zig, which names it: its walkthroughs,
    // which fork and exec the real `pz`, run in both processes. The full Linux
    // gate of plan batch 4 (aa32208) failed `pty_posix.test.W1-E` in both
    // binaries. The imports stay as they are until a batch can move the
    // baseline count. The real-binary PTY tests that live in their own files
    // are named here.
    _ = @import("test/pty_stream_test.zig");
    _ = @import("test/pty_inline_test.zig");
    _ = @import("test/pty_capture_test.zig");
    // Wave 1 pure modules: their tests run only when imported here.
    _ = @import("core/providers/models_json.zig");
    _ = @import("core/providers/code_assist.zig");
    _ = @import("core/providers/code_assist_defs.zig");
    _ = @import("app/p08_cli_test.zig");
    _ = @import("app/p07_cli_test.zig");
    _ = @import("core/providers/dialect_registry_test.zig");
    _ = @import("core/providers/mistral.zig");
    _ = @import("core/providers/mistral_writer_test.zig");
    _ = @import("core/providers/bedrock.zig");
    _ = @import("core/providers/bedrock_writer_test.zig");
    // The report's own tests: the file is only reached through the app
    // modules, so without this line they are never collected.
    _ = @import("app/report.zig");
    _ = @import("core/providers/openai_responses.zig");
    _ = @import("core/providers/codex.zig");
    _ = @import("core/providers/codex_test.zig");
    _ = @import("core/providers/openai_compat.zig");
    // CACHE: prompt caching end to end, from the usage chunk to the footer and
    // the prefix two consecutive turns send.
    _ = @import("core/providers/cache_test.zig");
    _ = @import("core/providers/cache_wire_test.zig");
    // CACHE-7: the request fields that decide caching and routing affinity.
    _ = @import("core/providers/cache_request_test.zig");
    _ = @import("core/c06_held_tools_test.zig");
    _ = @import("core/c06_retry_test.zig");
    _ = @import("app/pi_retry_settings.zig");
    _ = @import("app/pi_image_settings.zig");
    _ = @import("app/pi_auto_compact.zig");
    _ = @import("app/pi_rpc_history.zig");
    _ = @import("app/rpc_bash.zig");
    _ = @import("app/rpc_images.zig");
    _ = @import("app/pi_rpc_models.zig");
    // UX-11/UX-39: pi's settings selector, its values and the file a change
    // is written to (`app/pi_settings.zig`). Named here so its tests run
    // whatever else reaches the file (src/tests_pty.zig says how Zig collects
    // tests).
    _ = @import("app/pi_settings.zig");
    _ = @import("core/c06_typed_consumer_test.zig");
    _ = @import("app/pi_provider_retry_test.zig");
    _ = @import("core/jstext_mstore_test.zig");
    _ = @import("core/providers/c06_decoder_test.zig");
    _ = @import("core/providers/c06_provider_wiring_test.zig");
    _ = @import("core/providers/c06_http_policy_test.zig");
    _ = @import("core/providers/c06_provider_http_test.zig");
    _ = @import("core/providers/stream_matrix_test.zig");
    _ = @import("core/providers/pi_wire.zig");
    _ = @import("core/providers/pi_wire_test.zig");
    _ = @import("core/providers/pi_wire_p19_test.zig");
    _ = @import("core/providers/anthropic_pi140_test.zig");
    _ = @import("core/providers/pi_oauth_test.zig");
    _ = @import("core/providers/pi_wire_level_test.zig");
    // B12: constrained sampling — Pi 1.4.0's strict JSON-schema tool flags.
    _ = @import("core/providers/constrained_sampling.zig");
    _ = @import("core/providers/constrained_sampling_test.zig");
    _ = @import("core/providers/identity_test.zig");
    _ = @import("core/providers/tool_call_args_140_test.zig");
    _ = @import("core/providers/azure_test.zig");
    _ = @import("core/providers/pi_messages_test.zig");
    _ = @import("core/providers/pi140_p30_providers_test.zig");
    _ = @import("core/providers/p30_classifier_test.zig");
    _ = @import("app/model_patterns.zig");
    _ = @import("app/list_models.zig");
    // Pi's `localeCompare` order of model ids and provider names.
    _ = @import("core/locale_order.zig");
    _ = @import("terminal_reset_test.zig");
    _ = @import("app/auth_resolver.zig");
    _ = @import("app/auth_cmd.zig");
    _ = @import("app/args.zig");
    _ = @import("app/file_args.zig");
    _ = @import("app/file_args_pi_test.zig");
    _ = @import("app/file_args_resize_test.zig");
    _ = @import("app/pi_provider_e2e_test.zig");
    // P25: the owner's `pi-simplify` 0.2.3 `/simplify`, end to end with the
    // real binary, a temp profile and a stub model.
    _ = @import("test/p25_simplify_test.zig");
    _ = @import("app/pi_ext_providers_test.zig");
    _ = @import("core/context_test.zig");
    // CORE-A1: the Pi system prompt, context discovery, skills and the builtin tool surface.
    _ = @import("core/pi_prompt_test.zig");
    _ = @import("core/pi_context_test.zig");
    _ = @import("core/pi_skills_test.zig");
    _ = @import("core/pi_yaml_r9_test.zig");
    _ = @import("core/tools/pi_read_image_test.zig");
    // B6-LANCZOS: Photon's Lanczos3 resize, byte for byte.
    _ = @import("core/image_resample.zig");
    // B6-WEBP: the vendored libwebp decoder, against the pixels Photon decoded.
    _ = @import("core/image_webp.zig");
    // B6-WEBP: the prepare tests of this file are its own; Zig collects the
    // tests of a file the suite root imports, and only of those.
    _ = @import("core/tools/pi_image.zig");
    // B6-ADAM7: the PNG reader's interlaced (Adam7) pictures, against the same
    // pictures written straight.
    _ = @import("core/image_decode_adam7_test.zig");
    _ = @import("core/tools/pi_image_jpeg_test.zig");
    _ = @import("core/tools/pi_image_gif_test.zig");
    _ = @import("core/tools/pi_tools_test.zig");
    _ = @import("core/tools/pi_registry_test.zig");
    _ = @import("core/tools/pi_exec_test.zig");
    _ = @import("core/tools/pi_exec_unit_test.zig");
    _ = @import("core/tools/pi_exec_guard_test.zig");
    _ = @import("core/tools/pi_ls_test.zig");
    _ = @import("core/tools/pi_ls_unit_test.zig");
    _ = @import("core/tools/pi_search_test.zig");
    _ = @import("core/tools/pi_search_unit_test.zig");
    _ = @import("core/tools/pi_ps_test.zig");
    _ = @import("core/tools/pi_search_loop_test.zig");
    _ = @import("core/tools/pi_grep_stream_test.zig");
    _ = @import("core/tools/pi_dirmode_test.zig");
    _ = @import("core/tools/core05b_test.zig");
    _ = @import("core/tools/core05b_paths_test.zig");
    _ = @import("app/pi_mode.zig");
    _ = @import("app/pi_skills_parity_test.zig");
    _ = @import("app/prompt_template.zig");
    _ = @import("app/session_export.zig");
    _ = @import("app/mcp_cmd.zig");
    _ = @import("app/mcp_cmd_p47_test.zig");
    _ = @import("app/mcp_cmd_approve_test.zig");
    _ = @import("app/package.zig");
    _ = @import("env.zig");
    _ = @import("modes/tui/model_cycle.zig");
    _ = @import("core/session/export_html.zig");
    _ = @import("core/mcp/capabilities.zig");
    _ = @import("core/mcp/auth_store.zig");
    _ = @import("core/mcp/oauth.zig");
    _ = @import("core/mcp/config.zig");
    _ = @import("core/mcp/jsonrpc.zig");
    _ = @import("core/mcp/client.zig");
    _ = @import("core/mcp/http_client.zig");
    _ = @import("core/mcp/naming.zig");
    _ = @import("core/mcp/pins.zig");
    _ = @import("core/mcp/snippet.zig");
    _ = @import("core/mcp/tool_cache.zig");
    _ = @import("core/mcp/trust.zig");
    _ = @import("core/mcp/manager.zig");
    _ = @import("core/mcp/loader.zig");
    _ = @import("app/mcp_gate.zig");
    _ = @import("core/tools/mcp_tool.zig");
    _ = @import("core/mcp/live_test.zig");
    _ = @import("test/utf8_e2e.zig");
    _ = @import("test/api_e2e.zig");
    _ = @import("test/helpers.zig");
    _ = @import("test/tui_ast.zig");
    _ = @import("test/cli_flags_test.zig");
    _ = @import("test/pi140_cli_test.zig");
    // A json run takes a piped prompt as one message, over real pipes.
    _ = @import("test/json_stdin_run.zig");
    _ = @import("test/flag_parity_test.zig");
    _ = @import("test/resources_test.zig");
    _ = @import("test/resources_slice_test.zig");
    // Pi's extension UI requests of an rpc run, over real pipes.
    _ = @import("app/rpc_ui.zig");
    _ = @import("test/rpc_ui_run.zig");
    // pz as an ACP agent: the messages, their shape, and a client over real pipes.
    _ = @import("modes/acp_event.zig");
    _ = @import("app/acp.zig");
    _ = @import("app/acp_permission.zig");
    _ = @import("test/acp_schema.zig");
    _ = @import("test/acp_run.zig");
    _ = @import("test/acp_permission_run.zig");
    _ = @import("core/tools/plugins/web_access_github_test.zig");
    // R-11: the P23 PDF reader (xref recovery, object streams, CMaps, fonts,
    // the Gemini/Datalab providers) — 97 tests that no root imported before.
    _ = @import("core/tools/plugins/web_access_pdf_test.zig");
    // R-11: the P23 search backends and the router behind `web_search`.
    _ = @import("core/tools/plugins/web_access_search_test.zig");
    _ = @import("core/tools/plugins/web_access_search_models_test.zig");
    _ = @import("core/tools/plugins/web_access_search_routes_test.zig");
    _ = @import("core/tools/plugins/web_access_search_http_test.zig");
    _ = @import("core/tools/plugins/web_access_search_config_test.zig");
    // R-11: the `!command` / `$VAR` credential sources the backends read.
    _ = @import("core/tools/plugins/web_access_credential_test.zig");
    // R-11: the P17 live bridge (active branch, cancel, generation fence,
    // forced observer) and the source serializer the loop feeds.
    _ = @import("app/blackhole_live_test.zig");
    _ = @import("app/blackhole_serialize_test.zig");
    // R-11: the P20 shared per-hop HTTP policy transport.
    _ = @import("app/plugin_http_transport_test.zig");
    _ = @import("modes/tui/blackhole_overlay.zig");
    _ = @import("app/watchdog_delivery_test.zig");
    _ = @import("test/p17_loop_test.zig");
    _ = @import("app/blackhole_corpus_test.zig");
    _ = @import("app/blackhole_settings_session_test.zig");
    _ = @import("app/blackhole_settings_test.zig");
    _ = @import("core/tools/plugins/blackhole_export_test.zig");
    _ = @import("modes/tui/blackhole_changelog_test.zig");
    _ = @import("modes/tui/blackhole_settings_ui_test.zig");
    _ = @import("app/watchdog_owner.zig");
    _ = @import("test/watchdog_compaction_test.zig");
    _ = @import("test/agent_lifecycle_test.zig");
    _ = @import("core/tools/plugins/web_access_find_review_test.zig");
    _ = @import("core/tools/plugins/web_access_initial_page_test.zig");
    _ = @import("core/tools/plugins/web_access_wtf8_test.zig");
    _ = @import("core/tools/plugins/web_access_page_query_test.zig");
    // Every file under `src/` that declares a test is imported from a test root.
    _ = @import("test/orphan_guard.zig");
    // No call under `src/` discards a failed lock (P3).
    _ = @import("test/lock_guard.zig");
    // The files the guard found that no root imported: their tests had never run.
    _ = @import("core/session/pi_json_test.zig");
    _ = @import("core/session/pi_interop_fix_test.zig");
    _ = @import("core/session/c06_thinking_history_test.zig");
    _ = @import("core/session/c06_selected_thinking_test.zig");
    _ = @import("core/providers/c06_thinking_history_test.zig");
    _ = @import("core/c06_live_thinking_history_test.zig");
    _ = @import("core/tool_text_boundaries_test.zig");
    _ = @import("core/tool_read_admission_test.zig");
    _ = @import("core/tool_read_fallback_test.zig");
    _ = @import("test/hub_transport.zig");
    _ = @import("test/hub_results.zig");
    _ = @import("test/hub_handler.zig");
    _ = @import("test/hub_workflows.zig");
    _ = @import("app/activity_startup.zig");
    // Only `main.zig` imports it, and the test binary built from `main.zig` runs no test.
    _ = @import("app.zig");
    _ = @import("app/command_alloc.zig");
}
