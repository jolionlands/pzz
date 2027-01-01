//! CLI entry: parse args, load config, select mode.
const std = @import("std");
const hubnames = @import("../core/names.zig");
const session_cmd = @import("session_cmd.zig");
const alloc_layout = @import("../core/testutil/alloc_layout.zig");
const no_grow = @import("../core/no_grow.zig");

comptime {
    if (@import("builtin").is_test) {
        _ = session_cmd;
        _ = alloc_layout;
    }
}
const iog = @import("iog");
const Args = @import("args.zig");
const auth_cmd = @import("auth_cmd.zig");
const auth_resolver = @import("auth_resolver.zig");
const config = @import("config.zig");
const pi_profile = @import("pi_profile.zig");
const pi_agent_dir = @import("pi_agent_dir.zig");
const pi_provider_retry = @import("pi_provider_retry.zig");
const pi_retry_settings = @import("pi_retry_settings.zig");
const QueueModes = @import("pi_queue_modes.zig").Modes;
const pi_image_settings = @import("pi_image_settings.zig");
const pi_mode = @import("pi_mode.zig");
const permission = @import("../core/permission.zig");
const pi_context = @import("../core/pi_context.zig");
const mcp_tool = @import("../core/tools/mcp_tool.zig");
const profile_startup = @import("profile_startup.zig");
const tool_surface = @import("tool_surface.zig");
const plugin_enable = @import("plugin_enable.zig");
const hub_startup = @import("hub_startup.zig");
const hub_catalog = @import("hub_catalog.zig");
const envz = @import("../env.zig");
const list_models = @import("list_models.zig");
const pi_builtin_catalog = @import("pi_builtin_catalog.zig");
const mcp_cmd = @import("mcp_cmd.zig");
const report = @import("report.zig");
const runtime = @import("runtime.zig");
const offline_rules = @import("offline.zig");
const package_store = @import("package.zig");
const core_models = @import("../core/providers/models.zig");
const models_json = @import("../core/providers/models_json.zig");
const ext_providers = @import("../core/providers/pi_ext_providers.zig");
const core = @import("../core.zig");
const session_export = @import("session_export.zig");
const prompt_template = @import("prompt_template.zig");
const tui_theme = @import("../modes/tui/theme.zig");
const build_options = @import("build_options");

pub const version = build_options.version;
pub const git_hash = build_options.git_hash;
/// What the hub is told about this harness: the version and, after a plus sign, the
/// build (`0.1.8+77dbc86`). The version alone is the same for every build of a release, and the
/// hub's records are where a build that fails has to be told from one that works.
pub const harness_version = version ++ "+" ++ git_hash;
pub const build_id = build_options.build_id;
pub const changelog = build_options.changelog;

/// Refusals raised by the offline switch (`--offline`, `PI_OFFLINE`, `PZ_OFFLINE`).
pub const OfflineError = error{ InvalidOfflineEnv, OfflineUpgradeRefused, OfflineSyslogConflict };

/// Refusal raised by D-12's opt-out switch when `PZ_NATIVE` is not a boolean.
pub const NativeModeError = error{InvalidNativeEnv};

pub const ParseError = Args.ParseError || config.Err || auth_cmd.Error || OfflineError || NativeModeError || profile_startup.Error || hub_startup.Error || core.mcp.loader.ProfileError || SelectedListModelsError || PromptFileError || ThemePrepareError || pi_context.DocsError || pi_provider_retry.Error || pi_retry_settings.Error || pi_mode.ToolError || error{
    /// A theme file that was named with `--theme` does not parse.
    InvalidThemeFile,
    /// A prompt template that was named with `--prompt-template` does not
    /// parse. A `--pi-profile` run reports it as a warning instead, the way
    /// Pi 1.4.0 does.
    InvalidTemplateFile,
    /// The theme name does not name a theme this build knows.
    UnknownTheme,
    /// An `@file` argument was given in RPC mode. The RPC protocol has no
    /// way to carry a file, so it is refused.
    FileArgInRpcMode,
    /// A message or an `@file` in ACP mode: the client sends the prompts.
    PromptInAcpMode,
    /// A flag that picks or makes the one session or folder of a run. An ACP client starts the
    /// sessions, each in the folder it names.
    SessionFlagInAcpMode,
    /// A relative path in ACP mode: a session works in another folder than the one pz was
    /// started in, where the same path is another file.
    RelativePathInAcpMode,
    /// pi's `httpProxy` is not a URL pz can use as a proxy.
    InvalidProxyUrl,
    /// Native account/package management does not target an imported profile.
    UnsupportedProfileCommand,
    InvalidLaunchDirectory,
};

/// The thinking level of the run.
///
/// `--thinking` and `--model provider/id:level` are the decision of the
/// command line. pi's `defaultThinkingLevel` is the default, so it applies
/// only when the command line names no level.
fn effectiveThinking(parsed: *const Args.Parsed, cfg: *const config.Config) Args.ThinkingLevel {
    if (parsed.thinking_set) return parsed.thinking;
    return cfg.thinking orelse parsed.thinking;
}

/// The run calls a Hub model: its provider is `hub`, the one case in
/// which `profileHubModel` reads the run's own model as the Hub
/// selection. A catalog that lacks it is then the run's problem, not a detail
/// of the smart route. Any other provider calls no Hub model, whatever its
/// model is named.
pub fn runCallsHub(provider: []const u8, model: []const u8) bool {
    _ = model;
    return hubnames.isHub(provider);
}

fn profileHubModel(provider: []const u8, configured: []const u8, profile_default: ?[]const u8) []const u8 {
    const model = if (hubnames.isHub(provider)) configured else profile_default orelse hubnames.real("hub-auto");
    if (std.mem.eql(u8, model, config.model_default)) return hubnames.real("hub-auto");
    return if (std.mem.startsWith(u8, model, hubnames.real("hub/"))) model[hubnames.real("hub/").len..] else model;
}

test "B5-CALLS a run calls Hub exactly when profileHubModel reads its own model" {
    // The two agree: `required` (one bounded fetch, a named miss) is for the
    // model the load checks, and no other run reaches the hub for it.
    try std.testing.expect(runCallsHub("hub", "hub01/qwen4-35b-a3b"));
    try std.testing.expectEqualStrings("hub01/qwen4-35b-a3b", profileHubModel("hub", "hub01/qwen4-35b-a3b", "other"));
    try std.testing.expectEqualStrings("hub01/qwen4-35b-a3b", profileHubModel("hub", "hub/hub01/qwen4-35b-a3b", null));
    // Another provider: the load checks the profile's default, not the run's
    // model, so the run does not call Hub even with a `hub/` name.
    try std.testing.expect(!runCallsHub("anthropic", "claude-sonnet-4-5"));
    try std.testing.expect(!runCallsHub("anthropic", "hub/hub01/qwen4-35b-a3b"));
    try std.testing.expectEqualStrings("deepseek-v4.1-flash", profileHubModel("anthropic", "hub/hub01/qwen4-35b-a3b", "deepseek-v4.1-flash"));
}

fn validateSelectedProfileCommand(parsed: *const Args.Parsed) error{UnsupportedProfileCommand}!void {
    // Only a profile the user named switches pz's own management commands off.
    // D-12's default (Pi's agent directory) is a Pi-profile run, but the user
    // did not ask for a profile's world: `pz install`, `pz auth` and `pz update`
    // keep working exactly as they did before there was a default.
    if (!parsed.pi_profile_explicit) return;
    // `mcp` is not refused: P-47's `pz --pi-profile <dir> mcp add|remove|list|
    // login|logout` works *on* the profile, which stands in for pi's agent
    // directory. Every other management command still refuses, because it
    // would read or write pz's own stores beside the profile's.
    if (parsed.auth_at != null or parsed.install_at != null or
        parsed.remove_at != null or parsed.list_at != null or parsed.config_at != null or
        parsed.update_at != null or parsed.session_at != null or parsed.show_upgrade)
        return error.UnsupportedProfileCommand;
}

test "selected profile command isolation refuses management commands before default stores are accessed" {
    for ([_][]const u8{ "auth", "install", "remove", "list", "config", "update", "session", "--upgrade" }) |action| {
        const parsed = try Args.parse(&.{ "--pi-profile", "C:/pz-selected-fixture", action });
        try std.testing.expectError(error.UnsupportedProfileCommand, validateSelectedProfileCommand(&parsed));
    }
    // `pz --pi-profile <dir> mcp ...` is the one management command that
    // targets the profile on purpose (P-47).
    for ([_][]const u8{ "mcp", "--print", "--list-models", "--inspect-pi-profile" }) |action| {
        const parsed = if (std.mem.eql(u8, action, "--print"))
            try Args.parse(&.{ "--pi-profile", "C:/pz-selected-fixture", action, "fixture" })
        else
            try Args.parse(&.{ "--pi-profile", "C:/pz-selected-fixture", action });
        try validateSelectedProfileCommand(&parsed);
    }
    const native = try Args.parse(&.{"auth"});
    try validateSelectedProfileCommand(&native);
}

test "selected profile Hub model preparation uses the smart route when no default is configured" {
    const alloc = std.testing.allocator;
    const summary = try std.fmt.allocPrint(alloc, "{s}|{s}|{s}", .{
        profileHubModel("openai", "unrelated", null),
        profileHubModel("openai", "unrelated", "hub/deepseek/chosen"),
        profileHubModel("hub", "hub/deepseek/native", "ignored"),
    });
    defer alloc.free(summary);
    try (@import("ohsnap"){}).snap(@src(),
        \\[]u8
        \\  "hub-auto|deepseek/chosen|deepseek/native"
    ).expectEqual(summary);
}

/// The built-in tools of the run.
///
/// `--tools`/`--no-tools` is a strict choice and wins. pi's `defaultTools`
/// names the tools of the run when the command line names none. `-xt`
/// removes tools from either set, and `--no-builtin-tools` empties it.
fn effectiveToolMask(parsed: *const Args.Parsed, cfg: *const config.Config) u16 {
    var mask = if (parsed.tools_set)
        parsed.tool_mask
    else if (cfg.default_tool_mask) |configured|
        configured
    else
        parsed.tool_mask;
    mask &= ~parsed.exclude_mask;
    if (parsed.no_builtin_tools) mask = 0;
    return mask;
}

/// The built-in model ids `pz --list-models` prints, in registry order.
///
/// The canonical table is `registry` in `core/providers/models.zig`, declared
/// private there, so the ids are named here and each one is resolved through
/// `core_models.findModel` when the rows are built: the provider column and the
/// id printed are the registry's own, and an id the registry has dropped is a
/// hard error rather than a row that pretends to exist. Once models.zig:19 is
/// `pub`, delete this list and read `registry` directly.
///
/// The table carries no display name, so rows are built with an empty `name`
/// and the renderer drops the NAME column.
const builtin_model_ids = [_][]const u8{
    "claude-opus-4",
    "claude-sonnet-4",
    "claude-haiku-3",
    "claude-3-5-sonnet",
    "claude-3-5-haiku",
    "gpt-4o",
    "gpt-4o-mini",
    "gpt-4-turbo",
    "o1",
    "o1-mini",
    "o1-pro",
    "o3",
    "o3-mini",
    "o4-mini",
};

/// Blank backing store for `Run.extensions`; `-e` entries are written into it.
fn blankExtensions() [Args.max_extensions][]const u8 {
    const blank: []const u8 = "";
    var out: [Args.max_extensions][]const u8 = undefined;
    for (&out) |*slot| slot.* = blank;
    return out;
}

/// Blank backing store for `Run.file_args` and `Run.messages`.
fn blankPaths() [Args.max_paths][]const u8 {
    const blank: []const u8 = "";
    var out: [Args.max_paths][]const u8 = undefined;
    for (&out) |*slot| slot.* = blank;
    return out;
}

pub const ProjectSwitch = struct {
    alloc: std.mem.Allocator,
    pending: ?Target = null,
    /// The permission mode the person last picked with the key, in any project
    /// of this process. Null when nobody used it.
    picked_mode: ?permission.Mode = null,

    pub const Session = union(enum) { fresh, saved: []const u8 };

    pub const Target = struct {
        dir: std.Io.Dir,
        session: Session,

        pub fn deinit(self: Target, alloc: std.mem.Allocator) void {
            self.dir.close(iog.get());
            if (self.session == .saved) alloc.free(self.session.saved);
        }
    };

    pub fn request(self: *ProjectSwitch, project: []const u8, session: Session, relative_base: ?[]const u8) !void {
        if (self.pending != null) return error.ProjectSwitchPending;
        if (!std.fs.path.isAbsolute(project)) return error.InvalidProjectPath;
        const dir = try std.Io.Dir.openDirAbsolute(iog.get(), project, .{});
        errdefer dir.close(iog.get());
        // Check the open destination before leaving. Relative CLI resources
        // belong to the parse directory, even after --worktree changed cwd.
        if (relative_base) |base| {
            const actual = try iog.realpathAlloc(self.alloc, dir, ".");
            defer self.alloc.free(actual);
            if (!std.mem.eql(u8, base, actual)) return error.RelativeResourceDirectory;
        }
        const owned: Session = switch (session) {
            .fresh => .fresh,
            .saved => |path| saved: {
                if (!std.fs.path.isAbsolute(path) or !std.mem.endsWith(u8, path, ".jsonl")) return error.InvalidSessionPath;
                const file = try iog.openFileAbsolute(path, .{});
                defer file.close(iog.get());
                if ((try file.stat(iog.get())).kind != .file) return error.InvalidSessionPath;
                break :saved .{ .saved = try self.alloc.dupe(u8, path) };
            },
        };
        self.pending = .{ .dir = dir, .session = owned };
    }

    /// The mode a project starts in: what its flag and settings say, but never
    /// more than the person picked before. Raising it again takes the key.
    pub fn startMode(self: *const ProjectSwitch, configured: permission.Mode) permission.Mode {
        return permission.childMode(self.picked_mode orelse .full, configured);
    }

    pub fn take(self: *ProjectSwitch) ?Target {
        const next = self.pending;
        self.pending = null;
        return next;
    }
};

pub const Run = struct {
    project_switch: ?*ProjectSwitch = null,
    new_from_center: bool = false,
    relative_resource_base: ?[]const u8 = null,
    mode: Args.Mode,
    prompt: ?[]const u8,
    /// True when `prompt` is a copy this run owns, rather than a slice of
    /// argv.
    prompt_owned: bool = false,
    cfg: config.Config,
    /// `--no-config`: no settings file was read, so this run has no configured
    /// provider and therefore no stored credential to refresh or repair.
    no_config: bool = false,
    /// Owns the selected profile and every borrowed resource origin.
    profile: ?pi_profile.Profile = null,
    /// Pi's agent-level auto-retry settings; defaults when no profile is selected (unused then).
    pi_retry: core.loop.PiRetry = .{},
    pi_queue_modes: QueueModes = .{},
    /// Pi's `settings.compaction`; defaults when no profile is selected (unused then).
    pi_compaction: @import("../core/session/pi_compaction.zig").Settings = .{},
    /// Pi's `settings.images.autoResize` (`core/settings-manager.js`
    /// `getImageAutoResize`, default true): whether a prompt picture is resized
    /// before it is sent. Read in a Pi-profile run only.
    pi_image_auto_resize: bool = true,
    /// Prepared without spawning. Owns the selected MCP source documents.
    prepared_mcp: ?core.mcp.loader.Discovery = null,
    /// One metadata snapshot; credentials remain unresolved until construction.
    prepared_hub: ?*hub_startup.State = null,
    hub_context: ?[]const u8 = null,
    /// Command-line choices take precedence over restored session state.
    model_set: bool = false,
    provider_set: bool = false,
    thinking_set: bool = false,
    home: ?[]const u8 = null,
    /// Borrowed process.env.HOME; personal skills do not use os.homedir first.
    raw_home: ?[]const u8 = null,
    tmp_dir: []const u8 = config.Env.tmp_dir_default,
    state_dir: ?[]const u8 = null,
    xdg_state_home: ?[]const u8 = null,
    session: Args.SessionSel = .auto,
    no_session: bool = false,
    /// The built-in tools this run may use. The `-xt`/`--exclude-tools`
    /// exclusion is already applied: this is the effective mask, not the
    /// requested one.
    tool_mask: u16 = @import("../core.zig").tools.builtin.mask_all,
    /// `--no-builtin-tools`: the built-in tools are off. Tools that are not
    /// built in are not in the mask and stay available.
    no_builtin_tools: bool = false,
    /// `--no-tools`: every tool is off, built in or not.
    no_tools: bool = false,
    plan: bool = false,
    /// The tools this run may never use.
    ///
    /// This is the command line's decision, and it is a ceiling: a control
    /// command that sets the tool set during the run may narrow the set
    /// further, but it may not hand back a tool the command line took away.
    tool_ceiling: u16 = @import("../core.zig").tools.builtin.mask_all,
    /// Repeatable `-e`/`--extension` paths: MCP server definitions to load.
    /// The paths borrow the argument vector; the array is a copy of the
    /// parsed one.
    extensions: [Args.max_extensions][]const u8 = blankExtensions(),
    extension_count: usize = 0,
    /// `--no-extensions`: no MCP server is loaded at all.
    no_extensions: bool = false,
    /// `--no-mcp`: Pi's built-in MCP extension is off. No configured server
    /// connects; pz's own Hub HTTP route is not a configured server and
    /// still starts, because the extension's tools live there.
    no_mcp: bool = false,
    /// `--tools` named the tool set: no plugin tool is among the names.
    tools_set: bool = false,
    thinking: Args.ThinkingLevel = .adaptive,
    /// The print-mode metadata block. It is `--print-metadata` now; pi's
    /// `--verbose` means "force verbose startup" and is `verbose_startup`.
    verbose: bool = false,
    /// `--verbose`: force verbose startup (pi's meaning). The runtime reads
    /// it: it overrides the `quietStartup` setting, so the startup panel is
    /// printed even when the setting asks for a quiet startup.
    verbose_startup: bool = false,
    /// True when the run is offline: no network except the model endpoint.
    offline: bool = false,
    /// `--file-catalog`: the run's Hub catalog is the hub's file only, as
    /// Pi's extension reads it: no cache, no live fetch, no background
    /// refresh.
    file_catalog: bool = false,
    /// True when the run shows the terminal's own cursor instead of pi's drawn
    /// one: pi's `showHardwareCursor` setting, or `PI_HARDWARE_CURSOR=1`
    /// (`core/settings-manager.js:1089-1091`, resolved by
    /// `config.showHardwareCursorOf`). Read by the runtime for a Pi-profile
    /// `--tui-mode regular` run, whose renderer is the one with a fake cursor.
    show_hardware_cursor: bool = false,
    system_prompt: ?[]const u8 = null,
    /// The `--append-system-prompt` values, resolved (a path is read as a
    /// file) and joined.
    append_system_prompt: ?[]const u8 = null,
    /// True when `append_system_prompt` is a copy this run owns.
    append_system_prompt_owned: bool = false,
    max_turns: u16 = 0,
    /// `--session-id <id>`: an exact project session id, created when missing.
    session_id: ?[]const u8 = null,
    /// `--fork <path|id>`: the session to fork into a new one.
    fork: ?[]const u8 = null,
    /// `--name`: the session display name.
    session_name: ?[]const u8 = null,
    /// `--no-context-files`: AGENTS.md/CLAUDE.md discovery is off.
    no_context_files: bool = false,
    /// `--tools` and `--exclude-tools` exactly as given. A Pi profile run reads them with Pi's
    /// rules (names pz has no built-in for are allowed there); `tool_mask` is pz's reading.
    tools_raw: ?[]const u8 = null,
    exclude_tools_raw: ?[]const u8 = null,
    /// The `--append-system-prompt` values, one per occurrence (the strings borrow argv). A Pi
    /// profile run reads files and joins the texts itself, at startup and on `/reload`.
    append_system_prompts: []const []const u8 = &.{},
    /// `PI_PACKAGE_DIR` and `APPDATA`: where a Pi profile run finds the installed Pi package.
    pi_package_dir: ?[]const u8 = null,
    appdata: ?[]const u8 = null,
    /// `--tui-mode`: null when the command line does not name a layout. A
    /// Pi-profile run then follows pi's `tuiMode` setting (IR-8).
    tui_mode: ?Args.TuiMode = null,
    /// The per-run project trust decision. Null means undecided, and an
    /// undecided project is not trusted.
    approve: ?bool = null,
    /// Owned descriptors for `--skill <path>`; strings borrow argv.
    skill_paths: []const []const u8 = &.{},
    /// `--no-skills`.
    no_skills: bool = false,
    /// Owned descriptors for `--prompt-template <path>`; strings borrow argv.
    prompt_template_paths: []const []const u8 = &.{},
    /// `--no-prompt-templates`.
    no_prompt_templates: bool = false,
    /// Owned descriptors for `--theme <path>`; strings borrow argv.
    theme_paths: []const []const u8 = &.{},
    /// `--use-theme <name>`.
    use_theme: ?[]const u8 = null,
    /// `--no-themes`.
    no_themes: bool = false,
    /// `--private`.
    private: bool = false,
    /// `--worktree <name>`: the pz worktree the run starts in (P27). The
    /// runtime enters it before anything snapshots the cwd.
    worktree: ?[]const u8 = null,
    /// `--preset <name>`: the model preset the run starts on (P18, the owner's
    /// `pi-spark` package). The name is one of the presets the profile's
    /// `spark.json` defines.
    preset: ?[]const u8 = null,
    /// The prompt templates of this run, ready to be exposed as slash
    /// commands.
    prompt_templates: []prompt_template.Template = &.{},
    /// The problems the template load met. Pi prints them under
    /// `[Prompt conflicts]` at startup; a broken template never fails the run.
    prompt_template_diagnostics: []prompt_template.Diagnostic = &.{},

    /// The `@file` arguments of the command line, without the `@`. Their
    /// content goes into the message, not their path.
    file_args: [Args.max_paths][]const u8 = blankPaths(),
    file_arg_count: usize = 0,
    /// The positional messages of the command line, in the order they were
    /// given. The first one is the prompt of the run.
    messages: [Args.max_paths][]const u8 = blankPaths(),
    message_count: usize = 0,
    /// The piped stdin, when there is one.
    stdin_text: ?[]const u8 = null,
    /// True when `stdin_text` is a copy this run owns.
    stdin_text_owned: bool = false,
    /// The run has one message (`takesOneMessage`): the prompt, the piped
    /// stdin and the `@file` arguments. Nothing reads stdin after that.
    one_message: bool = false,

    /// Pi warns on stderr when `--session-id` names a session it cannot find and no other session flag
    /// decided the session first (main.js `createSessionManager`, after fork, session, resume, continue;
    /// `--no-session` returns before). The caller adds the "does not exist" half.
    pub fn warnsMissingSessionId(self: *const Run) bool {
        return self.profile != null and !self.no_session and self.session_id != null and
            self.fork == null and self.session == .auto;
    }

    /// Whether a print/json run stays off disk. Pi creates and persists a session for every run
    /// unless `--no-session` (main.js `createSessionManager`), so a Pi profile run never does;
    /// native headless runs stay off disk unless a session flag asks for one.
    pub fn headlessUnpersisted(self: *const Run) bool {
        return self.profile == null and self.session == .auto and self.session_id == null and
            self.fork == null and core.policy.SessionPersist.forMode(self.mode) == .off;
    }

    /// The `@file` arguments, without the `@`.
    pub fn fileArgSlice(self: *const Run) []const []const u8 {
        return self.file_args[0..self.file_arg_count];
    }

    /// The positional messages, in the order they were given.
    pub fn messageSlice(self: *const Run) []const []const u8 {
        return self.messages[0..self.message_count];
    }

    /// The `-e`/`--extension` paths, in the order they were given.
    ///
    /// The pointer receiver matters: the `Run` struct is large, and a
    /// by-value receiver would hand back a slice into a copy that is gone by
    /// the time the caller reads it.
    pub fn extensionSlice(self: *const Run) []const []const u8 {
        return self.extensions[0..self.extension_count];
    }
};

pub const Command = union(enum) {
    help: []const u8,
    version: []const u8,
    changelog: []const u8,
    upgrade,
    /// `--export <session file> [output.html]`: render the session as HTML
    /// and leave.
    export_session: session_export.Request,
    inspect_profile: []u8,
    list_models: []u8,
    /// `--mode acp`: pz is an ACP agent (`app/acp.zig`). Its settings are read by each session,
    /// in the session's own folder.
    acp: AcpAgent,
    run: Run,

    pub const AcpAgent = struct {
        /// A prompt may hold pictures: as in rpc mode, only a run with a Pi profile takes them.
        images: bool,
    };

    pub fn deinit(self: *Command, alloc: std.mem.Allocator) void {
        switch (self.*) {
            .run => |*run| {
                if (run.relative_resource_base) |base| alloc.free(base);
                if (run.prompt_owned) {
                    if (run.prompt) |p| alloc.free(p);
                }
                if (run.append_system_prompt_owned) {
                    if (run.append_system_prompt) |p| alloc.free(p);
                }
                if (run.stdin_text_owned) {
                    if (run.stdin_text) |p| alloc.free(p);
                }
                if (run.prompt_templates.len > 0) {
                    prompt_template.freeTemplates(alloc, run.prompt_templates);
                }
                if (run.prompt_template_diagnostics.len > 0) {
                    prompt_template.freeDiagnostics(alloc, run.prompt_template_diagnostics);
                }
                alloc.free(run.skill_paths);
                alloc.free(run.append_system_prompts);
                alloc.free(run.prompt_template_paths);
                alloc.free(run.theme_paths);
                run.cfg.deinit(alloc);
                if (run.prepared_mcp) |*found| found.deinit();
                if (run.prepared_hub) |state| {
                    state.deinit();
                    alloc.destroy(state);
                }
                if (run.profile) |*profile| profile.deinit();
            },
            .inspect_profile, .list_models => |text| alloc.free(text),
            else => {}, // .help, .version, .changelog, .upgrade, .export_session have no owned resources
        }
        self.* = undefined;
    }
};

/// The Pi agent directory a plain `pz` starts in Pi mode with (D-12), or null
/// when the run is a native one.
///
/// The selection order is the owner's: `--pi-profile` (read by the parser, not
/// here) wins; `--native` or `PZ_NATIVE=1` opts out; otherwise Pi's agent
/// directory — `PI_CODING_AGENT_DIR` or `<home>/.pi/agent` — when it exists.
/// A directory that is not there leaves the run native, with no message: a
/// machine that never ran `pi` keeps exactly the run it had.
fn defaultPiProfileDir(alloc: std.mem.Allocator, env: config.Env, argv: []const []const u8) ParseError!?[]u8 {
    if (Args.nativeFlagRequested(argv)) return null;
    if (try pi_agent_dir.nativeFromEnv(env)) return null;
    const resolved = try pi_agent_dir.resolve(alloc, env, @import("builtin").os.tag == .windows) orelse return null;
    if (pi_agent_dir.isDirectory(resolved)) return resolved;
    alloc.free(resolved);
    return null;
}

pub fn parse(
    alloc: std.mem.Allocator,
    dir: std.Io.Dir,
    argv: []const []const u8,
    env_in: config.Env,
) ParseError!Command {
    return parseForProject(alloc, dir, argv, env_in, null, null);
}

fn canSwitchProject(parsed: *const Args.Parsed, env: config.Env) bool {
    // Relative resource arguments have a meaning in the directory where the
    // user invoked pz. Reading the same spelling in a new project could load
    // a different profile, extension, credential context or prompt file.
    const config_path = switch (parsed.cfg) {
        .path => |path| path,
        else => null,
    };
    for ([_]?[]const u8{ config_path, parsed.pi_profile, parsed.hub_context, parsed.session_dir, env.session_dir, if (parsed.pi_profile != null) env.pi_package_dir else null }) |maybe_path| {
        if (maybe_path) |path| if (!std.fs.path.isAbsolute(path)) return false;
    }
    for ([_][]const []const u8{ parsed.extensionSlice(), parsed.skillPathSlice(), parsed.promptTemplatePathSlice(), parsed.themePathSlice(), parsed.appendSystemPromptSlice() }) |paths| {
        for (paths) |path| if (!std.fs.path.isAbsolute(path)) return false;
    }
    return true;
}

/// What an ACP agent cannot be started with. The session processes get the same command line, so
/// a flag that is refused here never reaches one.
fn checkAcpArgs(parsed: *const Args.Parsed, dir: std.Io.Dir, env: config.Env) ParseError!void {
    if (parsed.prompt != null or parsed.post_arg_count != 0 or parsed.fileArgSlice().len != 0) return error.PromptInAcpMode;
    if (parsed.session != .auto or parsed.session_id != null or parsed.fork != null or parsed.worktree != null) return error.SessionFlagInAcpMode;
    // These two take a text as well as a file. Only a text that names a file here is a path.
    for (parsed.appendSystemPromptSlice()) |value| try checkAcpText(value, dir);
    if (parsed.system_prompt) |value| try checkAcpText(value, dir);
    var paths = parsed.*;
    paths.append_system_prompt_count = 0;
    if (!canSwitchProject(&paths, env)) return error.RelativePathInAcpMode;
}

fn checkAcpText(value: []const u8, dir: std.Io.Dir) ParseError!void {
    if (std.fs.path.isAbsolute(value)) return;
    // A text that is no path, for example one with a line break, names no file.
    iog.access(dir, value) catch return;
    return error.RelativePathInAcpMode;
}

fn applyProjectSession(parsed: *Args.Parsed, session: ProjectSwitch.Session) void {
    parsed.mode = .tui;
    parsed.mode_set = true;
    parsed.mode_flag = .tui;
    parsed.session = switch (session) {
        .fresh => .auto,
        .saved => |file| .{ .explicit = file },
    };
    parsed.saw_session = session == .saved;
    parsed.saw_continue = false;
    parsed.saw_resume = false;
    parsed.session_id = null;
    parsed.session_name = null;
    parsed.fork = null;
    parsed.worktree = null;
    parsed.prompt = null;
    parsed.prompt_flag = null;
    parsed.message_count = 0;
    parsed.post_arg_count = 0;
    parsed.file_arg_count = 0;
    if (parsed.approve == true) parsed.approve = null;
}

test "project switch owns the file and checks the destination before leaving" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const project = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(project);
    const file = try std.fs.path.join(alloc, &.{ project, "saved.jsonl" });
    defer alloc.free(file);
    const missing = try std.fs.path.join(alloc, &.{ project, "missing" });
    defer alloc.free(missing);
    var switcher: ProjectSwitch = .{ .alloc = alloc };
    try std.testing.expectError(error.FileNotFound, switcher.request(missing, .{ .saved = file }, null));
    try std.testing.expectError(error.FileNotFound, switcher.request(project, .{ .saved = file }, null));
    try std.testing.expect(switcher.take() == null);
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "saved.jsonl", .data = "{}\n" });
    try switcher.request(project, .{ .saved = file }, null);
    const taken = switcher.take().?;
    defer taken.deinit(alloc);
    try std.testing.expectEqualStrings(file, taken.session.saved);
    try std.testing.expect(file.ptr != taken.session.saved.ptr);
    try std.testing.expect(switcher.take() == null);
    try std.testing.expectError(error.FileNotFound, switcher.request(missing, .fresh, null));
    try switcher.request(project, .fresh, null);
    try std.testing.expectError(error.ProjectSwitchPending, switcher.request(project, .fresh, null));
    const fresh = switcher.take().?;
    defer fresh.deinit(alloc);
    try std.testing.expect(fresh.session == .fresh);
}

test "project switch keeps POSIX backslashes distinct in relative resource directories" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try iog.makePath(tmp.dir, "a/b");
    try tmp.dir.createDir(iog.get(), "a\\b", .default_dir);
    const base = try iog.realpathAlloc(alloc, tmp.dir, "a/b");
    defer alloc.free(base);
    const other = try iog.realpathAlloc(alloc, tmp.dir, "a\\b");
    defer alloc.free(other);
    var switcher: ProjectSwitch = .{ .alloc = alloc };
    try std.testing.expectError(error.RelativeResourceDirectory, switcher.request(other, .fresh, base));
    try std.testing.expect(switcher.take() == null);
}

test "project switch reloads project settings and skips the original startup actions" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try iog.makePath(tmp.dir, ".pz");
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = ".pz/settings.json", .data = "{\"model\":\"destination-model\"}" });
    const project = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(project);
    const saved = try std.fs.path.join(alloc, &.{ project, "saved.jsonl" });
    defer alloc.free(saved);
    var switcher: ProjectSwitch = .{ .alloc = alloc };
    try core.providers.http_client.setRunProxy("http://127.0.0.1:1");
    defer core.providers.http_client.clearRunProxy();
    var cmd = try parseForProject(alloc, tmp.dir, &.{
        "--native", "--mode", "tui", "--no-mcp", "--no-tools", "--approve", "--worktree", "old-tree",
        "--fork", "old-session", "--name", "old-name", "@missing-after-switch", "/quit",
    }, .{}, &switcher, .{ .saved = saved });
    defer cmd.deinit(alloc);
    const run = cmd.run;
    try std.testing.expect(!core.providers.http_client.hasRunProxy());
    try std.testing.expect(run.project_switch == &switcher);
    try std.testing.expect(run.no_mcp and run.no_tools);
    try std.testing.expect(run.approve == null and run.worktree == null and run.fork == null and run.session_name == null);
    try std.testing.expect(run.prompt == null and run.message_count == 0 and run.file_arg_count == 0);
    try std.testing.expectEqualStrings("destination-model", run.cfg.model);
    try std.testing.expectEqualStrings(saved, run.session.explicit);
    var restricted = try Args.parse(&.{ "--native", "--no-approve", "--session-id", "original" });
    applyProjectSession(&restricted, .{ .saved = saved });
    try std.testing.expect(restricted.approve == false and restricted.session_id == null);
    const relative = try Args.parse(&.{ "--native", "--config", "old/project.json" });
    try std.testing.expect(!canSwitchProject(&relative, .{}));
    const private = try Args.parse(&.{ "--native", "--no-session" });
    try std.testing.expect(canSwitchProject(&private, .{}));

    // Creating a session from an invocation with an explicit saved file starts
    // a new ID and does not repeat the original prompt or session name.
    var fresh = try parseForProject(alloc, tmp.dir, &.{
        "--native", "--mode", "tui", "--no-mcp", "--session-dir", "relative-store", "--session", saved, "--name", "previous", "/quit",
    }, .{}, &switcher, .fresh);
    defer fresh.deinit(alloc);
    try std.testing.expect(fresh.run.session == .auto);
    try std.testing.expect(fresh.run.new_from_center and !run.new_from_center);
    try std.testing.expect(run.relative_resource_base == null);
    try std.testing.expectEqualStrings(project, fresh.run.relative_resource_base.?);
    try tmp.dir.createDir(iog.get(), "worktree", .default_dir);
    const worktree = try iog.realpathAlloc(alloc, tmp.dir, "worktree");
    defer alloc.free(worktree);
    try std.testing.expectError(error.RelativeResourceDirectory, switcher.request(worktree, .fresh, fresh.run.relative_resource_base));
    try std.testing.expect(switcher.take() == null);
    try switcher.request(project, .fresh, fresh.run.relative_resource_base);
    switcher.take().?.deinit(alloc);
    try std.testing.expect(fresh.run.session_name == null and fresh.run.prompt == null and fresh.run.message_count == 0);
    try std.testing.expectEqualStrings("destination-model", fresh.run.cfg.model);
}

pub fn parseForProject(
    alloc: std.mem.Allocator,
    dir: std.Io.Dir,
    argv: []const []const u8,
    env_in: config.Env,
    project_switch: ?*ProjectSwitch,
    selection: ?ProjectSwitch.Session,
) ParseError!Command {
    // D-12 (owner, 11-02): plain `pz` starts in Pi mode with Pi's own agent
    // directory, so pz is a drop-in for `pi`. The directory is resolved before
    // the command line is parsed because the parser's Pi rules — the session
    // flag precedence, Pi's `--tools` names, its `--tui-mode` diagnostic —
    // depend on whether a profile is selected.
    const default_profile = try defaultPiProfileDir(alloc, env_in, argv);
    defer if (default_profile) |resolved| alloc.free(resolved);
    var detail: Args.Detail = .{};
    var parsed = Args.parseWithDetailDefaults(argv, &detail, .{ .pi_profile = default_profile }) catch |err| {
        // pz auth owns stdout. A parse error in an argv that names `auth` goes to
        // stderr, so a script's KEY=$(pz ...) never captures the error text.
        if (mentionsAuth(argv)) exitWithParseError(alloc, err);
        // An option pz does not know is named in the message: a user who
        // mistyped one has to learn which.
        if (err == error.UnknownArg) {
            if (detail.unknown_arg) |token| exitWithUnknownOption(alloc, token);
        }
        return err;
    };
    // Pi v1.4.0 `main.js:493-500`: the parser's diagnostics are printed on stderr before
    // --version, --export, --help or any mode decision, as `Error: <message>` or
    // `Warning: <message>`; the run exits 1 only when one of them is an error. Only a command
    // line that selects a Pi profile records them (app/args.zig).
    if (parsed.piDiagnostics().len != 0) {
        var failed = false;
        for (parsed.piDiagnostics()) |diagnostic| {
            const prefix: []const u8 = if (diagnostic.isWarning()) "Warning: " else "Error: ";
            if (!diagnostic.isWarning()) failed = true;
            iog.stderrWrite(prefix) catch exitWithIoError("error: pz could not write the error\n");
            iog.stderrWrite(diagnostic.text()) catch exitWithIoError("error: pz could not write the error\n");
            iog.stderrWrite("\n") catch exitWithIoError("error: pz could not write the error\n");
        }
        if (failed) std.process.exit(1);
    }
    if (selection) |session| {
        // A missing httpProxy at the destination means a direct connection.
        // The previous run and all its clients have already unwound.
        core.providers.http_client.clearRunProxy();
        applyProjectSession(&parsed, session);
    }
    // Pi package/tool tilde uses homedir(); personal skills retain raw HOME separately.
    const env = env_in.forProfile(parsed.pi_profile != null);
    // The offline switch is resolved from the flag and the environment, and a
    // malformed value is refused rather than guessed at.
    const offline = try offlineRequested(parsed.offline, env);
    try validateSelectedProfileCommand(&parsed);

    // Native listings need only the model registry. A selected profile is
    // prepared below so the listing uses the same snapshot as its session.
    if (parsed.list_models and parsed.pi_profile == null) {
        const path = try config.modelsFilePath(alloc, env.home);
        defer if (path) |p| alloc.free(p);
        return .{ .list_models = try nativeModelListText(alloc, path, parsed.list_models_search) };
    }

    if (parsed.show_help) return .{ .help = help_text };
    if (parsed.show_version) return .{ .version = version_text };
    if (parsed.show_changelog) return .{ .changelog = changelog_text };
    if (parsed.show_upgrade) {
        // The self-update downloads a release. Offline it is refused, not run.
        if (offline) return error.OfflineUpgradeRefused;
        return .upgrade;
    }

    if (parsed.inspect_pi_profile) {
        var profile = try profile_startup.load(alloc, dir, parsed.pi_profile.?, env.home);
        defer profile.deinit();
        // A Pi profile run selects its tools with Pi's rules (`pi_mode.selectTools`), so the
        // plugin pass only knows which extensions are loaded.
        var resolved = try plugin_enable.resolve(alloc, &profile, plugin_enable.SysFs.fs(), .{
            .no_extensions = parsed.no_extensions,
            .offline = offline,
        });
        defer resolved.deinit();
        return .{ .inspect_profile = try inspectPiProfile(alloc, env, &parsed, &profile, &resolved) };
    }

    // `pz update` is the subcommand form of `--upgrade`. The word that
    // follows names the target: `self` updates pz, a source updates one
    // installed package, and `--models` refreshes the model catalogs.
    if (parsed.update_at) |at| {
        const rest = if (at + 1 < argv.len) argv[at + 1 ..] else argv[argv.len..];
        const opts = Args.parsePackage(.update, rest);
        if (opts.help) printPackageUsage(alloc, .update);
        if (opts.invalid_option) |bad| {
            const msg = std.fmt.allocPrint(alloc, "error: unknown option {s} for \"update\"\n", .{bad}) catch
                "error: unknown option\n";
            exitWithPackageUsage(msg);
        }
        if (opts.missing_value) |bad| {
            const msg = std.fmt.allocPrint(alloc, "error: missing value for {s}\n", .{bad}) catch
                "error: missing value\n";
            exitWithPackageUsage(msg);
        }
        if (opts.invalid_argument) |bad| {
            const msg = std.fmt.allocPrint(alloc, "error: unexpected argument {s}\n", .{bad}) catch
                "error: unexpected argument\n";
            exitWithPackageUsage(msg);
        }
        if (opts.conflicting) |bad| {
            const msg = std.fmt.allocPrint(alloc, "error: {s}\n", .{bad}) catch
                "error: conflicting options\n";
            exitWithPackageUsage(msg);
        }
        switch (opts.target) {
            .self => {
                if (offline) return error.OfflineUpgradeRefused;
                return .upgrade;
            },
            .all => {
                if (offline) return error.OfflineUpgradeRefused;
                runPackageUpdate(alloc, env, opts, null, offline);
                return .upgrade;
            },
            .extensions => |maybe_source| {
                runPackageUpdate(alloc, env, opts, maybe_source, offline);
                std.process.exit(0);
            },
            .models => {
                refreshModelCatalogAndExit(alloc, env, offline);
            },
        }
    }

    // `--export <session file> [output.html]` renders the session and leaves.
    // It needs no config, no session and no provider.
    if (parsed.export_file) |session_path| {
        return .{ .export_session = .{ .session_path = session_path, .out_path = parsed.export_out } };
    }

    // The session flags that may not be combined, and the session id rule.
    // pi refuses them, and pz refuses them the same way: the conflict is an
    // error, never a silently ignored flag.
    Args.validateSessionFlags(&parsed) catch |err| {
        // Pi's own text for a refused pair, exit status 1 (main.js:224-257).
        if (parsed.pi_profile != null) {
            var text_buf: [256]u8 = undefined;
            if (Args.piSessionConflictText(&text_buf, &parsed)) |text| {
                iog.stderrWrite(text) catch exitWithIoError("error: pz could not write the error\n");
                std.process.exit(1);
            }
        }
        return err;
    };

    if (parsed.mode_set and parsed.mode == .acp) {
        try checkAcpArgs(&parsed, dir, env);
        if (!parsed.acp_session) return .{ .acp = .{ .images = parsed.pi_profile != null } };
    }

    // `auth` owns its argv grammar. Args stops at the subcommand word, so both
    // `pz auth ...` and `pz --no-config auth ...` reach it. It reads only the
    // credential store and models.json, so it runs before any config is loaded.
    if (parsed.auth_at) |at| {
        // Auth reads no global flag. A --provider or --api-key typed before the
        // action would be silently ignored, so it is a usage error instead.
        if (parsed.provider != null or parsed.api_key != null) {
            exitWithAuthUsage("error: --provider and --api-key go after the action: pz auth print-api-key --provider <name>\n");
        }
        authAndExit(alloc, env, argv[at..]);
    }

    // `pz mcp` owns its argv grammar the same way `auth` does. It reads the
    // MCP configuration and the approval store, so it runs before any
    // provider is set up.
    if (parsed.mcp_at) |at| {
        // The slice still starts with the subcommand word; the action is
        // the token after it.
        mcpAndExit(alloc, env, parsed, argv[at + 1 ..]);
    }
    if (parsed.session_at) |at| {
        var diagnostic: session_cmd.Diagnostic = .{};
        const text = session_cmd.runDiagnostic(alloc, argv[at + 1 ..], &diagnostic) catch |err| {
            const message = diagnostic.formatAlloc(alloc, err) catch
                exitWithIoError("error: session import failed\n");
            iog.stderrWrite(message) catch exitWithIoError("error: could not write import diagnostic\n");
            std.process.exit(if (err == error.InvalidSessionCommand) 2 else 1);
        };
        iog.stdoutWrite(text) catch exitWithIoError("error: could not write import result\n");
        std.process.exit(0);
    }

    // `pz install`, `pz remove`, `pz list` and `pz config` own their argv
    // grammar the way `auth` and `mcp` do. They read the settings and the
    // package store; they need no config file, no session and no provider.
    if (parsed.install_at) |at| {
        packageCommandAndExit(alloc, env, .install, at, argv, offline);
    }
    if (parsed.remove_at) |at| {
        packageCommandAndExit(alloc, env, .remove, at, argv, offline);
    }
    if (parsed.list_at) |at| {
        packageCommandAndExit(alloc, env, .list, at, argv, offline);
    }
    if (parsed.config_at) |at| {
        // `--config` names a config file; `pz config` is the resource
        // configuration screen. They are different things, so pz says so
        // instead of picking one.
        switch (parsed.cfg) {
            .path => exitWithPackageUsage("error: --config names a config file; pz config is the resource configuration screen\n"),
            else => {},
        }
        packageCommandAndExit(alloc, env, .config, at, argv, offline);
    }

    var profile: ?pi_profile.Profile = if (parsed.pi_profile) |path|
        try profile_startup.load(alloc, dir, path, env.home)
    else
        null;
    errdefer if (profile) |*p| p.deinit();
    const profile_defaults = if (profile) |*p| try profile_startup.baseline(p) else null;
    var cfg = try config.discoverWithBaseline(alloc, dir, parsed, env, profile_defaults);
    errdefer cfg.deinit(alloc);
    if (profile) |*p| try pi_provider_retry.preflight(p.retry_settings, if (cfg.global_settings) |s| s.value else null, if (cfg.project_settings) |s| s.value else null);
    const pi_compaction: @import("../core/session/pi_compaction.zig").Settings = if (profile) |*p| compaction_settings: {
        // Pi resolves `compaction.modelOverrides` for the selected model and keys the override by
        // `<provider>/<model>` (`settings-manager.js:646-658`). The pair here is the one the run
        // starts with: the profile's default, overridden by the settings, the environment and the
        // command line in that order.
        // The key is concatenated, not formatted: `allocPrint` writes through
        // a growing buffer, and a growth that succeeds in place asks for no
        // block while a refused one asks for an extra block. That made the
        // number of blocks a profile run asks for follow the heap layout, and
        // the allocation-failure sweeps over `parse` saw it (PI_R1 F1/F3, the
        // listing sweep). `concat` sizes the block up front: one allocation
        // whose count and size are the pair's alone.
        const model_key = try std.mem.concat(alloc, u8, &.{ cfg.provider, "/", cfg.model });
        defer alloc.free(model_key);
        break :compaction_settings try pi_retry_settings.resolveCompactionFor(p.compaction_settings, if (cfg.global_settings) |s| s.value else null, if (cfg.project_settings) |s| s.value else null, model_key);
    } else .{};
    const pi_queue_modes: QueueModes = if (profile) |*p|
        p.queue_modes.resolve(if (cfg.global_settings) |s| s.value else null, if (cfg.project_settings) |s| s.value else null)
    else
        .{};
    const pi_retry: core.loop.PiRetry = if (profile) |*p| retry: {
        const global = if (cfg.global_settings) |s| s.value else null;
        const project = if (cfg.project_settings) |s| s.value else null;
        var policy = try pi_retry_settings.resolve(p.retry_settings, global, project);
        policy.http_idle_timeout_ms = try pi_retry_settings.resolveIdle(p.http_idle_timeout, global, project);
        break :retry policy;
    } else .{};
    // `settings.images.autoResize` (`getImageAutoResize`, default true): the
    // resize of a prompt picture. The layers are pi's - global, then project -
    // and pz reads them the way it reads `retry` and `compaction`.
    const pi_image_auto_resize: bool = if (profile != null)
        pi_image_settings.resolveAutoResize(if (cfg.global_settings) |s| s.value else null, if (cfg.project_settings) |s| s.value else null)
    else
        true;
    const thinking = parsed.model_thinking orelse effectiveThinking(&parsed, &cfg);
    var prepared_hub: ?*hub_startup.State = null;
    errdefer if (prepared_hub) |state| {
        state.deinit();
        alloc.destroy(state);
    };
    if (parsed.hub_context) |path| {
        const host = try profile_startup.hostName(alloc);
        defer alloc.free(host);
        const selected = &profile.?;
        const id = profileHubModel(cfg.provider, cfg.model, selected.default_model);
        const state = try alloc.create(hub_startup.State);
        errdefer alloc.destroy(state);
        state.* = try hub_startup.loadState(alloc, .{
            .context_path = path,
            .models_path = selected.models_path,
            .selected_model = id,
            .thinking = @tagName(thinking),
            .client_host = host,
            .harness_version = harness_version,
        });
        prepared_hub = state;
    } else if (profile) |*selected| {
        // Lane HUB-CATALOG: the profile loads the owner's
        // `provider-hub.ts` and names no `--hub-context`. Pi's extension
        // never reads the `hub` entry of the profile's `models.json`: it
        // builds the provider from its own sources (`HUB_HOME`, the
        // connection environment, the token, `<home>/config/providers.json`
        // and `<home>/config/model_limits.json`). pz prepares the same route
        // through its native preparation, so the catalog, the limits, the
        // identity headers and the token are the ones the hub sees. The MCP
        // tool route is the same prepared connection.
        //
        // Only the file names are asked here. The resolve that reads and hashes the profile's
        // files is the run's own, once (`runtime.resolvePlugins`).
        if (try plugin_enable.loadsHub(alloc, selected, plugin_enable.SysFs.fs(), .{
            .no_extensions = parsed.no_extensions,
            .offline = offline,
        })) {
            const host = try profile_startup.hostName(alloc);
            defer alloc.free(host);
            const extensions = try std.fs.path.join(alloc, &.{ selected.profile_dir, "extensions" });
            defer alloc.free(extensions);
            const state = try alloc.create(hub_startup.State);
            errdefer alloc.destroy(state);
            // B5: pz's cache of the hub's live catalog (its own state, under
            // `~/.pz`), and one bounded live fetch when the run calls a model
            // neither the file nor the cache lists. `--file-catalog` reads the
            // file alone, the catalog Pi's extension reads.
            const cache_path: ?[]u8 = if (parsed.file_catalog) null else if (env.home) |home| try hub_catalog.cachePath(alloc, home) else null;
            defer if (cache_path) |path| alloc.free(path);
            // The fetch runs inside the load; the bundle outlives it.
            const ca_file: ?[]const u8 = cfg.ca_file;
            state.* = try hub_startup.loadExtensionState(alloc, .{
                .extension_dir = extensions,
                .models_path = selected.models_path,
                .selected_model = profileHubModel(cfg.provider, cfg.model, selected.default_model),
                .thinking = @tagName(thinking),
                .client_host = host,
                .harness_version = harness_version,
                .env = &envz.lookup,
                .cache_path = cache_path,
                // A listing calls no model: it lists the file and the cache
                // and reaches no hub.
                .required = !parsed.list_models and runCallsHub(cfg.provider, cfg.model),
                .fetch = if (offline or parsed.file_catalog) null else hub_startup.liveFetch(&ca_file),
            });
            prepared_hub = state;
        }
    }
    if (parsed.list_models) {
        const text = try selectedModelListText(alloc, profile.?.profile_dir, profile.?.models_path, prepared_hub, parsed.list_models_search, env.home, .{ .no_extensions = parsed.no_extensions });
        if (prepared_hub) |state| {
            state.deinit();
            alloc.destroy(state);
        }
        cfg.deinit(alloc);
        if (profile) |*p| p.deinit();
        return .{ .list_models = text };
    }
    var prepared_mcp: ?core.mcp.loader.Discovery = null;
    errdefer if (prepared_mcp) |*found| found.deinit();
    if (profile) |selected| {
        // Pi v1.4.0 `--no-mcp` (`cli/args.js:163-165`, help :320): no server connects and no MCP
        // tool exists. Pi implements it by turning the built-in `mcp` extension off
        // (`main.js:637`); pz discovers the profile's servers here, so the switch stops that.
        if (!parsed.no_extensions and !parsed.no_tools and !parsed.no_mcp) {
            prepared_mcp = try core.mcp.loader.discoverProfileWithPaths(alloc, selected.profile_dir, selected.project_dir, parsed.approve == true, parsed.extensionSlice());
        }
    }
    // The keys of pi's schema that pz does not act on are named here, one by
    // one: a setting the user wrote is never silently ignored.
    config.reportUnsupported(&cfg);
    // pi's `httpProxy`: the proxy of the provider requests. The URL may carry
    // credentials, so it is never printed and never put in an error message:
    // the message names the key.
    if (cfg.http_proxy) |url| {
        core.providers.http_client.setRunProxy(url) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                iog.stderrWrite("pz: the settings key \"httpProxy\" is not a usable proxy URL.\n") catch {};
                return error.InvalidProxyUrl;
            },
        };
    }
    // Syslog forwarding sends audit events to a remote collector. The config asks
    // for that traffic and the flag forbids it, so refuse to start.
    if (offline and cfg.syslog_fwd != null) return error.OfflineSyslogConflict;
    const mode = selectModeForRun(parsed, cfg);

    // The RPC protocol has no way to carry a file, so an `@file` argument
    // is refused there.
    if (mode == .rpc and parsed.fileArgSlice().len > 0) return error.FileArgInRpcMode;

    // pi reads an `@file` into the message, and names the path when the file
    // is not there (`cli/file-processor.js`).
    if (try missingFileArg(alloc, dir, parsed.fileArgSlice())) |path| {
        defer alloc.free(path);
        const msg = try fileNotFoundMsg(alloc, path);
        defer alloc.free(msg);
        iog.stderrWrite(msg) catch exitWithIoError("error: pz could not write the error\n");
        std.process.exit(1);
    }

    var themes = try prepareThemes(alloc, dir, &parsed, env.home, &cfg, if (profile) |*p| p else null);
    defer themes.deinit();
    // `--use-theme` picks the theme of this run, over the one the config names.
    if (parsed.use_theme) |name| {
        if (@import("builtin").is_test) {
            if (profile_review_theme_oom) |probe| {
                probe.configured_dark = if (cfg.theme) |old| std.mem.eql(u8, old, "dark") else false;
                probe.requested_light = std.mem.eql(u8, name, "light");
            }
        }
        const next = try profileReviewDupeTheme(alloc, name);
        if (cfg.theme) |old| alloc.free(old);
        cfg.theme = next;
    }
    // A theme name that does not resolve is an error, not a silent fall back
    // to the dark theme.
    if (cfg.theme) |name| {
        if (!themes.resolves(name)) return error.UnknownTheme;
    }

    // The prompt is the `--prompt` value, or the words that followed `--`.
    var prompt_owned = false;
    const prompt = try resolvePrompt(alloc, parsed, &prompt_owned);
    errdefer if (prompt_owned) {
        if (prompt) |text| alloc.free(text);
    };

    // pi reads the piped stdin when the run has no prompt of its own, and
    // the piped text is the prompt of the turn. A run that has a prompt of
    // its own never waits on the pipe.
    const one_message = takesOneMessage(parsed, mode, prompt != null);
    var stdin_text: ?[]u8 = null;
    errdefer if (stdin_text) |text| alloc.free(text);
    if (one_message and prompt == null) {
        stdin_text = try readPipedStdin(alloc);
    }
    // Pi v1.4.0 `cli/initial-message.js`: a run with no prompt of its own and
    // no piped text has no initial message at all, and `modes/print-mode.js`
    // sends nothing. A Pi profile run follows that and prints the session
    // header alone; a native run keeps its refusal.
    if (one_message and prompt == null and stdin_text == null and parsed.fileArgSlice().len == 0 and parsed.pi_profile == null) {
        return error.MissingPrintPrompt;
    }

    // `--append-system-prompt` is repeatable and takes a file as well as
    // text. The values are joined into the one prompt the runtime takes.
    var append_owned = false;
    const append_system_prompt = try resolveAppendSystemPrompt(alloc, parsed, &append_owned);
    errdefer if (append_owned) {
        if (append_system_prompt) |text| alloc.free(text);
    };

    // The prompt templates of this run. `--no-prompt-templates` turns the
    // discovery off; the templates named by `--prompt-template` are still
    // loaded.
    var prompt_templates: []prompt_template.Template = &.{};
    var prompt_template_diagnostics: []prompt_template.Diagnostic = &.{};
    errdefer prompt_template.freeTemplates(alloc, prompt_templates);
    errdefer prompt_template.freeDiagnostics(alloc, prompt_template_diagnostics);
    if (!parsed.no_prompt_templates and parsed.prompt_template_count > 0) {
        // A Pi profile run follows Pi 1.4.0: a template file that does not load
        // is a warning diagnostic and the run keeps the templates that did
        // load. Native mode refuses the file, as it always did.
        const policy: prompt_template.Policy = if (profile != null) .warn else .fail;
        const loaded = prompt_template.loadPaths(alloc, parsed.promptTemplatePathSlice(), policy) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.InvalidTemplateFile,
        };
        prompt_templates = loaded.templates;
        prompt_template_diagnostics = loaded.diagnostics;
    }

    const skill_paths = try alloc.dupe([]const u8, parsed.skillPathSlice());
    errdefer alloc.free(skill_paths);
    const append_system_prompts = try alloc.dupe([]const u8, parsed.appendSystemPromptSlice());
    errdefer alloc.free(append_system_prompts);
    const template_paths = try alloc.dupe([]const u8, parsed.promptTemplatePathSlice());
    errdefer alloc.free(template_paths);
    const theme_paths = try alloc.dupe([]const u8, parsed.themePathSlice());
    errdefer alloc.free(theme_paths);
    const relative_base = if (project_switch != null and mode == .tui and !canSwitchProject(&parsed, env))
        iog.realpathAlloc(alloc, dir, ".") catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.InvalidLaunchDirectory,
        }
    else
        null;
    errdefer if (relative_base) |base| alloc.free(base);
    // Publication is the final fallible step. No parse error can expose a
    // partially prepared registry or retain the temporary allocator's memory.
    try themes.publish();

    return .{
        .run = .{
            .project_switch = if (mode == .tui) project_switch else null,
            .new_from_center = if (selection) |session| session == .fresh else false,
            .relative_resource_base = relative_base,
            .mode = mode,
            .prompt = prompt,
            .prompt_owned = prompt_owned,
            .cfg = cfg,
            .no_config = std.meta.activeTag(parsed.cfg) == .off,
            .profile = profile,
            .pi_retry = pi_retry,
            .pi_queue_modes = pi_queue_modes,
            .pi_compaction = pi_compaction,
            .pi_image_auto_resize = pi_image_auto_resize,
            .prepared_mcp = prepared_mcp,
            .prepared_hub = prepared_hub,
            .hub_context = parsed.hub_context,
            .model_set = parsed.model != null,
            .provider_set = parsed.provider != null,
            .thinking_set = parsed.thinking_set or parsed.model_thinking != null,
            .home = env.home,
            .raw_home = env.raw_home,
            .tmp_dir = env.tmpDir(),
            .state_dir = env.state_dir,
            .xdg_state_home = env.xdg_state_home,
            .session = parsed.session,
            .no_session = parsed.no_session,
            // Offline drops the web tool, which opens a connection of its own. Bash
            // stays: --offline does not contain shell commands (see offline.zig).
            //
            // The mask is the EFFECTIVE one: `-xt`/`--exclude-tools` is applied
            // here, so the tool registry, the TUI tool list, the print-mode
            // tool list and the agent loop all see the same narrowed set.
            //
            // A Pi profile run is the exception: Pi's own tool order and flags decide what is
            // published (`pi_mode.selectTools`), so no pz mask narrows it.
            .tool_mask = if (profile != null)
                offline_rules.toolMask(@import("../core.zig").tools.builtin.mask_all, offline)
            else
                offline_rules.toolMask(effectiveToolMask(&parsed, &cfg), offline),
            .no_builtin_tools = parsed.no_builtin_tools,
            .no_tools = parsed.no_tools,
            .plan = parsed.plan,
            // The ceiling is the command line's decision about what may not
            // be used at all. It survives a control command that sets the
            // tool set during the run.
            .tool_ceiling = if (profile != null) @import("../core.zig").tools.builtin.mask_all else toolCeiling(parsed),
            // `--model provider/id:thinking` carries its level in model_thinking.
            // The parser refuses it next to --thinking, so only one of the two applies.
            .thinking = thinking,
            // `--verbose` is pi's "force verbose startup": it overrides the
            // quietStartup setting, and the runtime reads it when it decides
            // whether to print the startup panel. The print-mode metadata
            // block is `--print-metadata` now.
            .verbose = parsed.print_metadata,
            .verbose_startup = parsed.verbose,
            .offline = offline,
            .file_catalog = parsed.file_catalog,
            // pi's cursor rule, resolved once: `showHardwareCursor` from the
            // settings when a file names it, else `PI_HARDWARE_CURSOR=1`
            // (`core/settings-manager.js:1089-1091`). Only a Pi-profile
            // `--tui-mode regular` run has pi's fake cursor to turn off.
            .show_hardware_cursor = config.showHardwareCursorOf(cfg.show_hardware_cursor, env.pi_hardware_cursor),
            .system_prompt = parsed.system_prompt,
            .append_system_prompt = append_system_prompt,
            .append_system_prompt_owned = append_owned,
            .max_turns = parsed.max_turns,
            .session_id = parsed.session_id,
            .fork = parsed.fork,
            .session_name = parsed.session_name,
            .no_context_files = parsed.no_context_files,
            .tools_raw = parsed.tools_raw,
            .exclude_tools_raw = parsed.exclude_tools,
            .pi_package_dir = env.pi_package_dir,
            .appdata = env.appdata,
            .tui_mode = parsed.tui_mode,
            .approve = parsed.approve,
            .skill_paths = skill_paths,
            .append_system_prompts = append_system_prompts,
            .no_skills = parsed.no_skills,
            .prompt_template_paths = template_paths,
            .no_prompt_templates = parsed.no_prompt_templates,
            .theme_paths = theme_paths,
            .use_theme = parsed.use_theme,
            .no_themes = parsed.no_themes,
            .private = parsed.private,
            .worktree = parsed.worktree,
            .preset = parsed.preset,
            .prompt_templates = prompt_templates,
            .prompt_template_diagnostics = prompt_template_diagnostics,
            // `-e` names MCP server definitions. The parsed array lives in a
            // local, so the copy keeps the paths alive for the caller.
            .extensions = parsed.extensions,
            .extension_count = parsed.extension_count,
            .no_extensions = parsed.no_extensions,
            .no_mcp = parsed.no_mcp,
            .tools_set = parsed.tools_set,
            // The `@file` arguments and the messages are copied out of the
            // parsed struct: the slices point into the argument vector, which
            // outlives the run, but the arrays themselves do not.
            .file_args = parsed.file_args,
            .file_arg_count = parsed.file_arg_count,
            .messages = parsed.messages,
            .message_count = parsed.message_count,
            .stdin_text = stdin_text,
            .stdin_text_owned = stdin_text != null,
            .one_message = one_message,
        },
    };
}

/// Prepare all theme sources in precedence order without publishing them.
/// Selected profiles isolate the native default-user directory; native
/// configured paths and explicit CLI paths still override that baseline.
fn prepareThemes(
    alloc: std.mem.Allocator,
    dir: std.Io.Dir,
    parsed: *const Args.Parsed,
    home: ?[]const u8,
    cfg: *const config.Config,
    profile: ?*const pi_profile.Profile,
) !tui_theme.Candidate {
    var out = tui_theme.Candidate{ .alloc = alloc };
    errdefer out.deinit();
    if (parsed.no_themes) return out;
    if (profile) |selected| {
        for (selected.resources) |resource| {
            if (resource.kind == .themes) try out.loadPaths(&.{resource.path});
        }
    } else if (home) |h| {
        try out.loadHome(h);
    }
    if (parsed.approve == true) try out.loadProject(dir);
    try out.loadPaths(cfg.resources.themes);
    try out.loadPaths(parsed.themePathSlice());
    return out;
}

const ThemePrepareError = @typeInfo(@typeInfo(@TypeOf(prepareThemes)).@"fn".return_type.?).error_union.error_set;

const docs_missing_note = "no installed Pi package was found (PI_PACKAGE_DIR is unset and APPDATA holds no npm install of @earendil-works/pi-coding-agent): the system prompt has no Pi documentation block";

/// The `--inspect-pi-profile` report: the profile, plus the tools and the documentation root
/// that a run of it would use.
fn inspectPiProfile(
    alloc: std.mem.Allocator,
    env: config.Env,
    parsed: *const Args.Parsed,
    profile: *const pi_profile.Profile,
    resolved: *const plugin_enable.Resolved,
) ParseError![]u8 {
    const extension = try pi_mode.extensionTools(alloc, resolved);
    defer alloc.free(extension);
    // The MCP servers of the profile decide whether `tool_search` is active
    // (Pi's `ensureDiscoveryActive`), so the report names the tool a run of
    // this profile would publish it as.
    var deferred_mcp_tools = false;
    if (!parsed.no_extensions and !parsed.no_tools and !parsed.no_mcp) {
        var found = try core.mcp.loader.discoverProfileWithPaths(alloc, profile.profile_dir, profile.project_dir, parsed.approve == true, parsed.extensionSlice());
        defer found.deinit();
        deferred_mcp_tools = mcp_tool.needsToolSearch(found.servers);
    }
    var tools = try pi_mode.selectTools(alloc, profile.default_tools, .{
        .tools_raw = parsed.tools_raw,
        .exclude_raw = parsed.exclude_tools,
        .no_tools = parsed.no_tools,
        .no_builtin_tools = parsed.no_builtin_tools,
        .deferred_mcp_tools = deferred_mcp_tools,
    }, extension);
    defer tools.deinit();
    const cwd = iog.cwdAlloc(alloc) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.FileSystem,
    };
    defer alloc.free(cwd);
    const values: pi_mode.EnvValues = .{ .package_dir = env.pi_package_dir, .appdata = env.appdata };
    const install = try pi_context.findPi(alloc, .{ .fs = pi_context.SysFs.fs() }, values.env(), env.home, cwd);
    var docs = install.docs;
    defer if (docs) |*found| found.deinit();
    const version_note = try pi_context.versionWarning(alloc, install.manifest, if (docs) |found| found.version else null);
    defer if (version_note) |line| alloc.free(line);
    // P4.4: the registry a run builds from this selection, measured the way a request declares
    // it. Nothing is started: the registry is the tool table, without an MCP server.
    var surface_tools = core.tools.builtin.Runtime.init(.{
        .alloc = alloc,
        .tool_mask = core.tools.builtin.mask_all,
        .tool_ceiling = core.tools.builtin.mask_all,
        .plugins = resolved.set,
        .plugin_home = env.home,
        .pi = tools.mode,
    });
    defer surface_tools.deinit();
    var surface = try tool_surface.measure(alloc, surface_tools.registry());
    defer surface.deinit();
    return profile_startup.inspectWith(alloc, profile, resolved, .{
        .docs_root = if (docs) |found| found.root else null,
        .docs_source = if (docs) |found| switch (found.source) {
            .env => "PI_PACKAGE_DIR",
            .appdata => "APPDATA",
        } else null,
        .docs_note = if (docs == null) docs_missing_note else null,
        .pi_version = if (docs) |found| found.version else null,
        .pi_version_checked = pi_context.mirrored_version,
        .pi_version_note = version_note,
        .active_tools = tools.active,
        .ignored_tools = tools.ignored,
        .unavailable_tool = tools.unavailable,
        .tool_surface = surface.report,
    });
}

/// The tools the command line takes away for the whole run.
///
/// `--exclude-tools` denies the named tools, `--no-tools` denies all of them
/// and `--no-builtin-tools` denies the built-in ones. A control command that
/// sets the tool set during the run may narrow the set further, but it may
/// not hand back a tool that is denied here.
fn toolCeiling(parsed: Args.Parsed) u16 {
    const builtin = @import("../core.zig").tools.builtin;
    if (parsed.no_tools or parsed.no_builtin_tools) return 0;
    return builtin.mask_all & ~parsed.exclude_mask;
}

/// The prompt of the run: the `--prompt` value, or the words that followed
/// `--`. Null when there is none. `owned` says whether the result is a copy
/// the run has to free.
fn resolvePrompt(alloc: std.mem.Allocator, parsed: Args.Parsed, owned: *bool) ParseError!?[]const u8 {
    // The positional messages are one prompt. pi sends them as the turns
    // that follow each other; pz joins them into the prompt of the run, so
    // that none of them is lost.
    const messages = parsed.messageSlice();
    if (messages.len > 0) {
        if (messages.len == 1) return messages[0];
        owned.* = true;
        return try joinWords(alloc, messages);
    }
    // The `--prompt` value.
    if (parsed.prompt_flag) |p| return p;
    const words = parsed.postArgSlice();
    if (words.len == 0) return null;
    owned.* = true;
    const joined = try joinWords(alloc, words);
    return joined;
}

test "joinWords joins the words after the end of options" {
    const alloc = std.testing.allocator;
    const words = [_][]const u8{"- leading dash"};
    const out = try joinWords(alloc, &words);
    defer alloc.free(out);
    try std.testing.expectEqualStrings("- leading dash", out);
}

test "resolvePrompt joins the words after the end of options" {
    const alloc = std.testing.allocator;
    const parsed = try Args.parse(&.{ "-p", "--", "- leading dash" });
    var owned = false;
    const prompt = try resolvePrompt(alloc, parsed, &owned);
    defer if (owned) alloc.free(prompt.?);
    try std.testing.expect(owned);
    try std.testing.expectEqualStrings("- leading dash", prompt.?);
}

test "the run carries the prompt that followed the end of options" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var cmd = try parse(alloc, tmp.dir, &.{ "-p", "--", "- leading dash" }, .{});
    defer cmd.deinit(alloc);

    switch (cmd) {
        .run => |run| {
            try std.testing.expectEqual(Args.Mode.print, run.mode);
            try std.testing.expectEqualStrings("- leading dash", run.prompt.?);
        },
        else => return error.TestUnexpectedResult,
    }
}

/// The words after `--`, joined by a space.
fn joinWords(alloc: std.mem.Allocator, words: []const []const u8) ParseError![]const u8 {
    var total: usize = 0;
    for (words, 0..) |w, i| {
        if (i > 0) total += 1;
        total += w.len;
    }
    var out = try alloc.alloc(u8, total);
    errdefer alloc.free(out);
    var at: usize = 0;
    for (words, 0..) |w, i| {
        if (i > 0) {
            out[at] = ' ';
            at += 1;
        }
        @memcpy(out[at..][0..w.len], w);
        at += w.len;
    }
    return out;
}

/// The `--append-system-prompt` values, resolved and joined.
///
/// A value that names a readable file is the contents of that file, the way
/// pi resolves a prompt input. A value that is not a file is the text
/// itself. The values are joined by a newline, in the order they were given.
fn resolveAppendSystemPrompt(alloc: std.mem.Allocator, parsed: Args.Parsed, owned: *bool) ParseError!?[]const u8 {
    const values = parsed.appendSystemPromptSlice();
    if (values.len == 0) return null;
    owned.* = true;

    // The joined text grows as the values are added, and a growth that
    // succeeds in place asks for no block while a refused growth asks for
    // one. The number of blocks the join asks for would then follow the heap
    // layout, and an allocation-failure sweep over a body that appends a
    // system prompt would reach a different number of failure points each
    // time. The text grows through an allocator that never grows a block in
    // place, so the count follows from the values alone. The text belongs to
    // `alloc` all the same.
    var grow = no_grow.NoGrow.init(alloc);
    const text_alloc = grow.allocator();
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(text_alloc);

    for (values, 0..) |value, i| {
        if (i > 0) try out.append(text_alloc, '\n');
        if (try readPromptFile(alloc, value)) |contents| {
            defer alloc.free(contents);
            try out.appendSlice(text_alloc, contents);
        } else {
            try out.appendSlice(text_alloc, value);
        }
    }
    return try out.toOwnedSlice(text_alloc);
}

/// The contents of the file a prompt value names, or null when the value is
/// an absent path. Existing files propagate open, read and allocation errors.
fn readPromptFile(alloc: std.mem.Allocator, value: []const u8) !?[]u8 {
    // Pi decides with `existsSync` (`resource-loader.js:100-114`), which is false for
    // every path error: a value no file system can hold as a path is the text itself.
    if (!pi_context.canNameFile(value)) return null;
    const file = profileReviewOpenPrompt(value) catch |err| switch (err) {
        // A value longer than a file name cannot name a file: it is the text
        // itself, as it is in Pi (`existsSync` is false for it). P20-A: a
        // child's refinement overlay is such a value.
        error.FileNotFound, error.NotDir, error.BadPathName, error.NameTooLong => return null,
        else => return err,
    };
    defer file.close(iog.get());
    // The reader grows its buffer while it reads, and a growth that succeeds
    // in place asks for no block while a refused growth asks for one. The
    // number of blocks the read asks for would then follow the heap layout,
    // and an allocation-failure sweep over a body that reads a prompt file
    // would reach a different number of failure points each time. The read
    // grows through an allocator that never grows a block in place, so the
    // count follows from the bytes alone. The text belongs to `alloc` all the
    // same.
    var grow = no_grow.NoGrow.init(alloc);
    return try iog.readFileAllocHandle(grow.allocator(), file, max_prompt_file_bytes);
}

/// Whether something is at the path a prompt value names (`existsSync`).
fn promptNamesSomething(value: []const u8) bool {
    _ = std.Io.Dir.cwd().statFile(iog.get(), value, .{}) catch return false;
    return true;
}

const PromptFileError = @typeInfo(@typeInfo(@TypeOf(readPromptFile)).@"fn".return_type.?).error_union.error_set;

// Deterministic test-only denied-file seam for error propagation.
var profile_review_denied_prompt: ?[]const u8 = null;
fn profileReviewOpenPrompt(value: []const u8) !std.Io.File {
    if (@import("builtin").is_test) {
        if (profile_review_denied_prompt) |denied| {
            if (std.mem.eql(u8, denied, value)) return error.AccessDenied;
        }
    }
    const opened = if (std.fs.path.isAbsolute(value))
        iog.openFileAbsolute(value, .{ .mode = .read_only })
    else
        std.Io.Dir.cwd().openFile(iog.get(), value, .{ .mode = .read_only });
    return opened catch |err| {
        // Pi's `existsSync` is false whatever the error was (access to a parent
        // that cannot be searched, a name the system cannot decode): where
        // nothing is, the value is text. An error with something there is the
        // file's own, and running out of memory is not an absence.
        if (std.mem.eql(u8, @errorName(err), "OutOfMemory")) return err;
        if (promptNamesSomething(value)) return err;
        return error.FileNotFound;
    };
}

/// The largest prompt file that is read into the system prompt.
const max_prompt_file_bytes: usize = 1024 * 1024;

/// `pz mcp list|add|remove|login|logout|approve|import-approvals`: the MCP
/// servers pz would start, Pi's four configuration commands, and the tool
/// approval store. The report goes to stdout; a failure goes to stderr.
///
/// The Pi commands work on the agent directory `--pi-profile <dir>` names,
/// which stands in for `~/.pi/agent`; the real one is never resolved.
fn mcpAndExit(
    alloc: std.mem.Allocator,
    env: config.Env,
    parsed: Args.Parsed,
    argv: []const []const u8,
) noreturn {
    const cwd = iog.cwdAlloc(alloc) catch null;
    defer if (cwd) |c| alloc.free(c);
    const text = mcp_cmd.run(alloc, .{
        .home = env.home,
        .agent_dir = parsed.pi_profile,
        .cwd = cwd,
        .extensions = parsed.extensionSlice(),
        .show_url = mcp_cmd.openInBrowser,
    }, argv) catch |err| {
        // A Pi command carries its own wording (Pi's), which is what an
        // operator needs to read; the generic form names the Zig error when
        // the command has nothing better to say.
        const detail = mcp_cmd.lastErrorText();
        const msg = if (detail.len != 0)
            std.fmt.allocPrint(alloc, "error: {s}\n", .{detail}) catch "error: pz mcp failed\n"
        else
            std.fmt.allocPrint(alloc, "error: pz mcp failed: {s}\n", .{@errorName(err)}) catch "error: pz mcp failed\n";
        iog.stderrWrite(msg) catch exitWithIoError("error: pz could not write the mcp error\n");
        std.process.exit(1);
    };
    iog.stdoutWrite(text) catch exitWithIoError("error: pz could not write the mcp report\n");
    std.process.exit(0);
}

/// The package commands: `pz install`, `pz remove`, `pz list` and
/// `pz config`.
///
/// They own their argv grammar the way `auth` and `mcp` do, they need no
/// config file, no session and no provider, and their report goes to
/// stdout.
fn packageAndExit(
    alloc: std.mem.Allocator,
    env: config.Env,
    cmd: Args.PackageCmd,
    opts: Args.PackageOpts,
    offline: bool,
) noreturn {
    const text = package_store.runCommand(alloc, .{ .home = env.home }, cmd, opts, offline) catch |err| {
        exitWithPackageError(alloc, err);
    };
    defer alloc.free(text);
    iog.stdoutWrite(text) catch exitWithIoError("error: pz could not write the package report\n");
    std.process.exit(0);
}

/// Parse the argv of a package command and run it.
fn packageCommandAndExit(
    alloc: std.mem.Allocator,
    env: config.Env,
    cmd: Args.PackageCmd,
    at: usize,
    argv: []const []const u8,
    offline: bool,
) noreturn {
    const rest = if (at + 1 < argv.len) argv[at + 1 ..] else argv[argv.len..];
    const opts = Args.parsePackage(cmd, rest);
    if (opts.help) printPackageUsage(alloc, cmd);
    if (opts.invalid_option) |bad| {
        const msg = std.fmt.allocPrint(alloc, "error: unknown option {s} for \"{s}\"\n", .{
            bad,
            @tagName(cmd),
        }) catch "error: unknown option\n";
        exitWithPackageUsage(msg);
    }
    if (opts.missing_value) |bad| {
        const msg = std.fmt.allocPrint(alloc, "error: missing value for {s}\n", .{bad}) catch
            "error: missing value\n";
        exitWithPackageUsage(msg);
    }
    if (opts.invalid_argument) |bad| {
        const msg = std.fmt.allocPrint(alloc, "error: unexpected argument {s}\n", .{bad}) catch
            "error: unexpected argument\n";
        exitWithPackageUsage(msg);
    }
    if (opts.conflicting) |bad| {
        const msg = std.fmt.allocPrint(alloc, "error: {s}\n", .{bad}) catch
            "error: conflicting options\n";
        exitWithPackageUsage(msg);
    }
    if ((cmd == .install or cmd == .remove) and opts.source == null) {
        exitWithPackageUsage("error: missing source\n");
    }
    packageAndExit(alloc, env, cmd, opts, offline);
}

/// The package command failed: the reason goes to stderr, with status 1.
fn exitWithPackageError(alloc: std.mem.Allocator, err: anyerror) noreturn {
    const msg = package_store.failureText(alloc, err) catch "error: the package command failed\n";
    iog.stderrWrite(msg) catch exitWithIoError("error: pz could not write the package error\n");
    std.process.exit(1);
}

/// A usage error in the argv of a package command: status 2.
fn exitWithPackageUsage(msg: []const u8) noreturn {
    iog.stderrWrite(msg) catch exitWithIoError("error: pz could not write the error\n");
    std.process.exit(2);
}

/// The usage of a package command.
fn printPackageUsage(alloc: std.mem.Allocator, cmd: Args.PackageCmd) noreturn {
    const text = package_store.usageText(alloc, cmd) catch "error: pz could not build the usage\n";
    iog.stdoutWrite(text) catch exitWithIoError("error: pz could not write the usage\n");
    std.process.exit(0);
}

/// Update the installed packages and print the report.
fn runPackageUpdate(
    alloc: std.mem.Allocator,
    env: config.Env,
    opts: Args.PackageOpts,
    source: ?[]const u8,
    offline: bool,
) void {
    const result = package_store.updatePackages(alloc, .{ .home = env.home }, .{
        .source = source,
        .scope = if (opts.local) .project else .user,
        .offline = offline,
    }) catch |err| exitWithPackageError(alloc, err);
    const text = if (source) |s|
        std.fmt.allocPrint(alloc, "Updated {s}\n", .{s}) catch "Updated packages\n"
    else
        std.fmt.allocPrint(alloc, "Updated {d} package(s)\n", .{result.updated}) catch
            "Updated packages\n";
    iog.stdoutWrite(text) catch exitWithIoError("error: pz could not write the report\n");
}

/// `pz update --models`: refresh the model catalogs.
fn refreshModelCatalogAndExit(alloc: std.mem.Allocator, env: config.Env, offline: bool) noreturn {
    var catalog = package_store.refreshModelCatalog(alloc, .{ .home = env.home }, offline) catch |err| {
        exitWithPackageError(alloc, err);
    };
    defer catalog.deinit(alloc);
    const text = std.fmt.allocPrint(alloc, "Model catalogs refreshed ({d} models)\n", .{
        catalog.models.len,
    }) catch "Model catalogs refreshed\n";
    iog.stdoutWrite(text) catch exitWithIoError("error: pz could not write the report\n");
    std.process.exit(0);
}

/// `pz auth print-api-key|print-bearer-token --provider <name>`: the credential
/// alone goes to stdout. A failure goes to stderr, and stdout stays empty.
fn authAndExit(alloc: std.mem.Allocator, env: config.Env, argv: []const []const u8) noreturn {
    const text = auth_resolver.print(alloc, .{
        .home = env.home,
        .env = &envz.lookup,
        .runner = &runtime.runKeyCommand,
    }, argv) catch |err| exitWithAuthError(alloc, argv, err);
    iog.stdoutWrite(text) catch exitWithIoError("error: pz could not write the credential\n");
    std.process.exit(0);
}

/// `pz auth` failed: the reason goes to stderr, with the status it implies.
fn exitWithAuthError(alloc: std.mem.Allocator, argv: []const []const u8, err: anyerror) noreturn {
    const msg = auth_resolver.failureText(alloc, argv, err) catch |text_err| switch (text_err) {
        error.OutOfMemory => "error: pz auth failed\n",
    };
    iog.stderrWrite(msg) catch exitWithIoError("error: pz could not write the auth error\n");
    std.process.exit(auth_resolver.exitCode(err));
}

/// The message pi prints for a `--model` that names nothing:
/// `Error: Model "x" not found. Use --list-models to see available models.`
pub fn modelNotFoundMsg(alloc: std.mem.Allocator, model: []const u8) ![]u8 {
    return std.fmt.allocPrint(
        alloc,
        "Error: Model \"{s}\" not found. Use --list-models to see available models.\n",
        .{model},
    );
}

/// Pi's answer to a `--session` that names none of its sessions (UX-03):
///   console.error(chalk.red(`No session found matching '${resolved.arg}'`));
///   process.exit(1);
///   (pi-coding-agent/dist/main.js:308-326)
/// It is the only session flag resolved this way: `--continue` and `--resume`
/// have Pi texts of their own, so every other session choice keeps pz's
/// report. `null` means "pz's report".
pub fn sessionMissMsg(alloc: std.mem.Allocator, session: Args.SessionSel) !?[]u8 {
    const arg = switch (session) {
        .explicit => |raw| raw,
        .auto, .cont, .resm => return null,
    };
    return try std.fmt.allocPrint(alloc, "No session found matching '{s}'\n", .{arg});
}

test "UXR2-03 a --session that finds nothing gets pi's line, the other flags do not" {
    const a = std.testing.allocator;
    const miss = (try sessionMissMsg(a, .{ .explicit = "01a1b52b-0000-0000" })).?;
    defer a.free(miss);
    // Pi's one line, red on a colour terminal and a plain sentence otherwise.
    try std.testing.expectEqualStrings("No session found matching '01a1b52b-0000-0000'\n", miss);
    // `--continue`, `--resume` and the default are not `--session`: pz keeps
    // its own report for them.
    try std.testing.expect((try sessionMissMsg(a, .auto)) == null);
    try std.testing.expect((try sessionMissMsg(a, .cont)) == null);
    try std.testing.expect((try sessionMissMsg(a, .resm)) == null);
}

test "CLI-01 the model-not-found message is the one pi prints" {
    const a = std.testing.allocator;
    const msg = try modelNotFoundMsg(a, "nosuchmodel");
    defer a.free(msg);
    try std.testing.expectEqualStrings(
        "Error: Model \"nosuchmodel\" not found. Use --list-models to see available models.\n",
        msg,
    );
}

test "CLI-05 a missing flag value says which flag lost it" {
    const a = std.testing.allocator;
    const msg = try report.cli(a, "parse arguments", error.MissingModelValue);
    defer a.free(msg);
    try std.testing.expect(std.mem.indexOf(u8, msg, "--model") != null);
    try std.testing.expect(std.mem.indexOf(u8, msg, "error code: MissingModelValue") != null);
    // A named rule, not the generic "retry" fallback for unknown errors.
    try std.testing.expect(std.mem.indexOf(u8, msg, "retry; if it persists") == null);
}

test "CLI-05 every missing value error names a flag in the message" {
    const a = std.testing.allocator;
    // The errors pz's parser raises for a flag without its value, and the
    // flag each one names.
    const cases = [_]struct { err: anyerror, flag: []const u8 }{
        .{ .err = error.MissingModelValue, .flag = "--model" },
        .{ .err = error.MissingThinkingValue, .flag = "--thinking" },
        .{ .err = error.MissingProviderValue, .flag = "--provider" },
        .{ .err = error.MissingApiKeyValue, .flag = "--api-key" },
        .{ .err = error.MissingToolsValue, .flag = "--tools" },
        .{ .err = error.MissingConfigValue, .flag = "--config" },
        .{ .err = error.MissingModelsValue, .flag = "--models" },
        .{ .err = error.MissingModeValue, .flag = "--mode" },
        .{ .err = error.MissingPromptValue, .flag = "--prompt" },
        .{ .err = error.MissingSessionValue, .flag = "--session" },
    };
    for (cases) |case| {
        const msg = try report.cli(a, "parse arguments", case.err);
        defer a.free(msg);
        try std.testing.expect(std.mem.indexOf(u8, msg, case.flag) != null);
        try std.testing.expect(std.mem.indexOf(u8, msg, "retry; if it persists") == null);
    }
}

test "CLI-05 a missing value of any other flag still explains itself" {
    const a = std.testing.allocator;
    // The flags pz's parser has no rule for: the message still says what is
    // wrong and what to do, instead of "retry".
    const cases = [_]anyerror{
        error.MissingSessionIdValue,
        error.MissingForkValue,
        error.MissingNameValue,
        error.MissingExportValue,
        error.MissingTuiModeValue,
        error.MissingSkillValue,
        error.MissingPromptTemplateValue,
        error.MissingThemeValue,
        error.MissingUseThemeValue,
        error.MissingProviderCmdValue,
        error.MissingSessionDirValue,
        error.MissingExcludeToolsValue,
        error.MissingExtensionValue,
        error.MissingSystemPromptValue,
        error.MissingAppendSystemPromptValue,
        error.MissingMaxTurnsValue,
        error.MissingPatchModeValue,
        error.MissingPiProfileValue,
        error.MissingHubContextValue,
    };
    for (cases) |err| {
        const msg = try report.cli(a, "parse arguments", err);
        defer a.free(msg);
        try std.testing.expect(std.mem.indexOf(u8, msg, "without the value it needs") != null);
        try std.testing.expect(std.mem.indexOf(u8, msg, "retry; if it persists") == null);
    }
}

/// The message pi prints for an `@file` argument that names nothing:
/// `Error: File not found: <path>`.
pub fn fileNotFoundMsg(alloc: std.mem.Allocator, path: []const u8) ![]u8 {
    return std.fmt.allocPrint(alloc, "Error: File not found: {s}\n", .{path});
}

/// The absolute path of the first `@file` argument that names no file.
///
/// The paths are resolved against the working directory, the way pi resolves
/// them (`cli/file-processor.js`).
fn missingFileArg(alloc: std.mem.Allocator, dir: std.Io.Dir, files: []const []const u8) !?[]u8 {
    for (files) |path| {
        const stat = dir.statFile(iog.get(), path, .{}) catch |err| switch (err) {
            error.FileNotFound => {
                const cwd = try iog.realpathAlloc(alloc, dir, ".");
                defer alloc.free(cwd);
                return try std.fs.path.resolve(alloc, &.{ cwd, path });
            },
            else => continue,
        };
        _ = stat;
    }
    return null;
}

test "CLI-13 a missing @file is named, the way pi names it" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try iog.makePath(tmp.dir, "work");
    try iog.writeFile(tmp.dir, "work/notes.txt", "note line one\n");

    // A file that is there is not an error.
    const there = try missingFileArg(a, tmp.dir, &.{"work/notes.txt"});
    try std.testing.expect(there == null);

    // A file that is not there is named, with the path pi prints.
    const gone = try missingFileArg(a, tmp.dir, &.{"work/missing.txt"});
    defer if (gone) |path| a.free(path);
    try std.testing.expect(gone != null);
    // path.resolve gives the host's separator.
    try std.testing.expect(std.mem.endsWith(u8, gone.?, "work" ++ std.fs.path.sep_str ++ "missing.txt"));
    const msg = try fileNotFoundMsg(a, gone.?);
    defer a.free(msg);
    try std.testing.expect(std.mem.startsWith(u8, msg, "Error: File not found: "));
}

/// A parse error in an argv that names `auth`: the report goes to stderr, and
/// stdout stays empty.
fn exitWithParseError(alloc: std.mem.Allocator, err: anyerror) noreturn {
    const msg = report.cli(alloc, "parse arguments", err) catch |text_err| switch (text_err) {
        error.OutOfMemory => "error: pz could not parse arguments\n",
    };
    iog.stderrWrite(msg) catch exitWithIoError("error: pz could not write the error\n");
    std.process.exit(1);
}

/// An option pz does not know: the message names it, the way pi's does
/// (`Error: Unknown option: --not-a-flag`).
fn exitWithUnknownOption(alloc: std.mem.Allocator, token: []const u8) noreturn {
    const msg = std.fmt.allocPrint(
        alloc,
        "error: parse arguments failed\nreason: unknown option: {s}\nerror code: UnknownArg\nnext: run pz --help and fix the command\n",
        .{token},
    ) catch exitWithIoError("error: pz could not write the error\n");
    iog.stderrWrite(msg) catch exitWithIoError("error: pz could not write the error\n");
    std.process.exit(exitCodeFor(error.UnknownArg));
}

/// A usage error in the argv: the message goes to stderr, with status 2.
fn exitWithUsage(comptime msg: []const u8) noreturn {
    iog.stderrWrite(msg) catch exitWithIoError("error: pz could not write the error\n");
    std.process.exit(2);
}

/// A usage error in `pz auth` argv: the message goes to stderr, with status 2.
fn exitWithAuthUsage(comptime msg: []const u8) noreturn {
    iog.stderrWrite(msg) catch exitWithIoError("error: pz could not write the error\n");
    std.process.exit(2);
}

/// True when argv has the `auth` word anywhere. It chooses only the stream for a
/// parse error; the parse itself is unchanged.
fn mentionsAuth(argv: []const []const u8) bool {
    for (argv) |tok| {
        if (std.mem.eql(u8, tok, auth_cmd.name)) return true;
    }
    return false;
}

/// Raised by `--list-models`: a render failure, a malformed search, or a built-in
/// id the product's model table no longer knows (`models.zig` dropped it, and a
/// phantom row would be worse than an error the user can see).
pub const ListModelsError = list_models.Error || error{UnknownBuiltinModel};

const SelectedListModelsError = ListModelsError || error{InvalidModels};

/// The text `pz --pi-profile <dir> --list-models [search]` prints: the models
/// pz can call, in pi's table.
///
/// The rule is pi's availability rule (`ModelRuntime.getAvailable`): a
/// provider is listed when pz has a credential for it. The profile's providers
/// are the ones pi reads from the agent directory, and pz's own built-in
/// providers follow when the user has a credential for them. A provider
/// without one is not listed: pz cannot call it, and a listing that names it
/// would send the user to a model that fails.
///
/// The table carries no credential: its columns are the provider, the model,
/// the context window, the reply cap and the two flags.
fn selectedModelListText(
    alloc: std.mem.Allocator,
    profile_dir: ?[]const u8,
    selected_path: ?[]const u8,
    prepared: ?*const hub_startup.State,
    search: ?[]const u8,
    home: ?[]const u8,
    flags: plugin_enable.Flags,
) SelectedListModelsError![]u8 {
    // pi's availability rule reads the profile's own `auth.json`: a provider
    // whose credential is stored there is available, and its built-in models
    // are listed (decision D-8). pz's own store and the built-in providers'
    // environment variables count too, so a run that would work lists what it
    // can call.
    var stored_names = try storedProviderNamesIn(alloc, home, profile_dir);
    defer stored_names.deinit(alloc);
    const stored = stored_names.names;
    const builtin_providers = try list_models.credentialedBuiltinProviders(alloc, &envz.lookup, stored);
    defer alloc.free(builtin_providers);
    if (prepared) |state| {
        // The Hub route's provider holds the harness's credential, so it
        // is listed whatever its file says.
        const prepared_cfg = try state.copyConfig(alloc);
        return list_models.renderAvailablePi(alloc, prepared_cfg, &pi_builtin_catalog.models, .{
            .env = &envz.lookup,
            .builtin_providers = builtin_providers,
            .credentialed = stored,
            .prepared_provider = hubnames.real("hub"),
        }, search);
    }
    // The profile's own extensions register the providers pz cannot run the
    // TypeScript of (rows P10 and P11): their endpoint, dialect and key are
    // pz's native ones, and their models are the ones the file names.
    const natives = try profileExtNatives(alloc, selected_path, flags);
    defer alloc.free(natives);
    // A native provider whose credential is OAuth in the profile's auth.json
    // is available without an `apiKey`.
    var credentialed: std.ArrayListUnmanaged([]const u8) = .empty;
    defer credentialed.deinit(alloc);
    try credentialed.appendSlice(alloc, stored);
    for (natives) |native| {
        if (native.auth_enables) try credentialed.append(alloc, native.name);
    }
    var custom = if (selected_path) |path|
        models_json.loadFromPathWithNatives(iog.get(), alloc, path, natives) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                // A provider pz cannot speak is named, never dropped
                // silently: the listing says which provider stopped the file.
                runtime.reportUnsupportedProviders();
                return error.InvalidModels;
            },
        }
    else
        null;
    if (custom == null and natives.len > 0) {
        custom = models_json.parseWithNatives(alloc, "{\"providers\":{}}", &.{}) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.InvalidModels,
        };
    }
    if (custom) |*value| try models_json.applyNativeProviders(value, natives);
    return list_models.renderAvailablePi(alloc, custom, &pi_builtin_catalog.models, .{
        .env = &envz.lookup,
        .builtin_providers = builtin_providers,
        .credentialed = credentialed.items,
    }, search);
}

/// The native provider entries the profile's extensions register.
///
/// The profile's agent directory holds the extension files pi would load, and
/// two of them register a provider pz has to ship itself: pz cannot run a
/// TypeScript extension. The provider's endpoint, dialect and key are pz's
/// native ones; its models are the profile's own (`pi_ext_providers.zig`).
///
/// `flags` carries the run's own switches: a run that loads no extension
/// (`--no-extensions`) has no such provider, the way it has no extension
/// tool.
fn profileExtNatives(alloc: std.mem.Allocator, models_path: ?[]const u8, flags: plugin_enable.Flags) ![]models_json.NativeProvider {
    const path = models_path orelse return try alloc.alloc(models_json.NativeProvider, 0);
    var resolved = try plugin_enable.extProvidersForModelsPath(alloc, path, plugin_enable.SysFs.fs(), flags);
    defer resolved.deinit();
    var ids: std.ArrayListUnmanaged([]const u8) = .empty;
    defer ids.deinit(alloc);
    try ids.appendSlice(alloc, resolved.ext_providers.items);
    // A profile's `auth.json` entry for a Cloud Code Assist provider enables
    // it the way pi's built-in checks the credential store.
    var auth_file: ?core.providers.pi_auth.File = null;
    defer if (auth_file) |*file| file.deinit();
    if (std.fs.path.dirname(path)) |dir| {
        const auth_path = try std.fs.path.join(alloc, &.{ dir, "auth.json" });
        defer alloc.free(auth_path);
        if (core.providers.pi_auth.load(alloc, auth_path)) |file_value| {
            auth_file = file_value;
            for (auth_file.?.entries) |entry| {
                if (!ext_providers.authEnables(entry.provider)) continue;
                var present = false;
                for (ids.items) |id| {
                    if (std.mem.eql(u8, id, entry.provider)) {
                        present = true;
                        break;
                    }
                }
                if (!present) try ids.append(alloc, entry.provider);
            }
        } else |_| {}
    }
    if (ids.items.len == 0) return try alloc.alloc(models_json.NativeProvider, 0);
    return ext_providers.nativesFor(alloc, ids.items);
}

/// The providers with a credential for a Pi-profile listing: pz's own store
/// under `home`, and the profile's `auth.json`.
///
/// pi reads `<agent dir>/auth.json`; pz's own store is a second source it also
/// honours. Both are read here, and the names are the provider ids the two
/// stores spell the same way.
/// The providers with a stored credential, and what their names live in. pz's own names are
/// constants. The names of the profile's `auth.json` are slices of the loaded file, so the file
/// is kept until `deinit`: handing the names out after the file was freed read freed memory.
const StoredNames = struct {
    names: [][]const u8,
    profile_file: ?core.providers.pi_auth.File = null,

    fn deinit(self: *StoredNames, alloc: std.mem.Allocator) void {
        alloc.free(self.names);
        if (self.profile_file) |*file| file.deinit();
        self.* = undefined;
    }
};

fn storedProviderNamesIn(alloc: std.mem.Allocator, home: ?[]const u8, profile_dir: ?[]const u8) !StoredNames {
    const own = try storedProviderNames(alloc, home);
    defer alloc.free(own);
    var profile_file: ?core.providers.pi_auth.File = null;
    errdefer if (profile_file) |*file| file.deinit();
    var profile_names: []const []const u8 = &.{};
    defer if (profile_names.len > 0) alloc.free(profile_names);
    if (profile_dir) |dir| {
        const auth_path = try std.fs.path.join(alloc, &.{ dir, "auth.json" });
        defer alloc.free(auth_path);
        profile_file = core.providers.pi_auth.load(alloc, auth_path) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.InvalidModels,
        };
        if (profile_file.?.entries.len > 0) profile_names = try profile_file.?.providers(alloc);
    }
    const names = try alloc.alloc([]const u8, own.len + profile_names.len);
    @memcpy(names[0..own.len], own);
    @memcpy(names[own.len..], profile_names);
    return .{ .names = names, .profile_file = profile_file };
}

/// The text `pz --list-models [search]` prints in native mode: pz's own
/// catalogue and the models the user's models.json declares.
///
/// The native listing is pz's own surface and keeps its own table: pz's
/// catalogue is what pz can be pointed at, and the native models.json may
/// name a provider whose key comes from the environment.
fn nativeModelListText(alloc: std.mem.Allocator, path: ?[]const u8, search: ?[]const u8) SelectedListModelsError![]u8 {
    var custom = if (path) |p|
        models_json.loadFromPath(iog.get(), alloc, p) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.InvalidModels,
        }
    else
        null;
    defer if (custom) |*c| c.deinit();
    return listModelsText(alloc, custom, search);
}

/// The providers pz has a stored credential for, by name.
///
/// A credential store pz cannot read holds no credential: the commands that
/// need one report it, and the listing must not stop for it.
fn storedProviderNames(alloc: std.mem.Allocator, home: ?[]const u8) ![][]const u8 {
    const providers = core.providers.auth.listLoggedIn(alloc, home) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return alloc.alloc([]const u8, 0),
    };
    defer alloc.free(providers);
    const names = try alloc.alloc([]const u8, providers.len);
    for (providers, names) |provider, *slot| slot.* = core.providers.auth.providerName(provider);
    return names;
}

/// The text `pz --list-models [search]` prints: the built-in model table, then the
/// models the user's models.json declares (`custom`, null when there is no such
/// file), filtered through `model_patterns` by the optional search. No file I/O,
/// so a test can compare rows without a terminal. A malformed search is a hard
/// error and never degrades into a full listing.
pub fn listModelsText(alloc: std.mem.Allocator, custom: ?models_json.Config, search: ?[]const u8) ListModelsError![]u8 {
    var custom_count: usize = 0;
    if (custom) |c| {
        for (c.providers) |p| custom_count += p.models.len;
    }
    const rows = try alloc.alloc(list_models.Entry, builtin_model_ids.len + custom_count);
    defer alloc.free(rows);

    for (builtin_model_ids, 0..) |id, i| {
        const info = core_models.findModel(id) orelse return error.UnknownBuiltinModel;
        rows[i] = .{ .provider = @tagName(info.provider), .id = info.name, .name = "" };
    }
    var next = builtin_model_ids.len;
    if (custom) |c| {
        for (c.providers) |p| {
            for (p.models) |m| {
                rows[next] = .{ .provider = p.name, .id = m.id, .name = m.name };
                next += 1;
            }
        }
    }
    return list_models.render(alloc, rows, search);
}

/// The user-level models.json under `home`, or null when there is none. Read and
/// parse errors are returned as they are, never turned into an empty list.
fn loadCustomModels(alloc: std.mem.Allocator, home: ?[]const u8) !?models_json.Config {
    const path = (try config.modelsFilePath(alloc, home)) orelse return null;
    defer alloc.free(path);
    return models_json.loadFromPath(iog.get(), alloc, path);
}

/// stdout or stderr is unusable. Nothing can be reported, so fail closed.
fn exitWithIoError(comptime message: []const u8) noreturn {
    iog.stderrWrite(message) catch std.process.exit(1);
    std.process.exit(1);
}

/// The process exit status for a `parse` failure. A malformed `--models` pattern
/// exits 2, so a script can tell it from a runtime failure. Every other error,
/// including the other usage errors, keeps exit 1.
pub fn exitCodeFor(err: anyerror) u8 {
    return switch (err) {
        error.EmptyPattern, error.EmptyList, error.MissingModelsValue => 2,
        else => 1,
    };
}

/// Whether this run is offline: `--offline`, or `PI_OFFLINE` / `PZ_OFFLINE` set to
/// a true value. `0`, `false` and an empty value count as unset. Any other value
/// is refused rather than guessed at, so a typo cannot leave the user online
/// while they believe they are offline.
pub fn offlineRequested(flag: bool, env: config.Env) OfflineError!bool {
    var on = flag;
    for ([_]?[]const u8{ env.pi_offline, env.pz_offline }) |raw| {
        if (raw) |text| on = (try parseOfflineValue(text)) or on;
    }
    return on;
}

fn parseOfflineValue(text: []const u8) error{InvalidOfflineEnv}!bool {
    if (text.len == 0) return false;
    if (std.mem.eql(u8, text, "1") or std.ascii.eqlIgnoreCase(text, "true")) return true;
    if (std.mem.eql(u8, text, "0") or std.ascii.eqlIgnoreCase(text, "false")) return false;
    return error.InvalidOfflineEnv;
}

pub fn selectMode(parsed: Args.Parsed, cfg: config.Config) Args.Mode {
    return selectModeWithTtys(parsed, cfg, stdinIsTty(), stdoutIsTty());
}

/// The mode of a parsed run: the terminal probes only when the answer still
/// depends on them.
///
/// A command line that names its mode (`-p`, `--mode json`, ...) and a config
/// that names one both make `selectModeWithTtys` answer before it looks at
/// its `stdin_is_tty` and `stdout_is_tty` arguments, so asking for them buys
/// nothing.
///
/// They are not free either. The child agent mode (`app/child.zig`) runs a turn
/// of its own in this process while a watcher thread holds a blocking read on
/// stdin, which is the RPC channel there. The Windows io instance
/// (`std.Io.Threaded`) runs the operations of one handle one at a time, so a
/// terminal probe of that handle waits behind the watcher's read — a read that
/// only ends when the parent closes the channel, which it does not while it
/// waits for the answer. The child then never reaches its turn, its provider
/// request is never sent and the parent's `agent` tool times out (P20C). A
/// mode that is already decided is therefore answered without a probe.
fn selectModeForRun(parsed: Args.Parsed, cfg: config.Config) Args.Mode {
    if (parsed.mode_set) return parsed.mode;
    if (cfg.mode != .tui) return cfg.mode;
    return selectModeWithTtys(parsed, cfg, stdinIsTty(), stdoutIsTty());
}

/// The mode of a run, given whether stdin and stdout are terminals.
///
/// pi switches to print mode when stdin is piped: a terminal on the other
/// end means there is nobody there to type a message. A mode that was asked
/// for on the command line, or named by the config, is never overridden.
///
/// Pi v1.4.0 `main.js:82-92` (`resolveAppMode`) adds the other half: a stdout
/// that is not a terminal means print mode too, because the TUI would draw
/// its frames into the pipe (CLI-08). A Pi profile run follows that rule; a
/// native run keeps its own, because the TUI is pz's own surface.
pub fn selectModeWithTtys(parsed: Args.Parsed, cfg: config.Config, stdin_is_tty: bool, stdout_is_tty: bool) Args.Mode {
    if (parsed.mode_set) return parsed.mode;
    // The interactive mode is the default, and it is the mode that a piped
    // stdin replaces. A config that names another mode keeps it.
    if (cfg.mode != .tui) return cfg.mode;
    if (parsed.pi_profile != null and !parsed.saw_resume) {
        // Pi's rule, with one exception: `--resume` opens the session picker
        // before the run (`main.js:328-338`), and the picker is a terminal
        // surface of its own.
        if (!stdin_is_tty or !stdout_is_tty) return .print;
    }
    // A pipe with a message in it is a one-shot run. A pipe with nothing in
    // it keeps the interactive mode, which reads the pipe line by line.
    if (!stdin_is_tty and parsed.prompt != null) return .print;
    return cfg.mode;
}

/// How many terminal probes this process took.
///
/// A test reads it to prove that a run whose mode is already decided never
/// probes (see `selectModeForRun`).
pub var tty_probes: usize = 0;

/// Whether stdin is a terminal.
///
/// A terminal is not piped input: reading it would wait for a person who is
/// not there.
pub fn stdinIsTty() bool {
    tty_probes += 1;
    const stdin = std.Io.File.stdin();
    return stdin.isTty(iog.get()) catch false;
}

/// Whether stdout is a terminal.
///
/// A pipe or a file on stdout is not a terminal: the TUI would draw its
/// frames into it, and a script that reads the pipe would read them.
pub fn stdoutIsTty() bool {
    tty_probes += 1;
    const stdout = std.Io.File.stdout();
    return stdout.isTty(iog.get()) catch false;
}

/// Where the TUI of a run draws.
///
/// Pi draws its session picker on stderr when stdout is a pipe, so the pipe
/// stays clean (`--resume` with a redirected stdout). A Pi profile run does
/// the same; the native TUI is pz's own surface and keeps stdout.
pub fn tuiDrawsOnStderr(profile_selected: bool, stdout_is_tty: bool) bool {
    return profile_selected and !stdout_is_tty;
}

/// Whether the run has one message, so a piped stdin is read to its end and
/// is that message, line breaks included.
///
/// Pi v1.4.0 `main.js:725-735` reads the whole pipe for every mode but rpc. A
/// print run does, and so does a json run that has `-p` or a Pi profile: a
/// caller that sends a prompt of several lines gets one turn.
///
/// `pz --mode json` without `-p` keeps pz's own reading, one prompt per line,
/// where Pi has no meaning to follow: in a native run, and at a terminal, where
/// Pi does not read stdin at all.
///
/// A run with a prompt of its own has its message and must not look at stdin,
/// not even to ask whether it is a terminal. The stdin of a child agent is the
/// channel to its parent, and another thread is reading it: on Windows the
/// question waits for that read, which ends with the run.
fn takesOneMessage(parsed: Args.Parsed, mode: Args.Mode, has_prompt: bool) bool {
    return switch (mode) {
        .print => true,
        .json => parsed.print or (parsed.pi_profile != null and (has_prompt or !stdinIsTty())),
        .tui, .rpc, .acp => false,
    };
}

/// The largest piped stdin that is read into a prompt.
pub const max_stdin_bytes: usize = 4 * 1024 * 1024;

/// The piped stdin, when there is one.
///
/// A terminal on the other end gives nothing: the run waits for a person
/// instead of reading.
var profile_review_stdin: ?[]const u8 = null;
fn readPipedStdin(alloc: std.mem.Allocator) !?[]u8 {
    if (@import("builtin").is_test) {
        if (profile_review_stdin) |text| return try alloc.dupe(u8, text);
    }
    if (stdinIsTty()) return null;
    return readPipedInput(alloc, std.Io.File.stdin());
}

/// The text of a piped input, when it has any.
///
/// A terminal on the other end gives nothing: the run waits for a person
/// instead of reading.
fn readPipedInput(alloc: std.mem.Allocator, file: std.Io.File) !?[]u8 {
    const raw = try iog.readFileAllocHandle(alloc, file, max_stdin_bytes);
    defer alloc.free(raw);

    // pi trims the piped text and drops it when it is empty.
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len == 0) return null;
    return try alloc.dupe(u8, trimmed);
}

pub const help_text =
    \\pz - AI coding assistant
    \\
    \\Usage:
    \\  pz [OPTIONS] [tui|interactive|print|json|rpc] [--] [MESSAGE...]
    \\
    \\Modes:
    \\  tui                         Interactive terminal mode (default)
    \\  interactive                 Alias for tui
    \\  print <PROMPT>              Headless print mode (same as --mode text)
    \\  json [PROMPT]               Headless JSONL events mode; without PROMPT, stdin is the prompt with -p or
    \\                              a Pi profile, and one prompt per line otherwise
    \\  rpc                         JSON lines over stdin/stdout, one request per line
    \\  acp                         Agent Client Protocol over stdin/stdout, for editors (only as --mode acp)
    \\
    \\Commands:
    \\  update [source|self]        Update pz, an installed package, or the model catalogs
    \\  install <source> [-l]       Install a resource package and record it in the settings
    \\  remove <source> [-l]        Remove a resource package (alias: uninstall)
    \\  list                        List the installed resource packages
    \\  config [-l]                 Open the resource configuration screen
    \\  mcp <command>               Show the MCP servers pz would start, or approve a tool:
    \\                             list [-e <path>]..., approve <server> <tool> [-e <path>]...,
    \\                             import-approvals <file> [-e <path>]...
    \\  auth <command>              Print credentials or check provider readiness
    \\  session import --from pz-v1 <source.jsonl> <destination.jsonl>
    \\                             Convert a retired pz session to a new Pi v3 file
    \\
    \\Options:
    \\  -m, --mode <tui|interactive|print|text|json|rpc|acp>
    \\                             Select mode; text is an alias of print
    \\  -p, --print                 Headless print mode: process the prompt and exit
    \\      --tui                   Interactive terminal mode (the default)
    \\      --prompt <TEXT>         Prompt text (required for print; optional seed for json)
    \\  -C, --config <PATH>         Config file path
    \\      --no-config             Disable config file loading
    \\      --pi-profile <PATH>     Import the selected Pi profile and resources
    \\                             Plain pz uses Pi's agent dir when it exists: <home>/.pi/agent,
    \\                             or PI_CODING_AGENT_DIR when that is set
    \\      --native                Run pz's native mode; plain pz uses Pi's agent dir
    \\                             (also PZ_NATIVE=1)
    \\      --inspect-pi-profile    Print profile metadata without starting a run
    \\      --hub-context <PATH> Prepare Hub from local connection references
    \\  -c, --continue              Continue most recent session
    \\  -r, --resume                Open the session picker (TUI mode only)
    \\      --session <ID|PATH>     Use a specific session ID or .jsonl path
    \\      --session-id <ID>       Use exact project session ID, creating it if missing
    \\      --fork <PATH|ID>        Fork a specific session file or partial id into a new session
    \\      --no-session            Disable session persistence
    \\  -n, --name <NAME>           Set the session display name (trimmed)
    \\      --model <MODEL>         Override model id
    \\      --model-id <ID>         The same for an id that has a colon, without a thinking level
    \\      --models <PATTERNS>     Comma-separated model cycle list, e.g. sonnet,haiku
    \\      --provider <PROVIDER>   Override provider id
    \\      --api-key <KEY>         API key for this run (never printed or logged)
    \\      --list-models [SEARCH]  List known models and exit
    \\      --export <FILE> [OUT.HTML]
    \\                             Export a session file to HTML and exit
    \\      --session-dir <PATH>    Override session directory
    \\      --provider-cmd <CMD>    Override provider transport command
    \\  --tools, -t <tools>            Comma-separated allowlist of tool names or patterns (*) to enable
    \\                                 Keeps MCP tools unless an entry starts with mcp__
    \\                                 Only +name/-name entries add to or remove from the defaults
    \\  --exclude-tools, -xt <tools>   Comma-separated denylist of tool names or patterns (*) to disable
    \\                                 Applies to all tools, MCP tools included
    \\                             pz's own tools: read,write,bash,edit,grep,find,ls,agent,ask,skill,
    \\                             web,todo_read,todo_write,apply_patch
    \\  -nt, --no-tools             Disable all tools
    \\      --plan                 Start in read-only Plan mode
    \\      --patch-mode <MODE>    Patch editing: auto, on or off (default: auto)
    \\      --permission-mode <MODE>
    \\                             What pz asks about: ask (every command and edit),
    \\                             accept-edits (edits in the working folder run) or full
    \\                             (default: full). Alt+A switches it in the terminal
    \\  -nbt, --no-builtin-tools    Disable the built-in tools (other tools stay enabled)
    \\  -e, --extension <PATH>      MCP server definition file or directory
    \\                             (can be used multiple times)
    \\  -ne, --no-extensions        Start no MCP servers at all
    \\  --no-mcp                       Disable built-in MCP support: no servers connect and no MCP tools
    \\      --skill <PATH>          Load a skill file or directory (can be used multiple times)
    \\  -ns, --no-skills            Disable skill discovery and loading
    \\      --private               Use only models with the tag "private" in model-tags.json
    \\      --prompt-template <PATH>
    \\                             Load a prompt template file or directory (can be used
    \\                             multiple times)
    \\  -np, --no-prompt-templates  Disable prompt template discovery and loading
    \\      --theme <PATH>          Load a theme file or directory (can be used multiple times)
    \\      --use-theme <NAME>      Set the initial theme for this run
    \\      --no-themes             Disable theme discovery and loading
    \\      --worktree <NAME>       Start in a worktree pz owns (create, list and
    \\                             destroy them with /worktree-create, /worktree-list
    \\                             and /worktree-destroy)
    \\  -nc, --no-context-files     Disable AGENTS.md and CLAUDE.md discovery and loading
    \\  -a, --approve               Trust project-local files for this run
    \\  -na, --no-approve           Ignore project-local files for this run
    \\  --tui-mode <mode>              TUI mode: fullscreen (default) or regular
    \\      --thinking <LEVEL>      Thinking mode (off,minimal,low,medium,high,xhigh,max,adaptive)
    \\      --preset <NAME>         Start on a model preset from the profile's spark.json
    \\                              (the flag of the pi-spark package)
    \\      --max-turns <N>         Limit agent loop turns (0=unlimited)
    \\      --verbose               Force verbose startup (overrides quietStartup setting)
    \\      --print-metadata        Show the metadata block in print mode
    \\      --offline               No network except the model endpoint (also PI_OFFLINE=1
    \\                             or PZ_OFFLINE=1). Bash commands are not restricted.
    \\      --file-catalog          Hub: the hub's catalog file only, as Pi reads it
    \\                             (no live-catalog cache, no hub fetch, no refresh)
    \\      --system-prompt <TEXT>  Override the system prompt
    \\      --append-system-prompt <TEXT|FILE>
    \\                             Append text, or the contents of a file, to the system
    \\                             prompt (can be used multiple times)
    \\      --changelog             Show changelog
    \\      --upgrade, --self-upgrade
    \\                             Self-update to latest release
    \\      --                      End option parsing; the rest are messages
    \\  -h, --help                  Show help
    \\  -v, -V, --version           Show version
;

pub const version_text = "pz " ++ version ++ " (" ++ git_hash ++ ")\n";
pub const changelog_text = changelog ++ "\n";

test "cli returns help and version commands" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var help_cmd = try parse(std.testing.allocator, tmp.dir, &.{"--help"}, .{});
    defer help_cmd.deinit(std.testing.allocator);
    switch (help_cmd) {
        .help => |txt| {
            try std.testing.expect(std.mem.indexOf(u8, txt, "Usage:") != null);
            try std.testing.expect(std.mem.indexOf(u8, txt, "pz [OPTIONS]") != null);
        },
        else => return error.TestUnexpectedResult,
    }

    var ver_cmd = try parse(std.testing.allocator, tmp.dir, &.{"--version"}, .{});
    defer ver_cmd.deinit(std.testing.allocator);
    switch (ver_cmd) {
        .version => |txt| try std.testing.expectEqualStrings(version_text, txt),
        else => return error.TestUnexpectedResult,
    }
}

test "selected profile CLI inspection precedes native config and provider startup" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try iog.makePath(tmp.dir, "selected");
    try iog.makePath(tmp.dir, ".pz");
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "selected/settings.json", .data =
        \\{"defaultProvider":"hub","defaultModel":"chosen","defaultThinkingLevel":"max","private_unknown":"MUST_NOT_APPEAR"}
    });
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = config.auto_cfg_path, .data = "{native-config-must-not-be-read" });
    const home = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    const path = try std.fs.path.join(alloc, &.{ home, "selected" });
    defer alloc.free(path);
    var cmd = try parse(alloc, tmp.dir, &.{ "--pi-profile", path, "--inspect-pi-profile", "--print", "hi" }, .{ .home = home });
    defer cmd.deinit(alloc);
    switch (cmd) {
        .inspect_profile => |text| {
            try std.testing.expect(std.mem.indexOf(u8, text, "MUST_NOT_APPEAR") == null);
            try std.testing.expect(std.mem.indexOf(u8, text, "\"default_model\": \"chosen\"") != null);
        },
        else => return error.TestUnexpectedResult,
    }
}

test "selected profile CLI prepares MCP before runtime and rejects duplicate sources" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try iog.makePath(tmp.dir, "selected/extensions/duplicate");
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "selected/settings.json", .data = "{}" });
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "selected/mcp.json", .data =
        \\{"frozen":{"command":"PZ_TEST_MUST_NOT_SPAWN"}}
    });
    const home = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    const path = try std.fs.path.join(alloc, &.{ home, "selected" });
    defer alloc.free(path);
    var selected = try parse(alloc, tmp.dir, &.{ "--pi-profile", path, "--print", "hi" }, .{ .home = home });
    defer selected.deinit(alloc);
    try std.testing.expect(selected == .run);
    const found = selected.run.prepared_mcp orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(usize, 1), found.servers.len);
    try std.testing.expectEqualStrings("frozen", found.servers[0].name);
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "selected/extensions/duplicate/mcp.json", .data =
        \\{"name":"frozen","command":"PZ_TEST_MUST_NOT_SPAWN"}
    });
    try std.testing.expectError(error.DuplicateServerName, parse(alloc, tmp.dir, &.{ "--pi-profile", path, "--print", "hi" }, .{ .home = home }));
    try std.testing.expectEqualStrings("frozen", found.servers[0].name);
    var disabled = try parse(alloc, tmp.dir, &.{ "--pi-profile", path, "--no-extensions", "--print", "hi" }, .{ .home = home });
    defer disabled.deinit(alloc);
    try std.testing.expect(disabled.run.prepared_mcp == null);
}

test "selected profile CLI validates Hub context before runtime without credentials" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try iog.makePath(tmp.dir, "selected");
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "selected/settings.json", .data =
        \\{"defaultProvider":"hub","defaultModel":"deepseek/deepseek-v4.1-flash","defaultThinkingLevel":"max"}
    });
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "context.json", .data = "{invalid context" });
    const home = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    const path = try std.fs.path.join(alloc, &.{ home, "selected" });
    defer alloc.free(path);
    const context = try std.fs.path.join(alloc, &.{ home, "context.json" });
    defer alloc.free(context);
    if (parse(alloc, tmp.dir, &.{ "--pi-profile", path, "--hub-context", context, "--no-extensions", "--print", "hi" }, .{ .home = home })) |value| {
        var unexpected = value;
        unexpected.deinit(alloc);
        return error.TestUnexpectedResult;
    } else |err| {
        try std.testing.expectEqualStrings("InvalidContext", @errorName(err));
    }
    var inspection = try parse(alloc, tmp.dir, &.{ "--pi-profile", path, "--hub-context", context, "--inspect-pi-profile" }, .{ .home = home });
    defer inspection.deinit(alloc);
    try std.testing.expect(inspection == .inspect_profile);
}

test "selected profile CLI prepares Hub registry snapshot without opening credential references" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try iog.makePath(tmp.dir, "selected");
    try iog.makePath(tmp.dir, "config");
    try iog.writeFile(tmp.dir, "selected/settings.json",
        \\{"defaultProvider":"hub","defaultModel":"deepseek/deepseek-v4.1-flash","defaultThinkingLevel":"max"}
    );
    try iog.writeFile(tmp.dir, "config/providers.json",
        \\{"providers":[{"name":"lane","models":["deepseek/deepseek-v4.1-flash"],"models_detailed":[{"id":"deepseek/deepseek-v4.1-flash","context_length":9000,"max_output_tokens":1500,"tools":false,"reasoning":true,"reasoning_levels":["high","max"]}]}]}
    );
    const home = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    const path = try std.fs.path.join(alloc, &.{ home, "selected" });
    defer alloc.free(path);
    const context = try std.fs.path.join(alloc, &.{ home, "context.json" });
    defer alloc.free(context);
    const raw = try std.json.Stringify.valueAlloc(alloc, .{ .connection = .{ .instance_dir = home, .credential = .{ .automatic_local = home } } }, .{});
    defer alloc.free(raw);
    try iog.writeFile(tmp.dir, "context.json", raw);
    var selected = try parse(alloc, tmp.dir, &.{ "--pi-profile", path, "--hub-context", context, "--no-extensions", "--print", "hi" }, .{ .home = home });
    defer selected.deinit(alloc);
    const state = selected.run.prepared_hub orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("deepseek/deepseek-v4.1-flash", state.prepared.request.model);
    try std.testing.expectEqualStrings("max", state.prepared.request.thinking);
    try std.testing.expectEqual(@as(?bool, false), state.prepared.request.tools);
    const host = try profile_startup.hostName(alloc);
    defer alloc.free(host);
    var found_host = false;
    var found_version = false;
    for (state.prepared.connection.headers) |header| {
        if (std.ascii.eqlIgnoreCase(header.name, "X-Hub-Client-Host")) found_host = std.mem.eql(u8, host, header.value);
        if (std.ascii.eqlIgnoreCase(header.name, "X-Hub-Harness-Version")) found_version = std.mem.eql(u8, harness_version, header.value);
    }
    try std.testing.expect(found_host and found_version);
    var listed = try parse(alloc, tmp.dir, &.{ "--pi-profile", path, "--hub-context", context, "--list-models", "deepseek-v4.1-flash" }, .{ .home = home });
    defer listed.deinit(alloc);
    try std.testing.expect(listed == .list_models);
    try std.testing.expect(std.mem.indexOf(u8, listed.list_models, "hub  ") != null);
    try std.testing.expect(std.mem.indexOf(u8, listed.list_models, "deepseek/deepseek-v4.1-flash") != null);
    try tmp.dir.deleteFile(iog.get(), "config/providers.json");
    var config_copy = try state.copyConfig(alloc);
    defer config_copy.deinit();
    try std.testing.expect(config_copy.findModel("hub", "deepseek/deepseek-v4.1-flash") != null);
    const listing = try selectedModelListText(alloc, selected.run.profile.?.profile_dir, selected.run.profile.?.models_path, state, "deepseek-v4.1-flash", home, .{});
    defer alloc.free(listing);
    try std.testing.expect(std.mem.indexOf(u8, listing, "deepseek/deepseek-v4.1-flash") != null);
}

/// The body the selected-profile listing sweep runs: parse the command and
/// check the printed table.
fn selectedModelListCase(a: std.mem.Allocator, dir: std.Io.Dir, profile_path: []const u8) !void {
    var command = try parse(a, dir, &.{ "--pi-profile", profile_path, "--no-config", "--list-models", "only-in-selected" }, .{ .home = profile_path });
    defer command.deinit(a);
    try std.testing.expect(command == .list_models);
    try std.testing.expect(std.mem.indexOf(u8, command.list_models, "\nselected  only-in-selected") != null);
}

/// Counts the blocks the listing body asks for.
///
/// Resizes and remaps are forwarded to the inner allocator, so the count shows
/// how many times the body had to ask for a new block instead of growing one
/// in place.
const ListingBlockCounter = struct {
    inner: std.mem.Allocator,
    count: usize = 0,

    fn allocator(self: *ListingBlockCounter) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }
    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *ListingBlockCounter = @ptrCast(@alignCast(ctx));
        self.count += 1;
        return self.inner.rawAlloc(len, alignment, ret_addr);
    }
    fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        const self: *ListingBlockCounter = @ptrCast(@alignCast(ctx));
        return self.inner.rawResize(memory, alignment, new_len, ret_addr);
    }
    fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const self: *ListingBlockCounter = @ptrCast(@alignCast(ctx));
        return self.inner.rawRemap(memory, alignment, new_len, ret_addr);
    }
    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *ListingBlockCounter = @ptrCast(@alignCast(ctx));
        self.inner.rawFree(memory, alignment, ret_addr);
    }
};

test "selected profile model listing asks for the same number of blocks on every heap layout" {
    // The allocation-failure sweep above needs the listing body to have a
    // fixed number of allocation points. A block that grows in place on one
    // heap layout and is copied to a new block on another changes that number,
    // and the sweep then reaches its nominated failure point on one run and not
    // on the next, which it reports as error.NondeterministicMemoryUsage. Count
    // the blocks the body asks for under several heap layouts; the count must
    // not move.
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try iog.writeFile(tmp.dir, "models.json", "{\"providers\":{\"selected\":{\"baseUrl\":\"https://selected.invalid/v1\",\"api\":\"openai-completions\",\"apiKey\":\"selected-key\",\"models\":[{\"id\":\"only-in-selected\",\"name\":\"\"}]}}}");
    const home = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    var counts: [8]usize = undefined;
    for (&counts, 0..) |*count, layout| {
        var counter = ListingBlockCounter{ .inner = alloc };
        // A block of another size before the body moves the heap around, so
        // the layouts differ in whether an in-place growth would fit.
        const pad = try alloc.alloc(u8, layout * 64 + 1);
        defer alloc.free(pad);
        try selectedModelListCase(counter.allocator(), tmp.dir, home);
        count.* = counter.count;
    }
    for (counts, 0..) |count, layout| {
        std.testing.expectEqual(counts[0], count) catch |err| {
            std.debug.print("heap layout {d} asked for {d} blocks, layout 0 asked for {d}\n", .{ layout, count, counts[0] });
            return err;
        };
    }
}

test "selected profile model listing uses the explicit models path" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try iog.writeFile(tmp.dir, "models.json", "{\"providers\":{\"selected\":{\"baseUrl\":\"https://selected.invalid/v1\",\"api\":\"openai-completions\",\"apiKey\":\"selected-key\",\"models\":[{\"id\":\"only-in-selected\",\"name\":\"\"}]}}}");
    const path = try iog.realpathAlloc(alloc, tmp.dir, "models.json");
    defer alloc.free(path);
    const home = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    const listing = try selectedModelListText(alloc, null, path, null, "only-in-selected", home, .{});
    defer alloc.free(listing);
    try (@import("ohsnap"){}).snap(@src(),
        \\[]u8
        \\  "PROVIDER  MODEL             CONTEXT  MAX-OUT  THINKING  IMAGES
        \\selected  only-in-selected  -        -        no        no
        \\"
    ).expectEqual(listing);
    try std.testing.checkAllAllocationFailures(alloc, selectedModelListCase, .{ tmp.dir, home });
    try iog.writeFile(tmp.dir, "models.json", "{broken");
    try std.testing.expectError(error.InvalidModels, selectedModelListText(alloc, null, path, null, null, home, .{}));
}

test "PI140-P15-list-models-availability" {
    // A profile with two providers: one has a credential, one has none. The
    // listing names the models pz can call, so only the credentialed
    // provider's models are printed, and the search runs against that same
    // set.
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try iog.writeFile(tmp.dir, "models.json",
        \\{"providers":{
        \\ "stub":{"baseUrl":"http://127.0.0.1:18150/v1","api":"openai-completions","apiKey":"not-needed",
        \\   "models":[{"id":"stub-1","name":"Stub 1","contextWindow":128000,"maxTokens":8192,"reasoning":true}]},
        \\ "noauth":{"baseUrl":"http://127.0.0.1:18150/v1","api":"openai-completions",
        \\   "models":[{"id":"noauth-1","name":"No Auth 1"}]}}}
    );
    const home = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);

    var listed = try parse(alloc, tmp.dir, &.{ "--pi-profile", home, "--no-config", "--list-models" }, .{ .home = home });
    defer listed.deinit(alloc);
    try std.testing.expect(listed == .list_models);
    const listing = listed.list_models;
    // The credentialed provider's model is listed, in pi's table.
    try std.testing.expect(std.mem.indexOf(u8, listing, "stub-1") != null);
    try std.testing.expect(std.mem.indexOf(u8, listing, "PROVIDER") != null);
    try std.testing.expect(std.mem.indexOf(u8, listing, "MAX-OUT") != null);
    try std.testing.expect(std.mem.indexOf(u8, listing, "128K") != null);
    // The provider without a credential is not: pz cannot call it.
    try std.testing.expect(std.mem.indexOf(u8, listing, "noauth-1") == null);
    // A credential is never printed.
    try std.testing.expect(std.mem.indexOf(u8, listing, "not-needed") == null);

    // The search matches the same set.
    var searched = try parse(alloc, tmp.dir, &.{ "--pi-profile", home, "--no-config", "--list-models", "stub" }, .{ .home = home });
    defer searched.deinit(alloc);
    try std.testing.expect(searched == .list_models);
    try std.testing.expect(std.mem.indexOf(u8, searched.list_models, "stub-1") != null);
    try std.testing.expect(std.mem.indexOf(u8, searched.list_models, "noauth-1") == null);

    // A needle that names only a model pz cannot call matches nothing.
    var unmatched = try parse(alloc, tmp.dir, &.{ "--pi-profile", home, "--no-config", "--list-models", "noauth" }, .{ .home = home });
    defer unmatched.deinit(alloc);
    try std.testing.expect(unmatched == .list_models);
    // The row is what is gone. The no-match line names the needle the user
    // typed, and the needle here is the unavailable provider's own name, so
    // the check is on the model id and on the absence of a table.
    try std.testing.expect(std.mem.indexOf(u8, unmatched.list_models, "noauth-1") == null);
    try std.testing.expect(std.mem.indexOf(u8, unmatched.list_models, "PROVIDER") == null);
    try std.testing.expect(std.mem.indexOf(u8, unmatched.list_models, "No models match") != null);
}

test "selected profile model listing asks for the same blocks whether a block may grow in place" {
    // The sweep above needs the listing body to have a fixed number of
    // allocation points. A block that grows in place on one heap layout and
    // is copied to a new block on another changes that number, and the sweep
    // then reaches its nominated failure point on one run and not on the
    // next, which it reports as error.NondeterministicMemoryUsage. The
    // comparison below runs the body with an allocator that grants every
    // growth and with one that refuses every growth: the number of blocks
    // the body asks for must be the same both times.
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try iog.writeFile(tmp.dir, "models.json", "{\"providers\":{\"selected\":{\"baseUrl\":\"https://selected.invalid/v1\",\"api\":\"openai-completions\",\"apiKey\":\"selected-key\",\"models\":[{\"id\":\"only-in-selected\",\"name\":\"\"}]}}}");
    const home = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    try alloc_layout.expectSameBlockCount(alloc, selectedModelListCase, .{ tmp.dir, home });
}

test "selected profile CLI run owns defaults and honors explicit model thinking" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try iog.makePath(tmp.dir, "selected");
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "selected/settings.json", .data =
        \\{"defaultProvider":"hub","defaultModel":"chosen","defaultThinkingLevel":"max"}
    });
    const home = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    const path = try std.fs.path.join(alloc, &.{ home, "selected" });
    defer alloc.free(path);
    var selected = try parse(alloc, tmp.dir, &.{ "--pi-profile", path, "--print", "hi" }, .{ .home = home });
    defer selected.deinit(alloc);
    var explicit = try parse(alloc, tmp.dir, &.{ "--pi-profile", path, "--print", "--model", "explicit", "--thinking", "low", "hi" }, .{ .home = home });
    defer explicit.deinit(alloc);
    try std.testing.expect(selected == .run and explicit == .run);
    try std.testing.expect(selected.run.profile != null);
    const summary = try std.fmt.allocPrint(alloc, "{s}/{s}/{s};{s}/{s}", .{
        selected.run.cfg.provider, selected.run.cfg.model, @tagName(selected.run.thinking), explicit.run.cfg.model, @tagName(explicit.run.thinking),
    });
    defer alloc.free(summary);
    try (@import("ohsnap"){}).snap(@src(),
        \\[]u8
        \\  "hub/chosen/max;explicit/low"
    ).expectEqual(summary);
}

test "W5J: the help text says what --verbose does" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var help_cmd = try parse(std.testing.allocator, tmp.dir, &.{"--help"}, .{});
    defer help_cmd.deinit(std.testing.allocator);
    switch (help_cmd) {
        .help => |txt| {
            // pi's words (args.ts:314): "Force verbose startup (overrides
            // quietStartup setting)". The help has to describe what the
            // flag does, not what it used to do.
            try std.testing.expect(std.mem.indexOf(u8, txt, "Force verbose startup (overrides quietStartup setting)") != null);
        },
        else => return error.TestUnexpectedResult,
    }
}

test "cli returns upgrade command" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var cmd = try parse(std.testing.allocator, tmp.dir, &.{"--upgrade"}, .{});
    defer cmd.deinit(std.testing.allocator);
    try std.testing.expect(cmd == .upgrade);
}

test "cli mode dispatch uses config mode when mode flag absent" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(iog.get(), ".pz");
    try tmp.dir.writeFile(iog.get(), .{
        .sub_path = config.auto_cfg_path,
        .data = "{\"mode\":\"print\"}",
    });

    var cmd = try parse(std.testing.allocator, tmp.dir, &.{ "--prompt", "ship" }, .{});
    defer cmd.deinit(std.testing.allocator);

    switch (cmd) {
        .run => |run| {
            try std.testing.expect(run.mode == .print);
            try std.testing.expect(run.prompt != null);
            try std.testing.expectEqualStrings("ship", run.prompt.?);
        },
        else => return error.TestUnexpectedResult,
    }
}

test "cli config-driven json mode does not require prompt" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(iog.get(), ".pz");
    try tmp.dir.writeFile(iog.get(), .{
        .sub_path = config.auto_cfg_path,
        .data = "{\"mode\":\"json\",\"model\":\"cfg-model\",\"provider\":\"cfg-provider\"}",
    });

    var cmd = try parse(std.testing.allocator, tmp.dir, &.{}, .{});
    defer cmd.deinit(std.testing.allocator);

    switch (cmd) {
        .run => |run| {
            try std.testing.expect(run.mode == .json);
            try std.testing.expect(run.prompt == null);
            try std.testing.expectEqualStrings("cfg-model", run.cfg.model);
            try std.testing.expectEqualStrings("cfg-provider", run.cfg.provider);
        },
        else => return error.TestUnexpectedResult,
    }
}

test "cli mode dispatch applies mode flag over config and env" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(iog.get(), ".pz");
    try tmp.dir.writeFile(iog.get(), .{
        .sub_path = config.auto_cfg_path,
        .data = "{\"mode\":\"print\"}",
    });

    var cmd = try parse(std.testing.allocator, tmp.dir, &.{"--tui"}, .{
        .mode = "print",
    });
    defer cmd.deinit(std.testing.allocator);

    switch (cmd) {
        .run => |run| try std.testing.expect(run.mode == .tui),
        else => return error.TestUnexpectedResult,
    }
}

test "cli propagates session and tool selections to run command" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var cmd = try parse(std.testing.allocator, tmp.dir, &.{ "--continue", "--tools", "read,bash" }, .{});
    defer cmd.deinit(std.testing.allocator);

    switch (cmd) {
        .run => |run| {
            try std.testing.expect(std.meta.activeTag(run.session) == .cont);
            try std.testing.expect(!run.no_session);
            try std.testing.expectEqual(
                @import("../core.zig").tools.builtin.mask_read |
                    @import("../core.zig").tools.builtin.mask_bash,
                run.tool_mask,
            );
        },
        else => return error.TestUnexpectedResult,
    }
}

test "list-models renders the built-in table, and a search narrows it" {
    const alloc = std.testing.allocator;

    // Every listed id is the product's own: it resolves back to the entry the
    // registry prices and resolves against, under the same provider.
    try std.testing.expect(builtin_model_ids.len > 0);
    for (builtin_model_ids) |id| {
        const info = core_models.findModel(id) orelse return error.TestUnexpectedResult;
        try std.testing.expectEqualStrings(id, info.name);
    }

    const all = try listModelsText(alloc, null, null);
    defer alloc.free(all);
    try std.testing.expect(std.mem.startsWith(u8, all, "PROVIDER"));
    for (builtin_model_ids) |id| {
        const info = core_models.findModel(id).?;
        try std.testing.expect(std.mem.indexOf(u8, all, id) != null);
        // The provider column comes from the registry, not from a second copy.
        try std.testing.expect(std.mem.indexOf(u8, all, @tagName(info.provider)) != null);
    }

    const claude = try listModelsText(alloc, null, "claude");
    defer alloc.free(claude);
    try std.testing.expect(std.mem.indexOf(u8, claude, "claude-opus-4") != null);
    try std.testing.expect(std.mem.indexOf(u8, claude, "gpt-4o") == null);

    // An unknown search is an explicit empty result, not a silent full listing.
    const none = try listModelsText(alloc, null, "definitely-not-a-model");
    defer alloc.free(none);
    try std.testing.expectEqualStrings(
        "No models match \"definitely-not-a-model\".\n",
        none,
    );

    // A malformed search is a hard error: it never degrades into "list all".
    try std.testing.expectError(error.EmptyPattern, listModelsText(alloc, null, "anthropic/"));
}

test "cli carries the thinking level of a --model suffix to the run" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var cmd = try parse(std.testing.allocator, tmp.dir, &.{ "--model", "gpt-x:high" }, .{});
    defer cmd.deinit(std.testing.allocator);
    switch (cmd) {
        .run => |run| try std.testing.expectEqual(Args.ThinkingLevel.high, run.thinking),
        else => return error.TestUnexpectedResult,
    }
}

test "session-undo: CLI marks only explicit model provider and thinking choices" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeProjectSettings(tmp.dir, "{\"model\":\"configured\",\"provider\":\"configured\",\"defaultThinkingLevel\":\"high\"}");
    const cases = [_]struct { argv: []const []const u8, model: bool, provider: bool, thinking: bool }{
        .{ .argv = &.{}, .model = false, .provider = false, .thinking = false },
        .{ .argv = &.{ "--model", "chosen" }, .model = true, .provider = false, .thinking = false },
        .{ .argv = &.{ "--provider", "chosen" }, .model = false, .provider = true, .thinking = false },
        .{ .argv = &.{ "--thinking", "off" }, .model = false, .provider = false, .thinking = true },
        .{ .argv = &.{ "--model", "chosen:low" }, .model = true, .provider = false, .thinking = true },
    };
    for (cases) |case| {
        var cmd = try parse(alloc, tmp.dir, case.argv, .{});
        defer cmd.deinit(alloc);
        switch (cmd) {
            .run => |run| {
                try std.testing.expectEqual(case.model, run.model_set);
                try std.testing.expectEqual(case.provider, run.provider_set);
                try std.testing.expectEqual(case.thinking, run.thinking_set);
            },
            else => return error.TestUnexpectedResult,
        }
    }
}

/// Write a project settings file with the given content.
fn writeProjectSettings(dir: std.Io.Dir, data: []const u8) !void {
    try dir.createDirPath(iog.get(), ".pz");
    try dir.writeFile(iog.get(), .{ .sub_path = config.auto_cfg_path, .data = data });
}

test "w5s: the thinking level of pi's defaultThinkingLevel is the level of the run" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try writeProjectSettings(tmp.dir, "{\"defaultThinkingLevel\": \"high\"}");

    var cmd = try parse(std.testing.allocator, tmp.dir, &.{}, .{});
    defer cmd.deinit(std.testing.allocator);
    switch (cmd) {
        .run => |run| try std.testing.expectEqual(Args.ThinkingLevel.high, run.thinking),
        else => return error.TestUnexpectedResult,
    }
}

test "w5s: --thinking wins over pi's defaultThinkingLevel" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try writeProjectSettings(tmp.dir, "{\"defaultThinkingLevel\": \"high\"}");

    var cmd = try parse(std.testing.allocator, tmp.dir, &.{ "--thinking", "low" }, .{});
    defer cmd.deinit(std.testing.allocator);
    switch (cmd) {
        .run => |run| try std.testing.expectEqual(Args.ThinkingLevel.low, run.thinking),
        else => return error.TestUnexpectedResult,
    }
}

test "w5s: the tools of pi's defaultTools are the tools of the run" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try writeProjectSettings(tmp.dir, "{\"defaultTools\": [\"read\", \"bash\"]}");

    var cmd = try parse(std.testing.allocator, tmp.dir, &.{}, .{});
    defer cmd.deinit(std.testing.allocator);
    switch (cmd) {
        .run => |run| try std.testing.expectEqual(
            core.tools.builtin.mask_read | core.tools.builtin.mask_bash,
            run.tool_mask,
        ),
        else => return error.TestUnexpectedResult,
    }
}

test "w5s: --tools wins over pi's defaultTools" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try writeProjectSettings(tmp.dir, "{\"defaultTools\": [\"read\", \"bash\"]}");

    var cmd = try parse(std.testing.allocator, tmp.dir, &.{ "--tools", "write" }, .{});
    defer cmd.deinit(std.testing.allocator);
    switch (cmd) {
        .run => |run| try std.testing.expectEqual(core.tools.builtin.mask_write, run.tool_mask),
        else => return error.TestUnexpectedResult,
    }
}

/// The offline flag of one command line, or the parse error it raised.
fn offlineOf(alloc: std.mem.Allocator, dir: std.Io.Dir, argv: []const []const u8, env: config.Env) !bool {
    var cmd = try parse(alloc, dir, argv, env);
    defer cmd.deinit(alloc);
    return switch (cmd) {
        .run => |run| run.offline,
        else => error.TestUnexpectedResult,
    };
}

fn expectToolListMask(text: []const u8, comptime maskForName: fn ([]const u8) ?u16) !u16 {
    var names = std.mem.tokenizeAny(u8, text, ", \n");
    var bit: u5 = 0;
    var seen: u16 = 0;
    while (names.next()) |name| : (bit += 1) {
        const mask = maskForName(name) orelse return error.TestUnexpectedResult;
        try std.testing.expectEqual(@as(u16, 1) << @intCast(bit), mask);
        seen |= mask;
    }
    return seen;
}

test "the help lists every tool the registry has" {
    const builtin = core.tools.builtin;
    // The registry is the truth: one mask bit per tool. The help must name the
    // same set, in bit order (its list wraps over the option column). A tool the
    // help does not name is a tool the user cannot ask for.
    const start = std.mem.indexOf(u8, help_text, "read,write,") orelse return error.TestUnexpectedResult;
    const end = std.mem.indexOfPos(u8, help_text, start, "\n  -nt,") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(builtin.mask_all, try expectToolListMask(help_text[start..end], builtin.maskForName));
}

test "CA1F help tool counter accepts all 16 mask bits" {
    const FullRegistry = struct {
        fn maskForName(name: []const u8) ?u16 {
            if (name.len != 1) return null;
            const bit = std.mem.indexOfScalar(u8, "abcdefghijklmnop", name[0]) orelse return null;
            return @as(u16, 1) << @intCast(bit);
        }
    };
    try std.testing.expectEqual(@as(u16, 0xffff), try expectToolListMask("a,b,c,d,e,f,g,h,i,j,k,l,m,n,o,p", FullRegistry.maskForName));
}

test "--offline drops the web tool, refuses --upgrade and keeps the other tools" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const alloc = std.testing.allocator;
    const tools = core.tools.builtin;

    var cmd = try parse(alloc, tmp.dir, &.{"--offline"}, .{});
    defer cmd.deinit(alloc);
    switch (cmd) {
        .run => |run| {
            try std.testing.expect(run.offline);
            try std.testing.expectEqual(@as(u16, 0), run.tool_mask & tools.mask_web);
            try std.testing.expect((run.tool_mask & tools.mask_read) != 0);
        },
        else => return error.TestUnexpectedResult,
    }

    // Online, the web tool stays in the mask.
    var online = try parse(alloc, tmp.dir, &.{}, .{});
    defer online.deinit(alloc);
    switch (online) {
        .run => |run| {
            try std.testing.expect(!run.offline);
            try std.testing.expect((run.tool_mask & tools.mask_web) != 0);
        },
        else => return error.TestUnexpectedResult,
    }

    try std.testing.expectError(
        error.OfflineUpgradeRefused,
        parse(alloc, tmp.dir, &.{ "--offline", "--upgrade" }, .{}),
    );
}

test "PI_OFFLINE and PZ_OFFLINE: 1 and true are offline, 0 and empty are not, anything else is refused" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const alloc = std.testing.allocator;

    try std.testing.expect(try offlineOf(alloc, tmp.dir, &.{}, .{ .pz_offline = "1" }));
    try std.testing.expect(try offlineOf(alloc, tmp.dir, &.{}, .{ .pi_offline = "TRUE" }));
    try std.testing.expect(!(try offlineOf(alloc, tmp.dir, &.{}, .{ .pz_offline = "0" })));
    try std.testing.expect(!(try offlineOf(alloc, tmp.dir, &.{}, .{ .pi_offline = "" })));
    try std.testing.expectError(
        error.InvalidOfflineEnv,
        offlineOf(alloc, tmp.dir, &.{}, .{ .pz_offline = "maybe" }),
    );
    // The flag alone is enough, whatever the env says.
    try std.testing.expect(try offlineOf(alloc, tmp.dir, &.{"--offline"}, .{ .pi_offline = "0" }));
}

test "--offline refuses a configured syslog forwarder rather than sending audit events" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const alloc = std.testing.allocator;

    // Syslog is a global setting: it lives in <home>/.pz/settings.json.
    try tmp.dir.createDirPath(iog.get(), "home/.pz");
    try tmp.dir.writeFile(iog.get(), .{
        .sub_path = "home/.pz/settings.json",
        .data = "{\"syslog_host\":\"127.0.0.1\",\"syslog_port\":514}",
    });
    const home = try tmp.dir.realPathFileAlloc(iog.get(), "home", alloc);
    defer alloc.free(home);
    const env: config.Env = .{ .home = home };

    try std.testing.expectError(
        error.OfflineSyslogConflict,
        parse(alloc, tmp.dir, &.{"--offline"}, env),
    );

    var cmd = try parse(alloc, tmp.dir, &.{}, env);
    defer cmd.deinit(alloc);
    switch (cmd) {
        .run => |run| try std.testing.expect(run.cfg.syslog_fwd != null),
        else => return error.TestUnexpectedResult,
    }
}

test "a malformed --models pattern exits 2; other errors keep exit 1" {
    try std.testing.expectEqual(@as(u8, 2), exitCodeFor(error.EmptyPattern));
    try std.testing.expectEqual(@as(u8, 2), exitCodeFor(error.EmptyList));
    try std.testing.expectEqual(@as(u8, 2), exitCodeFor(error.MissingModelsValue));
    try std.testing.expectEqual(@as(u8, 1), exitCodeFor(error.InvalidThinking));
    try std.testing.expectEqual(@as(u8, 1), exitCodeFor(error.OfflineUpgradeRefused));
    try std.testing.expectEqual(@as(u8, 1), exitCodeFor(error.InvalidOfflineEnv));
}

test "list-models adds the models.json rows after the built-ins" {
    const alloc = std.testing.allocator;
    var custom = try models_json.parse(alloc,
        \\{"localmock":{"baseUrl":"http://127.0.0.1:9/v1","api":"openai-completions","models":[{"id":"mock-7b"}]}}
    );
    defer custom.deinit();

    const all = try listModelsText(alloc, custom, null);
    defer alloc.free(all);
    try std.testing.expect(std.mem.indexOf(u8, all, "localmock") != null);
    try std.testing.expect(std.mem.indexOf(u8, all, "mock-7b") != null);
    try std.testing.expect(std.mem.indexOf(u8, all, "claude-opus-4") != null);

    // A search narrows the combined table down to the user's own row.
    const found = try listModelsText(alloc, custom, "mock-7b");
    defer alloc.free(found);
    try std.testing.expect(std.mem.indexOf(u8, found, "mock-7b") != null);
    try std.testing.expect(std.mem.indexOf(u8, found, "claude-opus-4") == null);
}

test "list-models reads the models.json under home: missing adds nothing, broken is an error" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(iog.get(), "home/.pz");
    const home = try tmp.dir.realPathFileAlloc(iog.get(), "home", alloc);
    defer alloc.free(home);

    try std.testing.expect((try loadCustomModels(alloc, home)) == null);

    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "home/.pz/models.json", .data = "{not json" });
    try std.testing.expectError(error.SyntaxError, loadCustomModels(alloc, home));

    try tmp.dir.writeFile(iog.get(), .{
        .sub_path = "home/.pz/models.json",
        .data = "{\"localmock\":{\"baseUrl\":\"http://127.0.0.1:9/v1\",\"api\":\"openai-completions\",\"models\":[{\"id\":\"mock-7b\"}]}}",
    });
    var cfg = (try loadCustomModels(alloc, home)).?;
    defer cfg.deinit();
    try std.testing.expectEqualStrings("localmock", cfg.providers[0].name);
}

test "the help text lists the package commands" {
    try std.testing.expect(std.mem.indexOf(u8, help_text, "install <source>") != null);
    try std.testing.expect(std.mem.indexOf(u8, help_text, "remove <source>") != null);
    try std.testing.expect(std.mem.indexOf(u8, help_text, "config [-l]") != null);
    try std.testing.expect(std.mem.indexOf(u8, help_text, "update [source|self]") != null);
    // `pz --list-models` is a model lister, not the package list.
    try std.testing.expect(std.mem.indexOf(u8, help_text, "list                        List the installed resource packages") != null);
}

/// A character of a long option name: a letter, a digit or a dash.
fn isLongNameChar(c: u8) bool {
    return (c >= 'a' and c <= 'z') or (c >= '0' and c <= '9') or c == '-';
}

/// Every long option name the help text mentions.
///
/// The bare `--` is the end of the options, not a name, so it is left out.
fn helpLongOptionNames(alloc: std.mem.Allocator, out: *std.ArrayList([]const u8)) !void {
    // Only the Options section lists the global parser's flags; a command's own
    // flags (`session import --from`) belong to that command's parser.
    var i: usize = (std.mem.indexOf(u8, help_text, "\nOptions:\n") orelse return error.TestUnexpectedResult) + 1;
    while (i + 2 < help_text.len) {
        if (help_text[i] != '-' or help_text[i + 1] != '-') {
            i += 1;
            continue;
        }
        // The name starts with a letter or a digit; the bare `--` does not.
        const first = help_text[i + 2];
        if (!((first >= 'a' and first <= 'z') or (first >= '0' and first <= '9'))) {
            i += 1;
            continue;
        }
        var j = i + 2;
        while (j < help_text.len and isLongNameChar(help_text[j])) j += 1;
        try out.append(alloc, help_text[i..j]);
        i = j;
    }
}

/// Whether the global parser knows this long option name.
///
/// A flag that wants a value says so with its own error; only the "unknown
/// argument" refusal means the parser does not know the name.
fn parserKnowsLongOption(name: []const u8) bool {
    const argv = [_][]const u8{name};
    _ = Args.parse(&argv) catch |err| return err != error.UnknownArg;
    return true;
}

/// Every long option name the global parser accepts.
///
/// The names are read from the parser's own source, so a flag that is added
/// there shows up here without anybody having to remember it. The source is
/// embedded rather than read from the disk, so the test does not depend on
/// the working directory.
///
/// Every long name the source mentions is a candidate; the parser itself
/// decides which ones it knows, so the names that belong to another command
/// (`pz install --local`) and the names that only a test uses are left out.
fn parserLongOptionNames(alloc: std.mem.Allocator, out: *std.ArrayList([]const u8)) !void {
    const source = @embedFile("args.zig");
    var i: usize = 0;
    while (i + 4 <= source.len) {
        if (source[i] != '"' or source[i + 1] != '-' or source[i + 2] != '-') {
            i += 1;
            continue;
        }
        // The literal has to be the name and nothing else: "--name".
        var j = i + 3;
        while (j < source.len and isLongNameChar(source[j])) j += 1;
        if (j == i + 3 or j >= source.len or source[j] != '"') {
            i += 1;
            continue;
        }
        const name = source[i + 1 .. j];
        if (parserKnowsLongOption(name)) try out.append(alloc, name);
        i = j + 1;
    }
}

/// The names of a list, sorted and without the repeats.
fn sortedUniqueNames(alloc: std.mem.Allocator, names: *std.ArrayList([]const u8)) ![]const []const u8 {
    std.mem.sort([]const u8, names.items, {}, struct {
        fn lt(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.lt);
    var out: std.ArrayList([]const u8) = .empty;
    errdefer out.deinit(alloc);
    for (names.items) |name| {
        if (out.items.len == 0 or !std.mem.eql(u8, out.items[out.items.len - 1], name)) {
            try out.append(alloc, name);
        }
    }
    return out.toOwnedSlice(alloc);
}

// The help and the parser must know the same long options.
//
// A flag the parser accepts but the help does not mention is a hole: the
// user cannot find it. A flag the help mentions but the parser does not know
// is a lie: the user types it and pz refuses it. The two sets are compared,
// so neither can drift away from the other.
test "the help text and the parser know the same long options" {
    const alloc = std.testing.allocator;

    var help_names: std.ArrayList([]const u8) = .empty;
    defer help_names.deinit(alloc);
    try helpLongOptionNames(alloc, &help_names);

    for (Args.internal_options) |name| {
        for (help_names.items) |known| try std.testing.expect(!std.mem.eql(u8, known, name));
        try help_names.append(alloc, name);
    }

    var parser_names: std.ArrayList([]const u8) = .empty;
    defer parser_names.deinit(alloc);
    try parserLongOptionNames(alloc, &parser_names);

    const help_set = try sortedUniqueNames(alloc, &help_names);
    defer alloc.free(help_set);
    const parser_set = try sortedUniqueNames(alloc, &parser_names);
    defer alloc.free(parser_set);

    var hi: usize = 0;
    var pi: usize = 0;
    while (true) {
        if (hi == help_set.len and pi == parser_set.len) break;
        if (hi == help_set.len) {
            std.debug.print("the parser accepts {s}, but the help text does not mention it\n", .{parser_set[pi]});
            return error.TestUnexpectedResult;
        }
        if (pi == parser_set.len) {
            std.debug.print("the help text mentions {s}, but the parser does not know it\n", .{help_set[hi]});
            return error.TestUnexpectedResult;
        }
        switch (std.mem.order(u8, help_set[hi], parser_set[pi])) {
            .eq => {
                hi += 1;
                pi += 1;
            },
            .lt => {
                std.debug.print("the help text mentions {s}, but the parser does not know it\n", .{help_set[hi]});
                return error.TestUnexpectedResult;
            },
            .gt => {
                std.debug.print("the parser accepts {s}, but the help text does not mention it\n", .{parser_set[pi]});
                return error.TestUnexpectedResult;
            },
        }
    }
}

// The help must not claim a behaviour pz does not have.
//
// The wording is free to change; what may not come back is a claim that is
// false.
test "the help text does not claim behaviours pz does not have" {
    // `--resume` opens the session picker. It is not `--continue`.
    try std.testing.expect(std.mem.indexOf(u8, help_text, "Resume most recent session") == null);
    // pz is pure Zig and has no in-process extension host: `-e` names MCP
    // server definitions.
    try std.testing.expect(std.mem.indexOf(u8, help_text, "Load an extension file") == null);
    // `--no-extensions` starts no MCP server at all.
    try std.testing.expect(std.mem.indexOf(u8, help_text, "Disable extension discovery") == null);
}

test "cli parse carries ca_file from config" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(iog.get(), ".pz");
    try tmp.dir.writeFile(iog.get(), .{
        .sub_path = config.auto_cfg_path,
        .data = "{\"ca_file\":\"/etc/pz/cli.pem\"}",
    });

    var cmd = try parse(std.testing.allocator, tmp.dir, &.{}, .{});
    defer cmd.deinit(std.testing.allocator);

    switch (cmd) {
        .run => |run| {
            try std.testing.expect(run.cfg.ca_file != null);
            try std.testing.expectEqualStrings("/etc/pz/cli.pem", run.cfg.ca_file.?);
        },
        else => return error.TestUnexpectedResult,
    }
}

test "w3a cli the piped stdin is the prompt of a print run" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "in.txt", .data = "hello from stdin\n" });
    const file = try tmp.dir.openFile(iog.get(), "in.txt", .{});
    defer file.close(iog.get());

    const got = (try readPipedInput(std.testing.allocator, file)) orelse return error.TestUnexpectedResult;
    defer std.testing.allocator.free(got);
    try std.testing.expectEqualStrings("hello from stdin", got);
}

test "w3a cli an empty piped stdin is nothing" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "in.txt", .data = "\n \n" });
    const file = try tmp.dir.openFile(iog.get(), "in.txt", .{});
    defer file.close(iog.get());

    try std.testing.expect((try readPipedInput(std.testing.allocator, file)) == null);
}

test "JSON-STDIN a json run with -p takes the piped stdin as one message" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    profile_review_stdin = "first line\n\nthird line";
    defer profile_review_stdin = null;

    // `-p` asks for one turn, wherever it stands on the command line.
    for ([_][]const []const u8{ &.{ "--mode", "json", "-p" }, &.{ "-p", "--mode", "json" } }) |argv| {
        var cmd = try parse(alloc, tmp.dir, argv, .{});
        defer cmd.deinit(alloc);
        try std.testing.expectEqual(Args.Mode.json, cmd.run.mode);
        try std.testing.expect(cmd.run.prompt == null);
        try std.testing.expect(cmd.run.one_message);
        try std.testing.expectEqualStrings("first line\n\nthird line", cmd.run.stdin_text orelse return error.TestUnexpectedResult);
    }

    // A prompt of the run's own wins, and the pipe is left alone.
    var named = try parse(alloc, tmp.dir, &.{ "--mode", "json", "-p", "hi" }, .{});
    defer named.deinit(alloc);
    try std.testing.expectEqualStrings("hi", named.run.prompt.?);
    try std.testing.expect(named.run.stdin_text == null);

    // Without `-p` a native json run reads its prompts itself, line by line.
    var lines = try parse(alloc, tmp.dir, &.{ "--mode", "json" }, .{});
    defer lines.deinit(alloc);
    try std.testing.expect(!lines.run.one_message);
    try std.testing.expect(lines.run.stdin_text == null);

    // rpc reads its requests from stdin, whatever else is on the line.
    var rpc = try parse(alloc, tmp.dir, &.{ "--mode", "rpc", "-p" }, .{});
    defer rpc.deinit(alloc);
    try std.testing.expect(!rpc.run.one_message);
    try std.testing.expect(rpc.run.stdin_text == null);
}

test "w3a cli refuses an @file argument in rpc mode" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try std.testing.expectError(
        error.FileArgInRpcMode,
        parse(std.testing.allocator, tmp.dir, &.{ "--mode", "rpc", "@notes.md" }, .{}),
    );
}

test "w3a cli the mode of a run follows the flag over the piped stdin" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    // A mode that was asked for is never replaced by the print mode.
    const parsed = try Args.parse(&.{ "--mode", "json" });
    var cfg = config.Config{
        .mode = .tui,
        .model = try std.testing.allocator.dupe(u8, "m"),
        .provider = try std.testing.allocator.dupe(u8, "p"),
        .session_dir = try std.testing.allocator.dupe(u8, "s"),
    };
    defer cfg.deinit(std.testing.allocator);
    try std.testing.expect(selectModeWithTtys(parsed, cfg, false, true) == .json);
}

test "CLI-MODE the run mode follows Pi's resolveAppMode when --mode and -p are combined" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var cfg = config.Config{
        .mode = .tui,
        .model = try std.testing.allocator.dupe(u8, "m"),
        .provider = try std.testing.allocator.dupe(u8, "p"),
        .session_dir = try std.testing.allocator.dupe(u8, "s"),
    };
    defer cfg.deinit(std.testing.allocator);

    // Pi v1.4.0 `main.js:81-92`: rpc wins, then json, then print. Both
    // terminals are present here, so only the flags can make the run headless.
    const json = try Args.parse(&.{ "--mode", "json", "-p", "hi" });
    try std.testing.expectEqual(Args.Mode.json, selectModeWithTtys(json, cfg, true, true));
    const reversed = try Args.parse(&.{ "-p", "--mode", "json", "hi" });
    try std.testing.expectEqual(Args.Mode.json, selectModeWithTtys(reversed, cfg, true, true));
    const rpc = try Args.parse(&.{ "--mode", "rpc", "-p" });
    try std.testing.expectEqual(Args.Mode.rpc, selectModeWithTtys(rpc, cfg, true, true));
    const text = try Args.parse(&.{ "--mode", "text", "-p", "hi" });
    try std.testing.expectEqual(Args.Mode.print, selectModeWithTtys(text, cfg, true, true));
}

test "P20C-win a run that names its mode never probes a terminal" {
    const alloc = std.testing.allocator;
    var cfg = config.Config{
        .mode = .tui,
        .model = try alloc.dupe(u8, "m"),
        .provider = try alloc.dupe(u8, "p"),
        .session_dir = try alloc.dupe(u8, "s"),
    };
    defer cfg.deinit(alloc);

    // The child agent mode runs its turn as a print run (`app/child.zig`), and
    // that mode is on the command line. The probe must not happen: the child's
    // stdin is the RPC channel, with the watcher's read pending on it, and on
    // Windows a probe of that handle waits for that read (P20C).
    const print_run = try Args.parse(&.{ "-p", "the child task" });
    const named_before = tty_probes;
    try std.testing.expectEqual(Args.Mode.print, selectModeForRun(print_run, cfg));
    try std.testing.expectEqual(named_before, tty_probes);

    // A run that leaves the mode open still asks: there the probe decides.
    const native = try Args.parse(&.{"hello"});
    const open_before = tty_probes;
    const mode = selectModeForRun(native, cfg);
    try std.testing.expect(mode == .print or mode == .tui);
    try std.testing.expect(tty_probes > open_before);
}

test "P20C-win the command line of a child agent never probes a terminal" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(iog.get(), "home/profile");
    const home = try iog.realpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    const profile = try iog.realpathAlloc(alloc, tmp.dir, "home/profile");
    defer alloc.free(profile);
    // What `child.runTurn` puts together, for a parent with a profile and for
    // one without. A probe here is a child that never starts on Windows.
    const base = [_][]const u8{ "--mode", "json", "--prompt", "the child task", "--no-session" };
    for ([_][]const []const u8{ &(base ++ [_][]const u8{ "--pi-profile", profile }), &(base ++ [_][]const u8{"--native"}) }) |argv| {
        const before = tty_probes;
        var cmd = try parse(alloc, tmp.dir, argv, .{ .home = home });
        defer cmd.deinit(alloc);
        try std.testing.expectEqualStrings("the child task", cmd.run.prompt.?);
        try std.testing.expectEqual(before, tty_probes);
    }
}

test "PI140-P55-redirected-stdout" {
    // Pi v1.4.0 `main.js:82-92` (`resolveAppMode`): a run whose stdout is not a
    // terminal prints one turn instead of drawing the TUI (CLI-08). A Pi
    // profile run follows that rule; the native TUI is pz's own surface.
    const alloc = std.testing.allocator;
    var cfg = config.Config{
        .mode = .tui,
        .model = try alloc.dupe(u8, "m"),
        .provider = try alloc.dupe(u8, "p"),
        .session_dir = try alloc.dupe(u8, "s"),
    };
    defer cfg.deinit(alloc);

    const profile = try Args.parse(&.{ "--pi-profile", "/tmp/profile" });
    const native = try Args.parse(&.{});

    // A redirected stdout: print mode, not the TUI.
    try std.testing.expectEqual(Args.Mode.print, selectModeWithTtys(profile, cfg, true, false));
    // A piped stdin: print mode too, as pi decides it.
    try std.testing.expectEqual(Args.Mode.print, selectModeWithTtys(profile, cfg, false, true));
    // Two terminals: the TUI.
    try std.testing.expectEqual(Args.Mode.tui, selectModeWithTtys(profile, cfg, true, true));
    // A mode that was asked for is never replaced.
    const json = try Args.parse(&.{ "--pi-profile", "/tmp/profile", "--mode", "json" });
    try std.testing.expectEqual(Args.Mode.json, selectModeWithTtys(json, cfg, false, false));
    // `--resume` opens the session picker before the run, and the picker is a
    // terminal surface of its own: the TUI stays.
    const picker = try Args.parse(&.{ "--pi-profile", "/tmp/profile", "-r" });
    try std.testing.expectEqual(Args.Mode.tui, selectModeWithTtys(picker, cfg, true, false));
    // A native run keeps the pz rule: the TUI is pz's own surface.
    try std.testing.expectEqual(Args.Mode.tui, selectModeWithTtys(native, cfg, true, false));

    // The picker is drawn on stderr, so stdout stays clean.
    try std.testing.expect(tuiDrawsOnStderr(true, false));
    try std.testing.expect(!tuiDrawsOnStderr(true, true));
    try std.testing.expect(!tuiDrawsOnStderr(false, false));
}

noinline fn profileReviewMovedParse(alloc: std.mem.Allocator, dir: std.Io.Dir, argv: []const []const u8, home: []const u8) !Command {
    var original = try parse(alloc, dir, argv, .{ .home = home });
    const moved = original;
    @memset(std.mem.asBytes(&original), 0xa5);
    std.mem.doNotOptimizeAway(&original);
    return moved;
}

noinline fn profileReviewOverwriteStack() void {
    var poison: [128 * 1024]u8 = undefined;
    @memset(&poison, 0xa5);
    std.mem.doNotOptimizeAway(&poison);
}

test "PI_R1 F1 moved Command resource descriptors survive parser stack overwrite" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try iog.makePath(tmp.dir, "selected");
    try iog.makePath(tmp.dir, "skill a");
    try iog.makePath(tmp.dir, "skill b");
    try iog.writeFile(tmp.dir, "skill a/SKILL.md", "---\nname: lifetime-a\ndescription: A\n---\nA\n");
    try iog.writeFile(tmp.dir, "skill b/SKILL.md", "---\nname: lifetime-b\ndescription: B\n---\nB\n");
    try iog.writeFile(tmp.dir, "a.md", "Prompt A\n");
    try iog.writeFile(tmp.dir, "b.md", "Prompt B\n");
    const home = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    var paths: [7][]u8 = undefined;
    var initialized: usize = 0;
    defer for (paths[0..initialized]) |path| alloc.free(path);
    for ([_][]const u8{ "selected", "skill a", "skill b", "a.md", "b.md", "a.json", "b.json" }, 0..) |relative, i| {
        paths[i] = try std.fs.path.join(alloc, &.{ home, relative });
        initialized += 1;
    }
    var command = try profileReviewMovedParse(alloc, tmp.dir, &.{ "--pi-profile", paths[0], "--skill", paths[1], "--skill", paths[2], "--prompt-template", paths[3], "--prompt-template", paths[4], "--theme", paths[5], "--theme", paths[6], "--no-themes", "--no-extensions", "--print", "hi" }, home);
    defer command.deinit(alloc);
    profileReviewOverwriteStack();
    const lists = [_][]const []const u8{ command.run.skill_paths, command.run.prompt_template_paths, command.run.theme_paths };
    for (lists, 0..) |list, i| {
        try std.testing.expectEqual(@as(usize, 2), list.len);
        for (list, 0..) |path, j| {
            const expected = paths[1 + i * 2 + j];
            try std.testing.expectEqual(expected.len, path.len);
            try std.testing.expectEqualStrings(expected, path);
        }
    }
    var resources = try @import("resources.zig").discover(alloc, .{ .skill_paths = command.run.skill_paths, .project_trusted = false, .named_templates = command.run.prompt_templates });
    defer resources.deinit(alloc);
    const summary = try std.fmt.allocPrint(alloc, "{d}/{d}/{d}/{d}", .{ resources.skills.len, resources.named.len, command.run.theme_paths.len, command.run.profile.?.resources.len });
    defer alloc.free(summary);
    try (@import("ohsnap"){}).snap(@src(),
        \\[]u8
        \\  "2/2/2/4"
    ).expectEqual(summary);
}

const ProfileReviewThemeOom = struct {
    configured_dark: bool = false,
    requested_light: bool = false,
    dupe_attempts: usize = 0,
};

var profile_review_theme_oom: ?*ProfileReviewThemeOom = null;

// Inject only the replacement allocation failure to exercise the caller's
// registered Config.deinit cleanup with its previously owned theme intact.
fn profileReviewDupeTheme(alloc: std.mem.Allocator, name: []const u8) ![]u8 {
    if (@import("builtin").is_test) {
        if (profile_review_theme_oom) |probe| {
            probe.dupe_attempts += 1;
            return error.OutOfMemory;
        }
    }
    return alloc.dupe(u8, name);
}

fn profileReviewThemeAllocationCase(alloc: std.mem.Allocator, dir: std.Io.Dir, home: []const u8) !void {
    var command = try parse(alloc, dir, &.{ "--pi-profile", home, "--use-theme", "light", "--no-themes", "--no-extensions", "--print", "hi" }, .{ .home = home, .theme = "dark" });
    defer command.deinit(alloc);
}

fn profileReviewDescriptorAllocationCase(alloc: std.mem.Allocator, dir: std.Io.Dir, home: []const u8) !void {
    var command = try parse(alloc, dir, &.{ "--pi-profile", home, "--skill", "absent-skill-a", "--skill", "absent-skill-b", "--prompt-template", "absent-prompt-a.md", "--prompt-template", "absent-prompt-b.md", "--theme", "absent-theme-a.json", "--theme", "absent-theme-b.json", "--no-themes", "--no-extensions", "--print", "hi" }, .{ .home = home });
    defer command.deinit(alloc);
}

test "PI_R1 F1 explicit descriptor ownership handles all allocation failures" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try iog.realpathAlloc(std.testing.allocator, tmp.dir, ".");
    defer std.testing.allocator.free(home);
    try std.testing.checkAllAllocationFailures(std.testing.allocator, profileReviewDescriptorAllocationCase, .{ tmp.dir, home });
}

test "PI_R1 F1 explicit descriptor ownership asks for the same blocks whether a block may grow in place" {
    // The sweep above needs the body to have a fixed number of allocation
    // points: a block that grows in place on one heap layout and is copied to
    // a new block on another changes that number, and the sweep then reaches
    // its nominated failure point on one run and not on the next, which it
    // reports as error.NondeterministicMemoryUsage. The number of blocks the
    // body asks for must not depend on whether a growth is granted.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try iog.realpathAlloc(std.testing.allocator, tmp.dir, ".");
    defer std.testing.allocator.free(home);
    try alloc_layout.expectSameBlockCount(std.testing.allocator, profileReviewDescriptorAllocationCase, .{ tmp.dir, home });
}

test "PI_R1 F3 configured theme replacement allocation ownership" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try iog.makePath(tmp.dir, ".pz");
    try iog.writeFile(tmp.dir, ".pz/settings.json", "{\"theme\":\"dark\"}");
    const home = try iog.realpathAlloc(std.testing.allocator, tmp.dir, ".");
    defer std.testing.allocator.free(home);
    // Establish the replacement precondition independently of parse's final theme.
    const parsed = try Args.parse(&.{"--no-themes"});
    var configured = try config.discoverWithBaseline(std.testing.allocator, tmp.dir, parsed, .{ .home = home, .theme = "dark" }, .{ .model = "selected" });
    defer configured.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("dark", configured.theme orelse return error.TestUnexpectedResult);
    try std.testing.checkAllAllocationFailures(std.testing.allocator, profileReviewThemeAllocationCase, .{ tmp.dir, home });
}

test "PI_R1 F3 configured theme replacement asks for the same blocks whether a block may grow in place" {
    // The sweep above needs the body to have a fixed number of allocation
    // points: a block that grows in place on one heap layout and is copied to
    // a new block on another changes that number, and the sweep then reaches
    // its nominated failure point on one run and not on the next, which it
    // reports as error.NondeterministicMemoryUsage. The number of blocks the
    // body asks for must not depend on whether a growth is granted.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try iog.makePath(tmp.dir, ".pz");
    try iog.writeFile(tmp.dir, ".pz/settings.json", "{\"theme\":\"dark\"}");
    const home = try iog.realpathAlloc(std.testing.allocator, tmp.dir, ".");
    defer std.testing.allocator.free(home);
    try alloc_layout.expectSameBlockCount(std.testing.allocator, profileReviewThemeAllocationCase, .{ tmp.dir, home });
}

test "PI_R1 F3 configured theme replacement forced OutOfMemory releases config once" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    var probe: ProfileReviewThemeOom = .{};
    profile_review_theme_oom = &probe;
    defer profile_review_theme_oom = null;
    var command = parse(alloc, tmp.dir, &.{ "--pi-profile", home, "--no-config", "--use-theme", "light", "--no-themes", "--no-extensions", "--print", "hi" }, .{ .home = home, .theme = "dark" }) catch |err| {
        try std.testing.expectEqual(error.OutOfMemory, err);
        const summary = try std.fmt.allocPrint(alloc, "{}/{}/{d}", .{ probe.configured_dark, probe.requested_light, probe.dupe_attempts });
        defer alloc.free(summary);
        try (@import("ohsnap"){}).snap(@src(),
            \\[]u8
            \\  "true/true/1"
        ).expectEqual(summary);
        return;
    };
    defer command.deinit(alloc);
    return error.TestUnexpectedResult;
}

fn profileReviewLateTemplateCase(alloc: std.mem.Allocator, dir: std.Io.Dir, home: []const u8, template: []const u8, stdin_case: bool) !void {
    const argv: []const []const u8 = if (stdin_case)
        &.{ "--pi-profile", home, "--no-config", "--no-themes", "--no-extensions", "--append-system-prompt", "append-a", "--append-system-prompt", "append-b", "--prompt-template", template }
    else
        &.{ "--pi-profile", home, "--no-config", "--no-themes", "--no-extensions", "--print", "--append-system-prompt", "append-a", "--append-system-prompt", "append-b", "--prompt-template", template, "joined", "prompt" };
    var command = try parse(alloc, dir, argv, .{ .home = home, .mode = if (stdin_case) "print" else null });
    defer command.deinit(alloc);
    // Pi 1.4.0 reports a template file it cannot parse as a warning diagnostic
    // and keeps going, so the command line reaches its end here; the sweep
    // above still meets the allocation failures of the later steps, and the
    // joined prompt and the appended text are released at each of them.
    try std.testing.expectEqual(@as(usize, 1), command.run.prompt_template_diagnostics.len);
    try std.testing.expect(std.mem.endsWith(u8, command.run.prompt_template_diagnostics[0].path, "bad.md"));
}

test "P20-A an append-system-prompt value too long for a file name is the text itself" {
    const alloc = std.testing.allocator;
    const long: [5000]u8 = @splat('x');
    try std.testing.expect((try readPromptFile(alloc, &long)) == null);
    const lines: [40][]const u8 = @splat("guidance line");
    const body = try std.mem.join(alloc, "\n", &lines);
    defer alloc.free(body);
    const overlay = try std.fmt.allocPrint(alloc, "<pi-subagents-refinement agent=\"worker\">\n{s}\n</pi-subagents-refinement>", .{body});
    defer alloc.free(overlay);
    try std.testing.expect((try readPromptFile(alloc, overlay)) == null);
}

test "PI_R1 F3 joined prompt and append cleanup before later template failure" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try iog.writeFile(tmp.dir, "bad.md", "\xff");
    const home = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    const template = try std.fs.path.join(alloc, &.{ home, "bad.md" });
    defer alloc.free(template);
    try std.testing.checkAllAllocationFailures(alloc, profileReviewLateTemplateCase, .{ tmp.dir, home, template, false });
}

test "PI_R1 F3 joined prompt and append cleanup asks for the same blocks whether a block may grow in place" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try iog.writeFile(tmp.dir, "bad.md", "\xff");
    const home = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    const template = try std.fs.path.join(alloc, &.{ home, "bad.md" });
    defer alloc.free(template);
    try alloc_layout.expectSameBlockCount(alloc, profileReviewLateTemplateCase, .{ tmp.dir, home, template, false });
}

test "PI_R1 F3 piped stdin and append cleanup before later template failure" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try iog.writeFile(tmp.dir, "bad.md", "\xff");
    const home = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    const template = try std.fs.path.join(alloc, &.{ home, "bad.md" });
    defer alloc.free(template);
    profile_review_stdin = "owned piped input";
    defer profile_review_stdin = null;
    try std.testing.checkAllAllocationFailures(alloc, profileReviewLateTemplateCase, .{ tmp.dir, home, template, true });
}

test "PI_R1 F3 piped stdin and append cleanup asks for the same blocks whether a block may grow in place" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try iog.writeFile(tmp.dir, "bad.md", "\xff");
    const home = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    const template = try std.fs.path.join(alloc, &.{ home, "bad.md" });
    defer alloc.free(template);
    profile_review_stdin = "owned piped input";
    defer profile_review_stdin = null;
    try alloc_layout.expectSameBlockCount(alloc, profileReviewLateTemplateCase, .{ tmp.dir, home, template, true });
}

test "PI_R1 F5 prompt literal absence differs from existing denied file" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try iog.writeFile(tmp.dir, "prompt.txt", "owned file content");
    const path = try iog.realpathAlloc(alloc, tmp.dir, "prompt.txt");
    defer alloc.free(path);
    const missing = try std.fs.path.join(alloc, &.{ path, "ordinary absent literal" });
    defer alloc.free(missing);
    try std.testing.expect((try readPromptFile(alloc, missing)) == null);
    profile_review_denied_prompt = path;
    defer profile_review_denied_prompt = null;
    try std.testing.expectError(error.AccessDenied, readPromptFile(alloc, path));
}

test "SYSPROMPT-LIT a prompt value that cannot name a file is the text itself" {
    const alloc = std.testing.allocator;
    // Pi decides with `existsSync` (`resource-loader.js:100-114`), which is false
    // for every path error: a name too long, a newline, a NUL, characters no
    // Windows path may hold.
    const long: [5000]u8 = @splat('a');
    const component: [300]u8 = @splat('b');
    const slashed = try std.mem.concat(alloc, u8, &.{ &component, "/c" });
    defer alloc.free(slashed);
    for ([_][]const u8{ &long, slashed, "one\ntwo", "what? *this* <is> | \"it\"", "left\x00right", "C:\\no\\such\\dir\\file.md" }) |value| {
        try std.testing.expect((try readPromptFile(alloc, value)) == null);
    }
    // A value that names an existing file is the file.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try iog.writeFile(tmp.dir, "prompt.txt", "owned file content");
    const path = try iog.realpathAlloc(alloc, tmp.dir, "prompt.txt");
    defer alloc.free(path);
    const text = (try readPromptFile(alloc, path)) orelse return error.TestUnexpectedResult;
    defer alloc.free(text);
    try std.testing.expectEqualStrings("owned file content", text);
}

fn profileReviewPromptAllocationCase(alloc: std.mem.Allocator, path: []const u8) anyerror!void {
    const text = (try readPromptFile(alloc, path)) orelse return error.TestUnexpectedResult;
    defer alloc.free(text);
    try std.testing.expectEqualStrings("owned file content", text);
}

test "PI_R1 F5 prompt read allocation failure cannot become literal text" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try iog.writeFile(tmp.dir, "prompt.txt", "owned file content");
    const path = try iog.realpathAlloc(std.testing.allocator, tmp.dir, "prompt.txt");
    defer std.testing.allocator.free(path);
    try std.testing.checkAllAllocationFailures(std.testing.allocator, profileReviewPromptAllocationCase, .{path});
}

test "PI_R1 F5 prompt read asks for the same blocks whether a block may grow in place" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try iog.writeFile(tmp.dir, "prompt.txt", "owned file content");
    const path = try iog.realpathAlloc(std.testing.allocator, tmp.dir, "prompt.txt");
    defer std.testing.allocator.free(path);
    try alloc_layout.expectSameBlockCount(std.testing.allocator, profileReviewPromptAllocationCase, .{path});
}

test "PI_R1 F5 oversized existing prompt file is an error" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const large = try alloc.alloc(u8, max_prompt_file_bytes + 1);
    defer alloc.free(large);
    @memset(large, 'p');
    try iog.writeFile(tmp.dir, "large.txt", large);
    const path = try iog.realpathAlloc(alloc, tmp.dir, "large.txt");
    defer alloc.free(path);
    try std.testing.expectError(error.StreamTooLong, readPromptFile(alloc, path));
}

fn profileReviewWriteTheme(dir: std.Io.Dir, path: []const u8, name: []const u8, accent: []const u8) !void {
    const json = try tui_theme.completeThemeJson(std.testing.allocator, name, &.{.{ "accent", accent }});
    defer std.testing.allocator.free(json);
    try iog.writeFile(dir, path, json);
}

test "PI_R1 F4 selected and package themes with spaces are consumed" {
    const alloc = std.testing.allocator;
    tui_theme.resetLoaded();
    defer tui_theme.resetLoaded();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try iog.makePath(tmp.dir, "selected profile/themes");
    try iog.makePath(tmp.dir, "selected profile/npm/node_modules/theme-pkg/theme dir");
    try iog.writeFile(tmp.dir, "selected profile/settings.json", "{\"packages\":[\"npm:theme-pkg\"]}");
    try iog.writeFile(tmp.dir, "selected profile/npm/node_modules/theme-pkg/package.json", "{\"name\":\"theme-pkg\",\"version\":\"1.0.0\",\"pi\":{\"themes\":[\"theme dir/package theme.json\"]}}");
    try profileReviewWriteTheme(tmp.dir, "selected profile/themes/profile theme.json", "pi-r1-selected", "\"#112233\"");
    try profileReviewWriteTheme(tmp.dir, "selected profile/npm/node_modules/theme-pkg/theme dir/package theme.json", "pi-r1-package", "\"#445566\"");
    const home = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    const selected = try std.fs.path.join(alloc, &.{ home, "selected profile" });
    defer alloc.free(selected);
    var command = try parse(alloc, tmp.dir, &.{ "--pi-profile", selected, "--no-extensions", "--no-approve", "--print", "hi" }, .{ .home = home });
    defer command.deinit(alloc);
    const one = tui_theme.find("pi-r1-selected") orelse return error.TestUnexpectedResult;
    const two = tui_theme.find("pi-r1-package") orelse return error.TestUnexpectedResult;
    const summary = try std.fmt.allocPrint(alloc, "{x}/{x}", .{ one.accent.rgb, two.accent.rgb });
    defer alloc.free(summary);
    try (@import("ohsnap"){}).snap(@src(),
        \\[]u8
        \\  "112233/445566"
    ).expectEqual(summary);
}

test "PI_R1 F4 selected theme discovery isolates malformed default user themes" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try iog.makePath(tmp.dir, "selected");
    try iog.makePath(tmp.dir, ".pz/themes");
    try iog.writeFile(tmp.dir, ".pz/themes/unrelated.json", "{malformed default user theme");
    const home = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    const selected = try std.fs.path.join(alloc, &.{ home, "selected" });
    defer alloc.free(selected);
    var command = try parse(alloc, tmp.dir, &.{ "--pi-profile", selected, "--no-extensions", "--no-approve", "--print", "hi" }, .{ .home = home });
    defer command.deinit(alloc);
}

test "PI_R1 F4 null project trust excludes malformed project theme" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try iog.makePath(tmp.dir, "selected");
    try iog.makePath(tmp.dir, ".pz/themes");
    try iog.writeFile(tmp.dir, ".pz/themes/unapproved.json", "{malformed unapproved project theme");
    const home = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    const selected = try std.fs.path.join(alloc, &.{ home, "selected" });
    defer alloc.free(selected);
    var cwd = try @import("../core/tools/path_guard.zig").CwdGuard.enter(tmp.dir);
    defer cwd.deinit();
    // No --approve and no --no-approve: null is the case under review.
    var command = try parse(alloc, tmp.dir, &.{ "--pi-profile", selected, "--no-extensions", "--print", "hi" }, .{ .home = selected });
    defer command.deinit(alloc);
}

test "PI_R1 F4 explicitly approved project theme overrides selected theme" {
    const alloc = std.testing.allocator;
    tui_theme.resetLoaded();
    defer tui_theme.resetLoaded();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try iog.makePath(tmp.dir, "selected/themes");
    try iog.makePath(tmp.dir, ".pz/themes");
    try profileReviewWriteTheme(tmp.dir, "selected/themes/same.json", "pi-r1-override", "\"#112233\"");
    try profileReviewWriteTheme(tmp.dir, ".pz/themes/same.json", "pi-r1-override", "\"#778899\"");
    const home = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    const selected = try std.fs.path.join(alloc, &.{ home, "selected" });
    defer alloc.free(selected);
    var cwd = try @import("../core/tools/path_guard.zig").CwdGuard.enter(tmp.dir);
    defer cwd.deinit();
    var command = try parse(alloc, tmp.dir, &.{ "--pi-profile", selected, "--approve", "--no-extensions", "--print", "hi" }, .{ .home = selected });
    defer command.deinit(alloc);
    const theme = tui_theme.find("pi-r1-override") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u24, 0x778899), theme.accent.rgb);
}

test "PI_R1 F4 no themes suppresses configured paths" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try iog.makePath(tmp.dir, "selected");
    try iog.makePath(tmp.dir, ".pz");
    try iog.writeFile(tmp.dir, "bad-theme.json", "{invalid theme");
    const home = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    const bad = try std.fs.path.join(alloc, &.{ home, "bad-theme.json" });
    defer alloc.free(bad);
    const settings = try std.json.Stringify.valueAlloc(alloc, .{ .themes = &[_][]const u8{bad} }, .{});
    defer alloc.free(settings);
    try iog.writeFile(tmp.dir, ".pz/settings.json", settings);
    const selected = try std.fs.path.join(alloc, &.{ home, "selected" });
    defer alloc.free(selected);
    var command = try parse(alloc, tmp.dir, &.{ "--pi-profile", selected, "--no-themes", "--no-extensions", "--print", "hi" }, .{ .home = home });
    defer command.deinit(alloc);
}

test "PI_R1 F4 metadata failure cannot publish candidate theme registry" {
    const alloc = std.testing.allocator;
    tui_theme.resetLoaded();
    defer tui_theme.resetLoaded();
    try tui_theme.register("pi-r1-prior", tui_theme.light);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try iog.makePath(tmp.dir, "selected");
    try iog.makePath(tmp.dir, ".pz");
    try profileReviewWriteTheme(tmp.dir, "candidate.json", "pi-r1-candidate", "\"#112233\"");
    const home = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    const candidate = try std.fs.path.join(alloc, &.{ home, "candidate.json" });
    defer alloc.free(candidate);
    const settings = try std.json.Stringify.valueAlloc(alloc, .{ .themes = &[_][]const u8{candidate} }, .{});
    defer alloc.free(settings);
    try iog.writeFile(tmp.dir, ".pz/settings.json", settings);
    try iog.writeFile(tmp.dir, "bad-context.json", "{invalid metadata");
    const context = try std.fs.path.join(alloc, &.{ home, "bad-context.json" });
    defer alloc.free(context);
    const selected = try std.fs.path.join(alloc, &.{ home, "selected" });
    defer alloc.free(selected);
    if (parse(alloc, tmp.dir, &.{ "--pi-profile", selected, "--hub-context", context, "--no-extensions", "--no-approve", "--print", "hi" }, .{ .home = home })) |value| {
        var unexpected = value;
        unexpected.deinit(alloc);
        return error.TestUnexpectedResult;
    } else |err| try std.testing.expectEqual(error.InvalidContext, err);
    const summary = try std.fmt.allocPrint(alloc, "{}/{}/{d}", .{ tui_theme.resolves("pi-r1-prior"), tui_theme.resolves("pi-r1-candidate"), tui_theme.loaded().len });
    defer alloc.free(summary);
    try (@import("ohsnap"){}).snap(@src(),
        \\[]u8
        \\  "true/false/1"
    ).expectEqual(summary);
}

test "PI_R1 F4 no themes suppresses selected package project and CLI sources" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    for ([_][]const u8{ "selected/themes", "selected/npm/node_modules/theme-pkg", ".pz/themes" }) |path| try iog.makePath(tmp.dir, path);
    try iog.writeFile(tmp.dir, "selected/settings.json", "{\"packages\":[\"npm:theme-pkg\"]}");
    try iog.writeFile(tmp.dir, "selected/npm/node_modules/theme-pkg/package.json", "{\"name\":\"theme-pkg\",\"version\":\"1.0.0\",\"pi\":{\"themes\":[\"bad.json\"]}}");
    for ([_][]const u8{ "selected/themes/bad.json", "selected/npm/node_modules/theme-pkg/bad.json", ".pz/themes/bad.json", "explicit.json" }) |path| try iog.writeFile(tmp.dir, path, "{invalid theme sentinel");
    const home = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    const selected = try iog.realpathAlloc(alloc, tmp.dir, "selected");
    defer alloc.free(selected);
    const explicit = try iog.realpathAlloc(alloc, tmp.dir, "explicit.json");
    defer alloc.free(explicit);
    var command = try parse(alloc, tmp.dir, &.{ "--pi-profile", selected, "--approve", "--no-config", "--no-themes", "--no-extensions", "--theme", explicit, "--print", "hi" }, .{ .home = home });
    defer command.deinit(alloc);
}

fn profileReviewAtomicThemeCase(alloc: std.mem.Allocator, dir: std.Io.Dir, home: []const u8, theme_path: []const u8, template_path: []const u8) anyerror!void {
    // Reject remaps consistently: SafeAllocator bucket state otherwise changes
    // whether list finalization makes an allocation between sweep passes.
    var stable = std.testing.FailingAllocator.init(alloc, .{ .resize_fail_index = 0 });
    const stable_alloc = stable.allocator();
    // The sweep runs the body more than once, and a pass that reaches the end
    // publishes the candidate theme; every pass starts from the registry the
    // fixture describes.
    tui_theme.resetLoaded();
    try tui_theme.register("pi-r1-prior", tui_theme.light);
    const parsed = parse(stable_alloc, dir, &.{ "--pi-profile", home, "--no-config", "--no-approve", "--no-extensions", "--theme", theme_path, "--prompt-template", template_path, "--print", "hi" }, .{ .home = home }) catch |err| {
        var buf: [64]u8 = undefined;
        const summary = try std.fmt.bufPrint(&buf, "{}/{}/{d}", .{ tui_theme.resolves("pi-r1-prior"), tui_theme.resolves("pi-r1-late-candidate"), tui_theme.loaded().len });
        try (@import("ohsnap"){}).snap(@src(),
            \\[]u8
            \\  "true/false/1"
        ).expectEqual(summary);
        // A failure between the candidate's preparation and its publication
        // leaves the registry as it was. Pi 1.4.0 no longer fails the command
        // line for a template it cannot parse, so a failed allocation inside
        // the load is what still reaches here.
        return err;
    };
    var command = parsed;
    defer command.deinit(stable_alloc);
    // The bad template is a diagnostic: the run finishes and publishes.
    try std.testing.expectEqual(@as(usize, 1), command.run.prompt_template_diagnostics.len);
    try std.testing.expect(tui_theme.resolves("pi-r1-late-candidate"));
}

test "PI_R1 F4 late resource and allocation failures preserve prior theme registry" {
    const alloc = std.testing.allocator;
    tui_theme.resetLoaded();
    defer tui_theme.resetLoaded();
    try tui_theme.register("pi-r1-prior", tui_theme.light);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try profileReviewWriteTheme(tmp.dir, "candidate.json", "pi-r1-late-candidate", "\"#112233\"");
    try iog.writeFile(tmp.dir, "bad-template.md", "\xff");
    const home = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    const theme_path = try iog.realpathAlloc(alloc, tmp.dir, "candidate.json");
    defer alloc.free(theme_path);
    const template_path = try iog.realpathAlloc(alloc, tmp.dir, "bad-template.md");
    defer alloc.free(template_path);
    try std.testing.checkAllAllocationFailures(alloc, profileReviewAtomicThemeCase, .{ tmp.dir, home, theme_path, template_path });
}

test "PI_R1 F4 late resource and allocation failures ask for the same blocks whether a block may grow in place" {
    const alloc = std.testing.allocator;
    tui_theme.resetLoaded();
    defer tui_theme.resetLoaded();
    try tui_theme.register("pi-r1-prior", tui_theme.light);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try profileReviewWriteTheme(tmp.dir, "candidate.json", "pi-r1-late-candidate", "\"#112233\"");
    try iog.writeFile(tmp.dir, "bad-template.md", "\xff");
    const home = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    const theme_path = try iog.realpathAlloc(alloc, tmp.dir, "candidate.json");
    defer alloc.free(theme_path);
    const template_path = try iog.realpathAlloc(alloc, tmp.dir, "bad-template.md");
    defer alloc.free(template_path);
    try alloc_layout.expectSameBlockCount(alloc, profileReviewAtomicThemeCase, .{ tmp.dir, home, theme_path, template_path });
}

test "PI_R1 F4 published theme outlives preparation allocator" {
    const alloc = std.testing.allocator;
    tui_theme.resetLoaded();
    defer tui_theme.resetLoaded();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try profileReviewWriteTheme(tmp.dir, "candidate.json", "pi-r1-durable", "\"#112233\"");
    const home = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    const theme_path = try iog.realpathAlloc(alloc, tmp.dir, "candidate.json");
    defer alloc.free(theme_path);
    {
        var arena = std.heap.ArenaAllocator.init(alloc);
        defer arena.deinit();
        var command = try parse(arena.allocator(), tmp.dir, &.{ "--pi-profile", home, "--no-config", "--no-approve", "--no-extensions", "--theme", theme_path, "--print", "hi" }, .{ .home = home });
        defer command.deinit(arena.allocator());
    }
    const retained = tui_theme.find("pi-r1-durable") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u24, 0x112233), retained.accent.rgb);
}

test "PI_R1 F6 effective Hub provider without model prepares smart route and explicit models win" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try iog.makePath(tmp.dir, "selected");
    try iog.makePath(tmp.dir, "config");
    try iog.writeFile(tmp.dir, "selected/settings.json", "{\"defaultProvider\":\"hub\"}");
    try iog.writeFile(tmp.dir, "config/providers.json", "{\"providers\":[{\"name\":\"lane\",\"models\":[\"explicit\",\"native\"],\"models_detailed\":[{\"id\":\"explicit\",\"context_length\":9000,\"max_output_tokens\":1500},{\"id\":\"native\",\"context_length\":9000,\"max_output_tokens\":1500}]}]}");
    const home = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    const selected = try std.fs.path.join(alloc, &.{ home, "selected" });
    defer alloc.free(selected);
    const context = try std.fs.path.join(alloc, &.{ home, "context.json" });
    defer alloc.free(context);
    const raw = try std.json.Stringify.valueAlloc(alloc, .{ .connection = .{ .instance_dir = home, .credential = .{ .automatic_local = home } } }, .{});
    defer alloc.free(raw);
    try iog.writeFile(tmp.dir, "context.json", raw);
    var from_profile = try parse(alloc, tmp.dir, &.{ "--pi-profile", selected, "--hub-context", context, "--thinking", "off", "--no-themes", "--no-extensions", "--print", "hi" }, .{ .home = home });
    defer from_profile.deinit(alloc);
    try iog.writeFile(tmp.dir, "selected/settings.json", "{}");
    var from_cli = try parse(alloc, tmp.dir, &.{ "--pi-profile", selected, "--provider", "hub", "--hub-context", context, "--thinking", "off", "--no-themes", "--no-extensions", "--print", "hi" }, .{ .home = home });
    defer from_cli.deinit(alloc);
    var native = try parse(alloc, tmp.dir, &.{ "--pi-profile", selected, "--provider", "hub", "--hub-context", context, "--thinking", "off", "--no-themes", "--no-extensions", "--print", "hi" }, .{ .home = home, .model = "native" });
    defer native.deinit(alloc);
    var explicit = try parse(alloc, tmp.dir, &.{ "--pi-profile", selected, "--provider", "hub", "--model", "explicit", "--hub-context", context, "--thinking", "off", "--no-themes", "--no-extensions", "--print", "hi" }, .{ .home = home, .model = "native" });
    defer explicit.deinit(alloc);
    var listed = try parse(alloc, tmp.dir, &.{ "--pi-profile", selected, "--provider", "hub", "--hub-context", context, "--thinking", "off", "--no-themes", "--no-extensions", "--list-models" }, .{ .home = home });
    defer listed.deinit(alloc);
    const summary = try std.fmt.allocPrint(alloc, "{s}/{s}/{s}/{s}/{}", .{ from_profile.run.prepared_hub.?.prepared.request.model, from_cli.run.prepared_hub.?.prepared.request.model, native.run.prepared_hub.?.prepared.request.model, explicit.run.prepared_hub.?.prepared.request.model, std.mem.indexOf(u8, listed.list_models, "hub-auto") != null });
    defer alloc.free(summary);
    try (@import("ohsnap"){}).snap(@src(),
        \\[]u8
        \\  "hub-auto/hub-auto/native/explicit/true"
    ).expectEqual(summary);
}

test "CA1W a Pi profile run keeps the raw tool lists, the appends and the package environment" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try iog.makePath(tmp.dir, "selected");
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "selected/settings.json", .data = "{}" });
    const home = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    const path = try std.fs.path.join(alloc, &.{ home, "selected" });
    defer alloc.free(path);
    const builtin = @import("../core.zig").tools.builtin;
    var cmd = try parse(alloc, tmp.dir, &.{
        "--pi-profile", path,       "--no-extensions",        "--tools", "read,powershell",
        "-xt",          "bash",     "--append-system-prompt", "a",       "--append-system-prompt",
        "b",            "--print",  "hi",
    }, .{ .home = home, .pi_package_dir = "D:/pi", .appdata = "C:/ad" });
    defer cmd.deinit(alloc);
    const run = switch (cmd) {
        .run => |value| value,
        else => return error.TestUnexpectedResult,
    };
    try std.testing.expectEqualStrings("read,powershell", run.tools_raw orelse return error.TestUnexpectedResult);
    try std.testing.expectEqualStrings("bash", run.exclude_tools_raw orelse return error.TestUnexpectedResult);
    try std.testing.expectEqual(@as(usize, 2), run.append_system_prompts.len);
    try std.testing.expectEqualStrings("a", run.append_system_prompts[0]);
    try std.testing.expectEqualStrings("b", run.append_system_prompts[1]);
    try std.testing.expectEqualStrings("D:/pi", run.pi_package_dir orelse return error.TestUnexpectedResult);
    try std.testing.expectEqualStrings("C:/ad", run.appdata orelse return error.TestUnexpectedResult);
    // Pi's tool order decides what is published, so neither mask narrows a profile run.
    try std.testing.expectEqual(builtin.mask_all, run.tool_mask);
    try std.testing.expectEqual(builtin.mask_all, run.tool_ceiling);
}

test "CA1W a run without a profile keeps pz's tool mask and has no Pi environment" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const builtin = @import("../core.zig").tools.builtin;
    var cmd = try parse(alloc, tmp.dir, &.{ "--tools", "read", "--print", "hi" }, .{});
    defer cmd.deinit(alloc);
    const run = switch (cmd) {
        .run => |value| value,
        else => return error.TestUnexpectedResult,
    };
    try std.testing.expectEqual(builtin.mask_read, run.tool_mask);
    try std.testing.expectEqualStrings("read", run.tools_raw orelse return error.TestUnexpectedResult);
    try std.testing.expectEqual(@as(usize, 0), run.append_system_prompts.len);
}

// Exercise the production inspect/prompt helpers without the secure profile-file adapter,
// whose existing statx dependency does not link on macOS with this Zig version.
fn inspectionProfile(alloc: std.mem.Allocator, root: []const u8) !pi_profile.Profile {
    const Reader = struct {
        fn read(_: *anyopaque, _: std.mem.Allocator, _: []const u8, _: usize) pi_profile.ReadError!?[]u8 {
            return null;
        }
    };
    var marker: u8 = 0;
    return pi_profile.prepare(alloc, .{
        .profile_dir = root,
        .home_dir = root,
        .project_dir = root,
        .settings_json = "{}",
    }, .{ .context = &marker, .readFn = Reader.read });
}

test "CA1F docs helpers: the inspection decodes a valid package file URL and the prompt does not name it" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    var profile = try inspectionProfile(alloc, home);
    defer profile.deinit();
    const parsed = try Args.parse(&.{ "--pi-profile", home });
    var resolved: plugin_enable.Resolved = .{ .alloc = alloc };
    defer resolved.deinit();
    const expected_root = if (@import("builtin").os.tag == .windows) "C:\\Pi Package" else "/C:/Pi Package";
    var inspect_root_matches = false;
    // The model is not sent to Pi's documentation, wherever it is.
    var prompt_names_root = false;
    const inspect_error: ?anyerror = if (inspectPiProfile(alloc, .{ .home = home, .pi_package_dir = "file:///C:/Pi%20Package" }, &parsed, &profile, &resolved)) |json| blk: {
        defer alloc.free(json);
        var decoded = try std.json.parseFromSlice(std.json.Value, alloc, json, .{});
        defer decoded.deinit();
        inspect_root_matches = std.mem.eql(u8, expected_root, decoded.value.object.get("pi_prompt").?.object.get("docs_root").?.string);
        break :blk null;
    } else |err| err;
    const cwd = try iog.cwdAlloc(alloc);
    defer alloc.free(cwd);
    const values: pi_mode.EnvValues = .{ .package_dir = "file:///C:/Pi%20Package" };
    const run_error: ?anyerror = if (pi_mode.buildPrompt(alloc, .{ .env = values.env() }, .{
        .cwd = cwd,
        .home = home,
        .profile = &profile,
        .trusted = false,
        .no_context_files = true,
        .no_skills = true,
        .active_tools = &.{},
    })) |value| blk: {
        var built = value;
        defer built.deinit();
        prompt_names_root = std.mem.indexOf(u8, built.text, expected_root) != null;
        break :blk null;
    } else |err| err;
    const note = if (inspect_error) |err| try report.cli(alloc, "inspect Pi profile", err) else try alloc.dupe(u8, "accepted");
    defer alloc.free(note);
    const summary = try std.fmt.allocPrint(alloc, "inspect={s}; run={s}; inspect_root={}; prompt_names_root={}; unset_note={}", .{
        if (inspect_error) |err| @errorName(err) else "accepted",
        if (run_error) |err| @errorName(err) else "accepted",
        inspect_root_matches,
        prompt_names_root,
        std.mem.indexOf(u8, note, "unset") != null,
    });
    defer alloc.free(summary);
    try (@import("ohsnap"){}).snap(@src(),
        \\[]u8
        \\  "inspect=accepted; run=accepted; inspect_root=true; prompt_names_root=false; unset_note=false"
    ).expectEqual(summary);
}

test "CA1F docs helpers: the inspection resolves a package folder from the cwd and keeps explicit tools" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    var profile = try inspectionProfile(alloc, home);
    defer profile.deinit();
    const parsed = try Args.parse(&.{ "-nt", "-t", "read", "--pi-profile", home });
    var resolved: plugin_enable.Resolved = .{ .alloc = alloc };
    defer resolved.deinit();
    const inspected = try inspectPiProfile(alloc, .{ .home = home, .pi_package_dir = "vendor/pi" }, &parsed, &profile, &resolved);
    defer alloc.free(inspected);
    var json = try std.json.parseFromSlice(std.json.Value, alloc, inspected, .{});
    defer json.deinit();
    const docs = json.value.object.get("pi_prompt").?.object;
    const cwd = try iog.cwdAlloc(alloc);
    defer alloc.free(cwd);
    const values: pi_mode.EnvValues = .{ .package_dir = "vendor/pi" };
    var built = try pi_mode.buildPrompt(alloc, .{ .env = values.env() }, .{
        .cwd = cwd,
        .home = home,
        .profile = &profile,
        .trusted = false,
        .no_context_files = true,
        .no_skills = true,
        .active_tools = &.{"read"},
    });
    defer built.deinit();
    const root = try std.fs.path.join(alloc, &.{ cwd, "vendor", "pi" });
    defer alloc.free(root);
    const active = try std.json.Stringify.valueAlloc(alloc, docs.get("active_tools").?, .{});
    defer alloc.free(active);
    const summary = try std.fmt.allocPrint(alloc, "source={s}; root={}; prompt_names_root={}; unset_note={}; no_tools={}; active={s}", .{
        docs.get("docs_source").?.string,
        std.mem.eql(u8, root, docs.get("docs_root").?.string),
        std.mem.indexOf(u8, built.text, root) != null,
        std.mem.indexOf(u8, inspected, "PI_PACKAGE_DIR is unset") != null,
        parsed.no_tools,
        active,
    });
    defer alloc.free(summary);
    try (@import("ohsnap"){}).snap(@src(),
        \\[]u8
        \\  "source=PI_PACKAGE_DIR; root=true; prompt_names_root=false; unset_note=false; no_tools=false; active=["read"]"
    ).expectEqual(summary);
}

fn inspectedText(info: std.json.ObjectMap, name: []const u8) []const u8 {
    const value = info.get(name) orelse return "absent";
    return switch (value) {
        .string => |text| text,
        .null => "null",
        else => "other",
    };
}

test "D2-pi-version: an installed Pi that is not the version pz was checked against is named in the run and in the report" {
    // pz shares the profile files and the session format with Pi, and was checked against one Pi
    // version (`identity.pi_version`, 1.4.0 in the rows below). A Pi upgrade on disk used to pass
    // unnoticed: the package.json was read for its name only, and not at all under
    // `PI_PACKAGE_DIR`.
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    var profile = try inspectionProfile(alloc, home);
    defer profile.deinit();
    const parsed = try Args.parse(&.{ "--pi-profile", home });
    var resolved: plugin_enable.Resolved = .{ .alloc = alloc };
    defer resolved.deinit();
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);
    const pi = "\"name\":\"@earendil-works/pi-coding-agent\"";
    const Case = struct { name: []const u8, appdata: bool = false, manifest: ?[]const u8 };
    for ([_]Case{
        .{ .name = "newer", .manifest = "{" ++ pi ++ ",\"version\":\"1.5.0\"}" },
        .{ .name = "same", .manifest = "{" ++ pi ++ ",\"version\":\"1.4.0\"}" },
        // Pi does not check its `PI_PACKAGE_DIR` override for a package.json: no version is known.
        .{ .name = "bare", .manifest = null },
        // Another package's version is not Pi's.
        .{ .name = "foreign", .manifest = "{\"name\":\"something-else\",\"version\":\"9.9.9\"}" },
        // The line goes to a terminal: text that is not made of version characters is not printed.
        .{ .name = "odd", .manifest = "{" ++ pi ++ ",\"version\":\"1.4.0 [beta]\"}" },
        .{ .name = "appdata-older", .appdata = true, .manifest = "{" ++ pi ++ ",\"version\":\"1.3.9\"}" },
        .{ .name = "appdata-same", .appdata = true, .manifest = "{" ++ pi ++ ",\"version\":\"1.4.0\"}" },
        // The check cannot be made, and that is said once: a package.json that names Pi and no
        // version, and one that is there and is not JSON.
        .{ .name = "unversioned", .manifest = "{" ++ pi ++ "}" },
        .{ .name = "broken", .manifest = "{not json" },
        .{ .name = "appdata-unversioned", .appdata = true, .manifest = "{" ++ pi ++ "}" },
        .{ .name = "appdata-broken", .appdata = true, .manifest = "{not json" },
    }) |case| {
        const rel = try std.fmt.allocPrint(alloc, "{s}{s}", .{ case.name, if (case.appdata) "/npm/node_modules/@earendil-works/pi-coding-agent" else "" });
        defer alloc.free(rel);
        try iog.makePath(tmp.dir, rel);
        if (case.manifest) |text| {
            const sub = try std.fmt.allocPrint(alloc, "{s}/package.json", .{rel});
            defer alloc.free(sub);
            try tmp.dir.writeFile(iog.get(), .{ .sub_path = sub, .data = text });
        }
        // `PI_PACKAGE_DIR` names the package itself; `APPDATA` names the folder npm installs under.
        const root = try std.fs.path.join(alloc, &.{ home, case.name });
        defer alloc.free(root);
        const env: config.Env = if (case.appdata) .{ .home = home, .appdata = root } else .{ .home = home, .pi_package_dir = root };
        const inspected = try inspectPiProfile(alloc, env, &parsed, &profile, &resolved);
        defer alloc.free(inspected);
        var json = try std.json.parseFromSlice(std.json.Value, alloc, inspected, .{});
        defer json.deinit();
        const info = (json.value.object.get("pi_prompt") orelse return error.TestUnexpectedResult).object;
        const values: pi_mode.EnvValues = if (case.appdata) .{ .appdata = root } else .{ .package_dir = root };
        var built = try pi_mode.buildPrompt(alloc, .{ .env = values.env() }, .{
            .cwd = home,
            .home = home,
            .profile = &profile,
            .trusted = false,
            .no_context_files = true,
            .no_skills = true,
            .active_tools = &.{},
        });
        defer built.deinit();
        var count: usize = 0;
        var line: []const u8 = "-";
        for (built.warnings) |warning| {
            if (std.mem.indexOf(u8, warning, "installed Pi") == null) continue;
            count += 1;
            line = warning;
        }
        // The report's note is the line the run prints, or null when the run prints none.
        const note = inspectedText(info, "pi_version_note");
        const row = try std.fmt.allocPrint(alloc, "{s}: report={s}/{s}; note={s}; run={d}; {s}\n", .{
            case.name,
            inspectedText(info, "pi_version"),
            inspectedText(info, "pi_version_checked"),
            if (std.mem.eql(u8, note, line)) "same" else if (count == 0) note else "differs",
            count,
            line,
        });
        defer alloc.free(row);
        try out.appendSlice(alloc, row);
    }
    try (@import("ohsnap"){}).snap(@src(),
        \\[]u8
        \\  "newer: report=1.5.0/1.4.0; note=same; run=1; Warning: installed Pi is 1.5.0, pz was checked against Pi 1.4.0: the profile files and the session format it shares with Pi may have changed
        \\same: report=1.4.0/1.4.0; note=null; run=0; -
        \\bare: report=null/1.4.0; note=null; run=0; -
        \\foreign: report=null/1.4.0; note=null; run=0; -
        \\odd: report=1.4.0 [beta]/1.4.0; note=same; run=1; Warning: installed Pi has a version that is not printable, pz was checked against Pi 1.4.0: the profile files and the session format it shares with Pi may have changed
        \\appdata-older: report=1.3.9/1.4.0; note=same; run=1; Warning: installed Pi is 1.3.9, pz was checked against Pi 1.4.0: the profile files and the session format it shares with Pi may have changed
        \\appdata-same: report=1.4.0/1.4.0; note=null; run=0; -
        \\unversioned: report=null/1.4.0; note=same; run=1; Warning: installed Pi has a package.json without a version, pz was checked against Pi 1.4.0: the profile files and the session format it shares with Pi may have changed
        \\broken: report=null/1.4.0; note=same; run=1; Warning: installed Pi has a package.json that cannot be read, pz was checked against Pi 1.4.0: the profile files and the session format it shares with Pi may have changed
        \\appdata-unversioned: report=null/1.4.0; note=same; run=1; Warning: installed Pi has a package.json without a version, pz was checked against Pi 1.4.0: the profile files and the session format it shares with Pi may have changed
        \\appdata-broken: report=null/1.4.0; note=same; run=1; Warning: installed Pi has a package.json that cannot be read, pz was checked against Pi 1.4.0: the profile files and the session format it shares with Pi may have changed
        \\"
    ).expectEqual(out.items);
}

test "c05b-r2 home Windows personal skills use HOME not USERPROFILE" {
    // Pi core/package-manager.js:78-79,1976,2017 uses process.env.HOME || homedir().
    try checkPiHomeCallSite(.skills);
}

test "c05b-r2 home Windows PI_PACKAGE_DIR tilde uses USERPROFILE not HOME" {
    // Pi config.js:311-315 -> utils/paths.js:69-74 uses homedir().
    try checkPiHomeCallSite(.package);
}

test "c05b-r2 home Windows tool tilde uses USERPROFILE not HOME" {
    // Pi core/tools/path-utils.js:42-43 -> utils/paths.js:69-74 uses homedir().
    try checkPiHomeCallSite(.tool);
}

fn checkPiHomeCallSite(comptime site: enum { skills, package, tool }) !void {
    if (@import("builtin").os.tag != .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    for ([_][]const u8{ "home/.agents/skills", "userprofile/.agents/skills", "selected", "workspace" }) |dir| try tmp.dir.createDirPath(iog.get(), dir);
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "selected/settings.json", .data = "{}" });
    const home = try iog.realpathAlloc(a, tmp.dir, "home");
    defer a.free(home);
    const userprofile = try iog.realpathAlloc(a, tmp.dir, "userprofile");
    defer a.free(userprofile);
    const selected = try iog.realpathAlloc(a, tmp.dir, "selected");
    defer a.free(selected);
    const cwd = try iog.realpathAlloc(a, tmp.dir, "workspace");
    defer a.free(cwd);
    var command = try parse(a, tmp.dir, &.{ "--pi-profile", selected, "--print", "--no-config", "--no-extensions", "hi" }, .{ .home = home, .userprofile = userprofile, .pi_package_dir = "~/package" });
    defer command.deinit(a);
    try std.testing.expect(command == .run);
    const run = &command.run;
    const values: pi_mode.EnvValues = .{ .package_dir = run.pi_package_dir, .home = run.raw_home };
    switch (site) {
        .skills => {
            var arena = std.heap.ArenaAllocator.init(a);
            defer arena.deinit();
            const sources = try pi_mode.skillSources(arena.allocator(), .{ .env = values.env() }, .{
                .cwd = cwd, .home = run.home, .profile = &run.profile.?, .trusted = false,
                .no_context_files = true, .no_skills = false, .active_tools = &.{},
            });
            const own = try std.fs.path.join(a, &.{ home, ".agents", "skills" });
            defer a.free(own);
            try std.testing.expectEqual(@as(usize, 1), sources.len);
            try std.testing.expect(std.ascii.eqlIgnoreCase(own, sources[0].path));
        },
        .package => {
            var docs = (try pi_context.findPiDocs(a, .{ .fs = pi_context.SysFs.fs() }, values.env(), run.home, cwd)) orelse return error.TestUnexpectedResult;
            defer docs.deinit();
            const package = try std.fs.path.join(a, &.{ userprofile, "package" });
            defer a.free(package);
            try std.testing.expect(std.ascii.eqlIgnoreCase(package, docs.root));
        },
        .tool => {
            const result = try @import("../core/tools/write.zig").Handler.init(.{ .alloc = a }).run(.{
                .id = "c05b-r2-home", .kind = .write, .src = .model, .at_ms = 0,
                .context = .{ .cwd = cwd, .session_id = "fixture", .pi = .{ .home = run.home } },
                .args = .{ .write = .{ .path = "~/chosen.txt", .content = "profile-home" } },
            }, @import("../core/testutil/noop_sink.zig").sink());
            defer @import("../core/tools/shared.zig").deinitResult(a, result);
            try std.testing.expect(result.final == .ok);
            const bytes = try tmp.dir.readFileAlloc(iog.get(), "userprofile/chosen.txt", a, .limited(32));
            defer a.free(bytes);
            try std.testing.expectEqualStrings("profile-home", bytes);
            try std.testing.expectError(error.FileNotFound, tmp.dir.openFile(iog.get(), "home/chosen.txt", .{}));
        },
    }
}

test "CA1F --tools wins over --no-tools through profile inspection and run preparation" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try iog.makePath(tmp.dir, "selected");
    try iog.writeFile(tmp.dir, "selected/settings.json", "{}");
    const home = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    const path = try std.fs.path.join(alloc, &.{ home, "selected" });
    defer alloc.free(path);
    var inspected = try parse(alloc, tmp.dir, &.{ "-nt", "-t", "read", "--pi-profile", path, "--inspect-pi-profile" }, .{ .home = home });
    defer inspected.deinit(alloc);
    var json = try std.json.parseFromSlice(std.json.Value, alloc, inspected.inspect_profile, .{});
    defer json.deinit();
    const active = try std.json.Stringify.valueAlloc(alloc, json.value.object.get("pi_prompt").?.object.get("active_tools").?, .{});
    defer alloc.free(active);
    var cmd = try parse(alloc, tmp.dir, &.{ "-t", "read", "-nt", "--pi-profile", path, "--no-extensions", "--print", "hi" }, .{ .home = home });
    defer cmd.deinit(alloc);
    const summary = try std.fmt.allocPrint(alloc, "tools={s}; no_tools={}; active={s}", .{ cmd.run.tools_raw.?, cmd.run.no_tools, active });
    defer alloc.free(summary);
    // Source-derived, oracle pending: pi-coding-agent/dist/core/sdk.js:141-144; explicit tools take precedence.
    try (@import("ohsnap"){}).snap(@src(),
        \\[]u8
        \\  "tools=read; no_tools=false; active=["read"]"
    ).expectEqual(summary);
}

test "CA1F inspect and run give the same sourced error for an invalid file URL PI_PACKAGE_DIR" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try iog.makePath(tmp.dir, "selected");
    try iog.writeFile(tmp.dir, "selected/settings.json", "{}");
    const home = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    const path = try std.fs.path.join(alloc, &.{ home, "selected" });
    defer alloc.free(path);
    const env: config.Env = .{ .home = home, .pi_package_dir = "file:///bad%FF" };
    const inspect_error: ?anyerror = if (parse(alloc, tmp.dir, &.{ "--pi-profile", path, "--inspect-pi-profile" }, env)) |value| blk: {
        var accepted = value;
        accepted.deinit(alloc);
        break :blk null;
    } else |err| err;
    var cmd = try parse(alloc, tmp.dir, &.{ "--pi-profile", path, "--no-extensions", "--print", "hi" }, env);
    defer cmd.deinit(alloc);
    const cwd = try iog.cwdAlloc(alloc);
    defer alloc.free(cwd);
    const values: pi_mode.EnvValues = .{ .package_dir = cmd.run.pi_package_dir };
    const run_error: ?anyerror = if (pi_mode.buildPrompt(alloc, .{ .env = values.env() }, .{
        .cwd = cwd,
        .home = home,
        .profile = &cmd.run.profile.?,
        .trusted = false,
        .no_context_files = true,
        .no_skills = true,
        .active_tools = &.{},
    })) |value| blk: {
        var accepted = value;
        accepted.deinit();
        break :blk null;
    } else |err| err;
    const summary = try std.fmt.allocPrint(alloc, "inspect={s}; run={s}", .{ if (inspect_error) |err| @errorName(err) else "accepted", if (run_error) |err| @errorName(err) else "accepted" });
    defer alloc.free(summary);
    try (@import("ohsnap"){}).snap(@src(),
        \\[]u8
        \\  "inspect=PiPackageDirInvalid; run=PiPackageDirInvalid"
    ).expectEqual(summary);
}

test "CA1F the inspection resolves a relative PI_PACKAGE_DIR from the cwd and the prompt does not name it" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try iog.makePath(tmp.dir, "selected");
    try iog.writeFile(tmp.dir, "selected/settings.json", "{}");
    const home = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    const path = try std.fs.path.join(alloc, &.{ home, "selected" });
    defer alloc.free(path);
    const env: config.Env = .{ .home = home, .pi_package_dir = "vendor/pi" };
    var inspected = try parse(alloc, tmp.dir, &.{ "--pi-profile", path, "--inspect-pi-profile" }, env);
    defer inspected.deinit(alloc);
    var json = try std.json.parseFromSlice(std.json.Value, alloc, inspected.inspect_profile, .{});
    defer json.deinit();
    const docs = json.value.object.get("pi_prompt").?.object;
    var cmd = try parse(alloc, tmp.dir, &.{ "--pi-profile", path, "--no-extensions", "--print", "hi" }, env);
    defer cmd.deinit(alloc);
    const cwd = try iog.cwdAlloc(alloc);
    defer alloc.free(cwd);
    const values: pi_mode.EnvValues = .{ .package_dir = cmd.run.pi_package_dir };
    var built = try pi_mode.buildPrompt(alloc, .{ .env = values.env() }, .{
        .cwd = cwd,
        .home = home,
        .profile = &cmd.run.profile.?,
        .trusted = false,
        .no_context_files = true,
        .no_skills = true,
        .active_tools = &.{},
    });
    defer built.deinit();
    const root = try std.fs.path.join(alloc, &.{ cwd, "vendor", "pi" });
    defer alloc.free(root);
    const summary = try std.fmt.allocPrint(alloc, "source={s}; root={}; prompt_names_root={}; unset_note={}", .{
        docs.get("docs_source").?.string,
        std.mem.eql(u8, root, docs.get("docs_root").?.string),
        std.mem.indexOf(u8, built.text, root) != null,
        std.mem.indexOf(u8, inspected.inspect_profile, "PI_PACKAGE_DIR is unset") != null,
    });
    defer alloc.free(summary);
    // Source-derived, oracle pending: pi-coding-agent/dist/config.js:311-315,358-366 resolves relative docs paths.
    try (@import("ohsnap"){}).snap(@src(),
        \\[]u8
        \\  "source=PI_PACKAGE_DIR; root=true; prompt_names_root=false; unset_note=false"
    ).expectEqual(summary);
}

test "CA1W inspection reports the active Pi tools and the documentation root" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try iog.makePath(tmp.dir, "selected");
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "selected/settings.json", .data = "{}" });
    const home = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    const path = try std.fs.path.join(alloc, &.{ home, "selected" });
    defer alloc.free(path);

    const package_dir = if (@import("builtin").os.tag == .windows) "D:/pkg/pi" else "/pkg/pi";
    const expected_root = if (@import("builtin").os.tag == .windows) "D:\\pkg\\pi" else "/pkg/pi";
    var found = try parse(alloc, tmp.dir, &.{ "--pi-profile", path, "--inspect-pi-profile", "--tools", "read,grep,nope" }, .{ .home = home, .pi_package_dir = package_dir });
    defer found.deinit(alloc);
    const text = switch (found) {
        .inspect_profile => |value| value,
        else => return error.TestUnexpectedResult,
    };
    try std.testing.expect(std.mem.indexOf(u8, text, "\"pi_prompt\": {") != null);
    var decoded = try std.json.parseFromSlice(std.json.Value, alloc, text, .{});
    defer decoded.deinit();
    try std.testing.expectEqualStrings(expected_root, decoded.value.object.get("pi_prompt").?.object.get("docs_root").?.string);
    try std.testing.expect(std.mem.indexOf(u8, text, "\"docs_source\": \"PI_PACKAGE_DIR\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "\"unavailable_tool\": null") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "\"ignored_tools\": [\n      \"nope\"\n    ]") != null);

    var missing = try parse(alloc, tmp.dir, &.{ "--pi-profile", path, "--inspect-pi-profile" }, .{ .home = home });
    defer missing.deinit(alloc);
    const bare = switch (missing) {
        .inspect_profile => |value| value,
        else => return error.TestUnexpectedResult,
    };
    try std.testing.expect(std.mem.indexOf(u8, bare, "\"docs_root\": null") != null);
    try std.testing.expect(std.mem.indexOf(u8, bare, "no installed Pi package") != null);
    try std.testing.expect(std.mem.indexOf(u8, bare, "\"unavailable_tool\": null") != null);
    try std.testing.expect(std.mem.indexOf(u8, bare, "\"active_tools\": [\n      \"read\",\n      \"bash\",\n      \"edit\",\n      \"write\"\n    ]") != null);
}

fn testHexDigest(bytes: []const u8) [64]u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    return std.fmt.bytesToHex(digest, .lower);
}

fn testRowBefore(_: void, a: []u8, b: []u8) bool {
    return std.mem.order(u8, a, b) == .lt;
}

/// One line per entry of the inspection's `drift` array, sorted: the file, what was hashed, whether
/// the reported digest is the one of the bytes the test wrote (`known` holds file name and digest
/// pairs) or why there is none, and the native tools that go with the file.
fn testDriftRows(alloc: std.mem.Allocator, inspected: []const u8, known: []const [2][]const u8) ![]u8 {
    var decoded = try std.json.parseFromSlice(std.json.Value, alloc, inspected, .{});
    defer decoded.deinit();
    const items: []const std.json.Value = if (decoded.value.object.get("drift")) |value| value.array.items else &.{};
    var rows: std.ArrayList([]u8) = .empty;
    defer {
        for (rows.items) |row| alloc.free(row);
        rows.deinit(alloc);
    }
    for (items) |item| {
        const entry = item.object;
        const path = entry.get("path").?.string;
        const cut = if (std.mem.lastIndexOfAny(u8, path, "/\\")) |at| at + 1 else 0;
        const name = path[cut..];
        const expected = entry.get("expected").?.string;
        var hex = expected.len == 64;
        for (expected) |byte| {
            if (!std.ascii.isDigit(byte) and !(byte >= 'a' and byte <= 'f')) hex = false;
        }
        // `unread` says why a file gave no digest; an entry with a digest has none.
        const unread = inspectedText(entry, "unread");
        var actual: []const u8 = "unknown";
        switch (entry.get("actual").?) {
            .null => actual = if (std.mem.eql(u8, unread, "not_found"))
                "null (not_found)"
            else if (std.mem.eql(u8, unread, "absent"))
                "null (no reason field)"
            else
                "null (another reason)",
            .string => |digest| for (known) |pair| {
                if (!std.mem.eql(u8, pair[0], name) or !std.mem.eql(u8, pair[1], digest)) continue;
                actual = if (std.mem.eql(u8, unread, "null"))
                    "ok"
                else if (std.mem.eql(u8, unread, "absent"))
                    "ok (no reason field)"
                else
                    "ok, with a reason it should not have";
            },
            else => {},
        }
        var tools: std.ArrayList(u8) = .empty;
        defer tools.deinit(alloc);
        if (entry.get("tools")) |listed| {
            for (listed.array.items) |tool| {
                if (tools.items.len != 0) try tools.append(alloc, '+');
                try tools.appendSlice(alloc, tool.string);
            }
            if (tools.items.len == 0) try tools.append(alloc, '-');
        } else try tools.appendSlice(alloc, "(no such field)");
        const row = try std.fmt.allocPrint(alloc, "{s}: {s}; of={s}; expected={s}; actual={s}; tools={s}\n", .{
            name,
            entry.get("mirrors").?.string,
            entry.get("digest_of").?.string,
            if (hex) "hex64" else "other",
            actual,
            tools.items,
        });
        errdefer alloc.free(row);
        try rows.append(alloc, row);
    }
    std.mem.sort([]u8, rows.items, {}, testRowBefore);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    for (rows.items) |row| try out.appendSlice(alloc, row);
    if (rows.items.len == 0) try out.appendSlice(alloc, "(no drift)\n");
    return out.toOwnedSlice(alloc);
}

fn testInspect(alloc: std.mem.Allocator, dir: std.Io.Dir, argv: []const []const u8, home: []const u8) ![]u8 {
    var found = try parse(alloc, dir, argv, .{ .home = home });
    defer found.deinit(alloc);
    return switch (found) {
        .inspect_profile => |value| alloc.dupe(u8, value),
        else => error.TestUnexpectedResult,
    };
}

test "D1-pin-drift: the inspection lists every mirrored Pi file whose bytes are not the ones pz records" {
    // pz mirrors Pi-side files it cannot run: two pinned extensions and the owner's Hub
    // extension. A file that changed used to be dropped, or trusted, without a word.
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try iog.makePath(tmp.dir, "selected/extensions");
    try iog.makePath(tmp.dir, "port/integrations/pi");
    try iog.makePath(tmp.dir, "port/src/hub/src/protocol");
    const home = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    const forward = try alloc.dupe(u8, home);
    defer alloc.free(forward);
    for (forward) |*byte| {
        if (byte.* == '\\') byte.* = '/';
    }
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "selected/settings.json", .data = "{}" });
    // A pinned extension with other bytes. Its tools stay published.
    const todo = "// a todo.ts pz was not written against\n";
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "selected/extensions/todo.ts", .data = todo });
    // Pi's setup writes the owner's Hub extension as a stub that re-exports the real file:
    // the file the stub names is the one that is hashed, with the files it imports.
    const stub = try std.fmt.allocPrint(alloc, "// Hub integration; managed by scripts/setup_pi.py.\nexport {{ default }} from \"{s}/port/integrations/pi/provider-hub.ts\";\n", .{forward});
    defer alloc.free(stub);
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "selected/extensions/provider-hub.ts", .data = stub });
    // Two of the seven sources exist; the entry has CRLF line endings, and its digest is of its
    // text with LF ones, so that a checkout's line-ending setting is not a change.
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "port/integrations/pi/provider-hub.ts", .data = "// entry\r\nexport default 1;\r\n" });
    const catalog = "// catalog\n";
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "port/integrations/pi/catalog.ts", .data = catalog });
    // The schema file pz embeds, with CRLF line endings: the same text, so it is not listed.
    const embedded = @embedFile("../core/tools/hub_workflow_schemas.json");
    var schema: std.ArrayList(u8) = .empty;
    defer schema.deinit(alloc);
    for (embedded) |byte| {
        if (byte == '\r') continue;
        if (byte == '\n') try schema.append(alloc, '\r');
        try schema.append(alloc, byte);
    }
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "port/src/hub/src/protocol/workflow_schemas.json", .data = schema.items });

    const todo_digest = testHexDigest(todo);
    const entry_digest = testHexDigest("// entry\nexport default 1;\n");
    const catalog_digest = testHexDigest(catalog);
    const changed_schema = "{}\n";
    const schema_digest = testHexDigest(changed_schema);
    const known = [_][2][]const u8{
        .{ "todo.ts", &todo_digest },
        .{ "provider-hub.ts", &entry_digest },
        .{ "catalog.ts", &catalog_digest },
        .{ "workflow_schemas.json", &schema_digest },
    };
    const profile = try std.fs.path.join(alloc, &.{ home, "selected" });
    defer alloc.free(profile);

    const first = try testInspect(alloc, tmp.dir, &.{ "--pi-profile", profile, "--inspect-pi-profile" }, home);
    defer alloc.free(first);
    const rows = try testDriftRows(alloc, first, &known);
    defer alloc.free(rows);

    // A schema file with other text is listed too: the comparison above was not vacuous.
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "port/src/hub/src/protocol/workflow_schemas.json", .data = changed_schema });
    const second = try testInspect(alloc, tmp.dir, &.{ "--pi-profile", profile, "--inspect-pi-profile" }, home);
    defer alloc.free(second);
    const changed_rows = try testDriftRows(alloc, second, &known);
    defer alloc.free(changed_rows);
    var schema_row: []const u8 = "(no schema row)";
    var lines = std.mem.splitScalar(u8, changed_rows, '\n');
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, line, "workflow_schemas.json")) schema_row = line;
    }

    // `--no-extensions` loads no extension: nothing is mirrored, nothing is listed.
    const third = try testInspect(alloc, tmp.dir, &.{ "--pi-profile", profile, "--inspect-pi-profile", "--no-extensions" }, home);
    defer alloc.free(third);
    const off_rows = try testDriftRows(alloc, third, &known);
    defer alloc.free(off_rows);

    const summary = try std.fmt.allocPrint(alloc, "{s}changed schema: {s}\nno extensions: {s}", .{ rows, schema_row, off_rows });
    defer alloc.free(summary);
    try (@import("ohsnap"){}).snap(@src(),
        \\[]u8
        \\  "activity.ts: Hub extension for Pi; of=text; expected=hex64; actual=null (not_found); tools=-
        \\catalog.ts: Hub extension for Pi; of=text; expected=hex64; actual=ok; tools=-
        \\client.ts: Hub extension for Pi; of=text; expected=hex64; actual=null (not_found); tools=-
        \\credentials.ts: Hub extension for Pi; of=text; expected=hex64; actual=null (not_found); tools=-
        \\model-limits.ts: Hub extension for Pi; of=text; expected=hex64; actual=null (not_found); tools=-
        \\provider-hub.ts: Hub extension for Pi; of=text; expected=hex64; actual=ok; tools=-
        \\todo.ts: pinned Pi extension; of=bytes; expected=hex64; actual=ok; tools=todo_write+todo_read
        \\workflow-tools.ts: Hub extension for Pi; of=text; expected=hex64; actual=null (not_found); tools=-
        \\changed schema: workflow_schemas.json: Hub extension for Pi; of=text; expected=hex64; actual=ok; tools=-
        \\no extensions: (no drift)
        \\"
    ).expectEqual(summary);
}

test "Q8-warn-keep: a pinned extension whose bytes changed keeps its native tools, and the inspection says which file it was" {
    // pz owns its native tools. The digest of `todo.ts` and of `web.ts` says which bytes pz was last
    // reviewed against: a file with other bytes used to switch its tools off without a word.
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try iog.makePath(tmp.dir, "selected/extensions");
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "selected/settings.json", .data = "{}" });
    const todo = "// a todo.ts pz was not reviewed against\n";
    const web = "// a web.ts pz was not reviewed against\n";
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "selected/extensions/todo.ts", .data = todo });
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "selected/extensions/web.ts", .data = web });
    const home = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    const profile = try std.fs.path.join(alloc, &.{ home, "selected" });
    defer alloc.free(profile);

    const inspected = try testInspect(alloc, tmp.dir, &.{ "--pi-profile", profile, "--inspect-pi-profile" }, home);
    defer alloc.free(inspected);
    var decoded = try std.json.parseFromSlice(std.json.Value, alloc, inspected, .{});
    defer decoded.deinit();
    const doc = decoded.value.object;

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);
    var pending: usize = 0;
    if (doc.get("diagnostics")) |diagnostics| {
        for (diagnostics.array.items) |item| {
            if (std.mem.eql(u8, inspectedText(item.object, "reason"), "pending_extension")) pending += 1;
        }
    }
    const head = try std.fmt.allocPrint(alloc, "extensions: {s}; pending={d}; native tools:", .{ inspectedText(doc, "extension_behavior"), pending });
    defer alloc.free(head);
    try out.appendSlice(alloc, head);
    const native = doc.get("native_plugin_tools") orelse return error.TestUnexpectedResult;
    for (native.array.items) |tool| {
        try out.append(alloc, ' ');
        try out.appendSlice(alloc, tool.string);
    }
    // What a request of this profile declares.
    try out.appendSlice(alloc, "\nsurface:");
    const info = doc.get("pi_prompt") orelse return error.TestUnexpectedResult;
    const surface = info.object.get("tool_surface") orelse return error.TestUnexpectedResult;
    const listed = surface.object.get("tools") orelse return error.TestUnexpectedResult;
    for ([_][]const u8{ "todo_write", "todo_read", "web_fetch" }) |name| {
        var state: []const u8 = "absent";
        for (listed.array.items) |tool| {
            if (std.mem.eql(u8, inspectedText(tool.object, "name"), name)) state = inspectedText(tool.object, "state");
        }
        const cell = try std.fmt.allocPrint(alloc, " {s}={s}", .{ name, state });
        defer alloc.free(cell);
        try out.appendSlice(alloc, cell);
    }
    try out.append(alloc, '\n');
    const todo_digest = testHexDigest(todo);
    const web_digest = testHexDigest(web);
    const known = [_][2][]const u8{ .{ "todo.ts", &todo_digest }, .{ "web.ts", &web_digest } };
    const rows = try testDriftRows(alloc, inspected, &known);
    defer alloc.free(rows);
    try out.appendSlice(alloc, rows);

    try (@import("ohsnap"){}).snap(@src(),
        \\[]u8
        \\  "extensions: native; pending=0; native tools: web_fetch todo_write todo_read
        \\surface: todo_write=declared todo_read=declared web_fetch=declared
        \\todo.ts: pinned Pi extension; of=bytes; expected=hex64; actual=ok; tools=todo_write+todo_read
        \\web.ts: pinned Pi extension; of=bytes; expected=hex64; actual=ok; tools=web_fetch
        \\"
    ).expectEqual(out.items);
}

test "C06 a print or json run persists its session by default only in Pi-profile mode" {
    // `profile` is only compared with null by the predicate; it is never read here.
    const modes = [_]Args.Mode{ .print, .json };
    for (modes) |mode| {
        var native: Run = .{ .mode = mode, .prompt = "p", .cfg = .{ .mode = mode, .model = "", .provider = "", .session_dir = "" } };
        try std.testing.expect(native.headlessUnpersisted());
        var pi: Run = .{ .mode = mode, .prompt = "p", .cfg = .{ .mode = mode, .model = "", .provider = "", .session_dir = "" }, .profile = @as(pi_profile.Profile, undefined) };
        try std.testing.expect(!pi.headlessUnpersisted());
        native.session = .cont;
        try std.testing.expect(!native.headlessUnpersisted());
    }
}

/// Pi's warning text (main.js, `chalk.yellow` is a no-op on a pipe).
pub fn missingSessionIdWarning(buf: []u8, id: []const u8) ![]const u8 {
    return std.fmt.bufPrint(buf, "Warning: No project session found with id '{s}'; creating a new session with that id.\n", .{id});
}

/// The refusal pi prints when a fork names a session id that is in use.
pub fn sessionAlreadyExistsMessage(buf: []u8, id: []const u8) ![]const u8 {
    return std.fmt.bufPrint(buf, "Session already exists with id '{s}'\n", .{id});
}

test "C06 a missing --session-id is announced like Pi, only in Pi mode and when no other flag chose the session" {
    var buf: [256]u8 = undefined;
    try std.testing.expectEqualStrings(
        "Warning: No project session found with id 'abc'; creating a new session with that id.\n",
        try missingSessionIdWarning(&buf, "abc"),
    );
    var native: Run = .{ .mode = .print, .prompt = "p", .cfg = .{ .mode = .print, .model = "", .provider = "", .session_dir = "" }, .session_id = "abc" };
    try std.testing.expect(!native.warnsMissingSessionId());
    var pi: Run = .{ .mode = .print, .prompt = "p", .cfg = .{ .mode = .print, .model = "", .provider = "", .session_dir = "" }, .profile = @as(pi_profile.Profile, undefined), .session_id = "abc" };
    try std.testing.expect(pi.warnsMissingSessionId());
    pi.no_session = true;
    try std.testing.expect(!pi.warnsMissingSessionId());
    pi.no_session = false;
    pi.session = .cont;
    try std.testing.expect(!pi.warnsMissingSessionId());
    pi.session = .auto;
    pi.session_id = null;
    try std.testing.expect(!pi.warnsMissingSessionId());
}

/// Write `<home>/.pi/agent/settings.json` naming `model` as the profile's
/// default, and return the absolute home path (owned by the caller).
///
/// This is Pi's own agent directory: the one a plain `pz` starts in Pi mode
/// with (D-12).
fn defaultPiProfileHome(alloc: std.mem.Allocator, tmp: *std.testing.TmpDir, model: []const u8) ![]u8 {
    try iog.makePath(tmp.dir, "home/.pi/agent");
    const settings = try std.fmt.allocPrint(alloc, "{{\"defaultProvider\":\"hub\",\"defaultModel\":\"{s}\"}}", .{model});
    defer alloc.free(settings);
    try iog.writeFile(tmp.dir, "home/.pi/agent/settings.json", settings);
    return iog.realpathAlloc(alloc, tmp.dir, "home");
}

/// The `profile_dir` of a prepared Pi-profile run.
fn profileDirOf(cmd: *Command) ?[]const u8 {
    return switch (cmd.*) {
        .run => |*run| if (run.profile) |*profile| profile.profile_dir else null,
        else => null,
    };
}

test "D12 default pi profile: a plain pz run starts in Pi mode with <home>/.pi/agent" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try defaultPiProfileHome(alloc, &tmp, "from-agent-dir");
    defer alloc.free(home);

    var cmd = try parse(alloc, tmp.dir, &.{ "--print", "hi" }, .{ .home = home });
    defer cmd.deinit(alloc);

    const expected = try std.fs.path.join(alloc, &.{ home, ".pi", "agent" });
    defer alloc.free(expected);
    try std.testing.expectEqualStrings(expected, profileDirOf(&cmd) orelse return error.TestUnexpectedResult);
    // The run is a Pi-profile run all the way through: the profile's default
    // model is the model of the run.
    try std.testing.expectEqualStrings("hub", cmd.run.cfg.provider);
    try std.testing.expectEqualStrings("from-agent-dir", cmd.run.cfg.model);
}

test "D12 default pi profile: PI_CODING_AGENT_DIR names the directory instead of the home" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // The home has an agent dir of its own: the variable has to win over it.
    const home = try defaultPiProfileHome(alloc, &tmp, "from-home-agent-dir");
    defer alloc.free(home);
    const named = try defaultPiProfileHome(alloc, &tmp, "from-named-agent-dir");
    defer alloc.free(named);
    const agent = try std.fs.path.join(alloc, &.{ named, ".pi", "agent" });
    defer alloc.free(agent);

    var cmd = try parse(alloc, tmp.dir, &.{ "--print", "hi" }, .{ .home = home, .pi_coding_agent_dir = agent });
    defer cmd.deinit(alloc);

    try std.testing.expectEqualStrings(agent, profileDirOf(&cmd) orelse return error.TestUnexpectedResult);
    try std.testing.expectEqualStrings("from-named-agent-dir", cmd.run.cfg.model);
}

test "D12 default pi profile: an explicit --pi-profile wins over Pi's agent dir" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try defaultPiProfileHome(alloc, &tmp, "from-agent-dir");
    defer alloc.free(home);
    const chosen = try defaultPiProfileHome(alloc, &tmp, "chosen");
    defer alloc.free(chosen);
    const selected = try std.fs.path.join(alloc, &.{ chosen, ".pi", "agent" });
    defer alloc.free(selected);

    var cmd = try parse(alloc, tmp.dir, &.{ "--pi-profile", selected, "--print", "hi" }, .{ .home = home });
    defer cmd.deinit(alloc);

    try std.testing.expectEqualStrings(selected, profileDirOf(&cmd) orelse return error.TestUnexpectedResult);
    try std.testing.expectEqualStrings("chosen", cmd.run.cfg.model);
    // The explicit profile wins even beside `--native`: it is the run the user
    // asked for by name.
    var both = try parse(alloc, tmp.dir, &.{ "--native", "--pi-profile", selected, "--print", "hi" }, .{ .home = home });
    defer both.deinit(alloc);
    try std.testing.expectEqualStrings(selected, profileDirOf(&both) orelse return error.TestUnexpectedResult);
}

test "D12 default pi profile: --native and PZ_NATIVE=1 keep pz's native mode" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try defaultPiProfileHome(alloc, &tmp, "from-agent-dir");
    defer alloc.free(home);

    var flag = try parse(alloc, tmp.dir, &.{ "--native", "--print", "hi" }, .{ .home = home });
    defer flag.deinit(alloc);
    try std.testing.expect(flag == .run);
    try std.testing.expect(flag.run.profile == null);
    try std.testing.expectEqualStrings("default", flag.run.cfg.model);

    var env = try parse(alloc, tmp.dir, &.{ "--print", "hi" }, .{ .home = home, .pz_native = "1" });
    defer env.deinit(alloc);
    try std.testing.expect(env.run.profile == null);

    // `PZ_NATIVE` follows the `PZ_OFFLINE` spelling: a typo is refused rather
    // than quietly starting the other mode.
    if (parse(alloc, tmp.dir, &.{ "--print", "hi" }, .{ .home = home, .pz_native = "maybe" })) |command| {
        var leaked = command;
        leaked.deinit(alloc);
        return error.TestUnexpectedResult;
    } else |err| try std.testing.expectEqual(error.InvalidNativeEnv, err);
}

test "D12 default pi profile: no agent dir keeps pz's native mode and says nothing" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try iog.makePath(tmp.dir, "home");
    const home = try iog.realpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);

    var cmd = try parse(alloc, tmp.dir, &.{ "--print", "hi" }, .{ .home = home });
    defer cmd.deinit(alloc);
    try std.testing.expect(cmd == .run);
    try std.testing.expect(cmd.run.profile == null);
    // A file at the agent path is not an agent directory either: pz keeps its
    // native mode instead of trying to read a profile out of a file.
    try iog.makePath(tmp.dir, "home2/.pi");
    try iog.writeFile(tmp.dir, "home2/.pi/agent", "{}");
    const other = try iog.realpathAlloc(alloc, tmp.dir, "home2");
    defer alloc.free(other);
    var file_at_path = try parse(alloc, tmp.dir, &.{ "--print", "hi" }, .{ .home = other });
    defer file_at_path.deinit(alloc);
    try std.testing.expect(file_at_path.run.profile == null);
}

test "D12 default pi profile: a defaulted profile leaves pz's own commands working" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try defaultPiProfileHome(alloc, &tmp, "from-agent-dir");
    defer alloc.free(home);

    // `install`, `auth`, `update` and friends own their argv and exit the
    // process, so the guard itself is what is checked: an explicit
    // `--pi-profile` refuses them, D-12's default does not.
    for ([_][]const u8{ "auth", "install", "remove", "list", "config", "update", "session", "--upgrade" }) |action| {
        const typed = try Args.parse(&.{ "--pi-profile", home, action });
        try std.testing.expectError(error.UnsupportedProfileCommand, validateSelectedProfileCommand(&typed));

        const defaulted = try Args.parseWithDetailDefaults(&.{action}, null, .{ .pi_profile = home });
        try std.testing.expect(defaulted.pi_profile != null);
        try std.testing.expect(!defaulted.pi_profile_explicit);
        try validateSelectedProfileCommand(&defaulted);
    }
    // `mcp` is a Pi-profile command: it follows the selection either way, so
    // it is never refused.
    for ([_][]const u8{ "mcp", "--list-models", "--inspect-pi-profile" }) |action| {
        const defaulted = try Args.parseWithDetailDefaults(&.{action}, null, .{ .pi_profile = home });
        try validateSelectedProfileCommand(&defaulted);
    }
}

test "D12 default pi profile: --help names --native and Pi's agent dir" {
    try std.testing.expect(std.mem.indexOf(u8, help_text, "--native") != null);
    try std.testing.expect(std.mem.indexOf(u8, help_text, "plain pz uses Pi's agent dir") != null);
    try std.testing.expect(std.mem.indexOf(u8, help_text, "PI_CODING_AGENT_DIR") != null);
}

/// Write `<profile>/settings.json` with `settings` and return the absolute
/// profile directory (owned by the caller).
fn ir5_profile(alloc: std.mem.Allocator, tmp: *std.testing.TmpDir, settings: []const u8) ![]u8 {
    try iog.makePath(tmp.dir, "profile");
    try iog.writeFile(tmp.dir, "profile/settings.json", settings);
    return iog.realpathAlloc(alloc, tmp.dir, "profile");
}

test "Pi queue modes: startup applies profile, global and project keys independently" {
    const alloc = std.testing.allocator;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);
    const both = "{\"steeringMode\":\"all\",\"followUpMode\":\"all\"}";
    const cases = [_]struct {
        name: []const u8,
        profile: []const u8 = "{}",
        global: ?[]const u8 = null,
        project: ?[]const u8 = null,
        native: bool = false,
    }{
        .{ .name = "defaults" },
        .{ .name = "profile", .profile = both },
        .{ .name = "global", .profile = both, .global = "{\"steeringMode\":\"one-at-a-time\"}" },
        .{ .name = "project", .profile = both, .global = "{\"steeringMode\":\"one-at-a-time\"}", .project = "{\"steeringMode\":\"all\",\"followUpMode\":\"one-at-a-time\"}" },
        .{ .name = "invalid", .profile = both, .global = "{\"followUpMode\":null}", .project = "{\"steeringMode\":\"ALL\"}" },
        .{ .name = "malformed profile", .profile = "{\"steeringMode\":true,\"followUpMode\":\"all\"}" },
        .{ .name = "native", .native = true, .project = both },
    };
    for (cases) |case| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try iog.makePath(tmp.dir, "home/.pz");
        const home = try iog.realpathAlloc(alloc, tmp.dir, "home");
        defer alloc.free(home);
        const profile = try ir5_profile(alloc, &tmp, case.profile);
        defer alloc.free(profile);
        if (case.global) |data| try iog.writeFile(tmp.dir, "home/.pz/settings.json", data);
        if (case.project) |data| try writeProjectSettings(tmp.dir, data);
        const argv: []const []const u8 = if (case.native) &.{ "--native", "--print", "hi" } else &.{ "--pi-profile", profile, "--print", "hi" };
        var command = try parse(alloc, tmp.dir, argv, .{ .home = home });
        defer command.deinit(alloc);
        try std.testing.expect(command == .run);
        if (!case.native) {
            for (command.run.profile.?.diagnostics) |item| try std.testing.expect(item.reason != .unsupported_setting);
            try std.testing.expectEqual(@as(usize, 0), command.run.cfg.unsupported.len);
        }
        const modes = command.run.pi_queue_modes;
        const line = try std.fmt.allocPrint(alloc, "{s} {s}/{s}\n", .{ case.name, modes.steering.label(), modes.follow_up.label() });
        defer alloc.free(line);
        try out.appendSlice(alloc, line);
    }
    try (@import("ohsnap"){}).snap(@src(),
        \\[]u8
        \\  "defaults one-at-a-time/one-at-a-time
        \\profile all/all
        \\global one-at-a-time/all
        \\project all/one-at-a-time
        \\invalid one-at-a-time/one-at-a-time
        \\malformed profile one-at-a-time/all
        \\native one-at-a-time/one-at-a-time
        \\"
    ).expectEqual(out.items);
}

test "IR5 setting: PI_HARDWARE_CURSOR=1 shows the cursor, and the profile's setting wins over it" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try iog.makePath(tmp.dir, "home/.pz");
    const home = try iog.realpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);

    // The environment shows the terminal's cursor; it is pi's rule for the
    // runs no settings file has an opinion about.
    const profile = try ir5_profile(alloc, &tmp, "{}");
    defer alloc.free(profile);
    var from_env = try parse(alloc, tmp.dir, &.{ "--print", "hi", "--pi-profile", profile }, .{ .home = home, .pi_hardware_cursor = "1" });
    defer from_env.deinit(alloc);
    try std.testing.expect(from_env.run.show_hardware_cursor);

    // Without the variable the run draws pi's fake cursor.
    var plain = try parse(alloc, tmp.dir, &.{ "--print", "hi", "--pi-profile", profile }, .{ .home = home });
    defer plain.deinit(alloc);
    try std.testing.expect(!plain.run.show_hardware_cursor);

    // `PI_HARDWARE_CURSOR=0` is not "on": pi compares against "1".
    var zero = try parse(alloc, tmp.dir, &.{ "--print", "hi", "--pi-profile", profile }, .{ .home = home, .pi_hardware_cursor = "0" });
    defer zero.deinit(alloc);
    try std.testing.expect(!zero.run.show_hardware_cursor);

    // The setting wins over the variable, both ways round
    // (`settings.showHardwareCursor ?? env`).
    const off_profile = try ir5_profile(alloc, &tmp, "{\"showHardwareCursor\":false}");
    defer alloc.free(off_profile);
    var off = try parse(alloc, tmp.dir, &.{ "--print", "hi", "--pi-profile", off_profile }, .{ .home = home, .pi_hardware_cursor = "1" });
    defer off.deinit(alloc);
    try std.testing.expect(!off.run.show_hardware_cursor);

    const on_profile = try ir5_profile(alloc, &tmp, "{\"showHardwareCursor\":true}");
    defer alloc.free(on_profile);
    var on = try parse(alloc, tmp.dir, &.{ "--print", "hi", "--pi-profile", on_profile }, .{ .home = home });
    defer on.deinit(alloc);
    try std.testing.expect(on.run.show_hardware_cursor);
}

/// The inspection's `pi_prompt.tool_surface` as text: its note, one line per tool with its
/// state, the totals with whether they are the sums of the lines (and each tool's `bytes` the
/// sum of its three parts), and the sizes of the tools named in `anchors`.
fn testSurfaceRows(alloc: std.mem.Allocator, inspected: []const u8, anchors: []const []const u8) ![]u8 {
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    const decoded = try std.json.parseFromSliceLeaky(std.json.Value, a, inspected, .{});
    const info = decoded.object.get("pi_prompt") orelse return error.TestUnexpectedResult;
    const found = info.object.get("tool_surface") orelse return alloc.dupe(u8, "(no tool surface)");
    const surface = found.object;
    const Field = struct {
        fn int(object: std.json.ObjectMap, key: []const u8) !i64 {
            const value = object.get(key) orelse return error.TestUnexpectedResult;
            return if (value == .integer) value.integer else error.TestUnexpectedResult;
        }
        fn text(object: std.json.ObjectMap, key: []const u8) ![]const u8 {
            const value = object.get(key) orelse return error.TestUnexpectedResult;
            return if (value == .string) value.string else error.TestUnexpectedResult;
        }
    };
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, try std.fmt.allocPrint(a, "note: {s}\n", .{try Field.text(surface, "note")}));
    const listed = surface.get("tools") orelse return error.TestUnexpectedResult;
    var declared: i64 = 0;
    var declared_bytes: i64 = 0;
    var deferred: i64 = 0;
    var deferred_bytes: i64 = 0;
    var agree = true;
    for (listed.array.items) |item| {
        const tool = item.object;
        const name = try Field.text(tool, "name");
        const state = try Field.text(tool, "state");
        const bytes = try Field.int(tool, "bytes");
        try out.appendSlice(a, try std.fmt.allocPrint(a, "{s} {s}\n", .{ name, state }));
        const parts = @as(i64, @intCast(name.len)) + try Field.int(tool, "description_bytes") + try Field.int(tool, "schema_bytes");
        if (bytes != parts) agree = false;
        if (std.mem.eql(u8, state, "declared")) {
            declared += 1;
            declared_bytes += bytes;
        }
        if (std.mem.eql(u8, state, "deferred")) {
            deferred += 1;
            deferred_bytes += bytes;
        }
    }
    if (declared != try Field.int(surface, "declared") or declared_bytes != try Field.int(surface, "declared_bytes")) agree = false;
    if (deferred != try Field.int(surface, "deferred") or deferred_bytes != try Field.int(surface, "deferred_bytes")) agree = false;
    const search = surface.get("tool_search") orelse return error.TestUnexpectedResult;
    try out.appendSlice(a, try std.fmt.allocPrint(a, "totals: declared {d}, deferred {d}, tool_search {s}; sums {s}", .{
        declared,
        deferred,
        if (search == .bool and search.bool) "declared" else "not declared",
        if (agree) "agree" else "DISAGREE",
    }));
    for (anchors) |anchor| {
        for (listed.array.items) |item| {
            const tool = item.object;
            if (!std.mem.eql(u8, try Field.text(tool, "name"), anchor)) continue;
            try out.appendSlice(a, try std.fmt.allocPrint(a, "\n{s}: description {d}, schema {d}, bytes {d}", .{
                anchor,
                try Field.int(tool, "description_bytes"),
                try Field.int(tool, "schema_bytes"),
                try Field.int(tool, "bytes"),
            }));
        }
    }
    return alloc.dupe(u8, out.items);
}

test "P44-tool-surface: the inspection lists every tool a run registers, whether a request declares it, and what it weighs" {
    // The tool declarations ride in every request. Which ones a profile leads to, and how
    // many bytes they are, could only be read off a live request so far.
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try iog.makePath(tmp.dir, "selected/extensions");
    const home = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    // The shape of the owner's profile: `tool_search` on, the pinned `todo.ts`, and the Hub
    // extension's file (any bytes: the file's name is the gate).
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "selected/settings.json", .data = "{\"defaultTools\":[\"+tool_search\"]}" });
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "selected/extensions/todo.ts", .data = @embedFile("../core/tools/plugins/todo_installed_source.txt") });
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "selected/extensions/provider-hub.ts", .data = "// the owner's extension\n" });
    const selected = try std.fs.path.join(alloc, &.{ home, "selected" });
    defer alloc.free(selected);
    // Two tools whose description and schema are literals in `hub_tool.zig`, so their sizes
    // do not move with a checkout's line endings.
    const anchors = [_][]const u8{ "hub_subagent_stats", "hub_subagent_spawn" };

    const whole = try testInspect(alloc, tmp.dir, &.{ "--pi-profile", selected, "--inspect-pi-profile" }, home);
    defer alloc.free(whole);
    const rows = try testSurfaceRows(alloc, whole, &anchors);
    defer alloc.free(rows);
    try (@import("ohsnap"){}).snap(@src(),
        \\[]u8
        \\  "note: Tools a run of this profile registers before an MCP server connects, with pz's default settings. bytes = name + description + parameter schema, before the provider's framing.
        \\read declared
        \\bash declared
        \\edit declared
        \\write declared
        \\tool_search declared
        \\todo_write declared
        \\todo_read declared
        \\hub_subagent_spawn declared
        \\hub_subagent_status declared
        \\hub_subagent_results declared
        \\hub_subagent_send declared
        \\hub_subagent_cancel declared
        \\hub_subagent_wait declared
        \\hub_supervisor_submit deferred
        \\hub_supervisor_status deferred
        \\hub_supervisor_results deferred
        \\hub_supervisor_list deferred
        \\hub_supervisor_cancel deferred
        \\hub_supervisor_resume deferred
        \\hub_supervisor_config deferred
        \\hub_supervisor_resolve deferred
        \\hub_supervisor_configure deferred
        \\hub_context_read deferred
        \\hub_model_limits deferred
        \\hub_audit_calls deferred
        \\hub_subagent_batch deferred
        \\hub_subagent_stats deferred
        \\totals: declared 13, deferred 14, tool_search declared; sums agree
        \\hub_subagent_stats: description 84, schema 62, bytes 164
        \\hub_subagent_spawn: description 299, schema 2245, bytes 2562"
    ).expectEqual(rows);

    // `--tools` narrows the surface, and a deferred tool the run names is declared.
    const narrow = try testInspect(alloc, tmp.dir, &.{ "--pi-profile", selected, "--inspect-pi-profile", "--tools", "read,hub_supervisor_config,hub_subagent_stats" }, home);
    defer alloc.free(narrow);
    const narrow_rows = try testSurfaceRows(alloc, narrow, &.{"hub_subagent_stats"});
    defer alloc.free(narrow_rows);
    try (@import("ohsnap"){}).snap(@src(),
        \\[]u8
        \\  "note: Tools a run of this profile registers before an MCP server connects, with pz's default settings. bytes = name + description + parameter schema, before the provider's framing.
        \\read declared
        \\hub_supervisor_config declared
        \\hub_subagent_stats declared
        \\totals: declared 3, deferred 0, tool_search not declared; sums agree
        \\hub_subagent_stats: description 84, schema 62, bytes 164"
    ).expectEqual(narrow_rows);
}

test "P1.2-harness-version: the hub is told which build of pz this is" {
    // The hub records the harness version of every call. `0.1.8` is the same for every build of
    // this release, so a build that fails cannot be told from one that works. The build is
    // named after a plus sign, the way a version names build metadata: `0.1.8+77dbc86`.
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try iog.makePath(tmp.dir, "selected");
    try iog.makePath(tmp.dir, "config");
    try iog.writeFile(tmp.dir, "selected/settings.json",
        \\{"defaultProvider":"hub","defaultModel":"deepseek/deepseek-v4.1-flash","defaultThinkingLevel":"max"}
    );
    try iog.writeFile(tmp.dir, "config/providers.json",
        \\{"providers":[{"name":"lane","models":["deepseek/deepseek-v4.1-flash"],"models_detailed":[{"id":"deepseek/deepseek-v4.1-flash","context_length":9000,"max_output_tokens":1500,"tools":false,"reasoning":true,"reasoning_levels":["high","max"]}]}]}
    );
    const home = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    const path = try std.fs.path.join(alloc, &.{ home, "selected" });
    defer alloc.free(path);
    const context = try std.fs.path.join(alloc, &.{ home, "context.json" });
    defer alloc.free(context);
    const raw = try std.json.Stringify.valueAlloc(alloc, .{ .connection = .{ .instance_dir = home, .credential = .{ .automatic_local = home } } }, .{});
    defer alloc.free(raw);
    try iog.writeFile(tmp.dir, "context.json", raw);
    var selected = try parse(alloc, tmp.dir, &.{ "--pi-profile", path, "--hub-context", context, "--no-extensions", "--print", "hi" }, .{ .home = home });
    defer selected.deinit(alloc);
    const state = selected.run.prepared_hub orelse return error.TestUnexpectedResult;
    var sent: []const u8 = "(no header)";
    for (state.prepared.connection.headers) |header| {
        if (std.ascii.eqlIgnoreCase(header.name, "X-Hub-Harness-Version")) sent = header.value;
    }
    try std.testing.expectEqualStrings(harness_version, sent);
    try std.testing.expectEqualStrings(version ++ "+" ++ git_hash, harness_version);
}

test "P1.2-harness-version sites: no Hub connection is given the bare version" {
    // Five places hand the version to a Hub connection (the prepared route, the extension's
    // route, the MCP route, the reload, a test fixture). One that kept the bare version would
    // show up at the hub as a second, nameless build.
    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const Scan = struct {
        // The needles are put together here, so these lines are not found by their own check.
        const needles = [_][]const u8{ ".harness_version = " ++ "version", ".harness_version = " ++ "cli.version" };

        fn dir(al: std.mem.Allocator, d: std.Io.Dir, prefix: []const u8, rows: *std.ArrayList([]const u8)) anyerror!void {
            var it = d.iterate();
            while (try it.next(iog.get())) |entry| {
                const name = try std.fmt.allocPrint(al, "{s}{s}", .{ prefix, entry.name });
                switch (entry.kind) {
                    .directory => {
                        var sub = try d.openDir(iog.get(), entry.name, .{ .iterate = true });
                        defer sub.close(iog.get());
                        try dir(al, sub, try std.fmt.allocPrint(al, "{s}/", .{name}), rows);
                    },
                    .file => {
                        if (!std.mem.endsWith(u8, entry.name, ".zig")) continue;
                        const text = try d.readFileAlloc(iog.get(), entry.name, al, .limited(64 * 1024 * 1024));
                        var lines = std.mem.splitScalar(u8, text, '\n');
                        var number: usize = 0;
                        while (lines.next()) |line| {
                            number += 1;
                            for (needles) |needle| {
                                if (std.mem.indexOf(u8, line, needle) == null) continue;
                                try rows.append(al, try std.fmt.allocPrint(al, "{s}:{d}", .{ name, number }));
                                break;
                            }
                        }
                    },
                    else => {},
                }
            }
        }

        fn before(_: void, left: []const u8, right: []const u8) bool {
            return std.mem.order(u8, left, right) == .lt;
        }
    };
    // Tests run in the tree's root.
    var src = try iog.cwd().openDir(iog.get(), "src", .{ .iterate = true });
    defer src.close(iog.get());
    var rows: std.ArrayList([]const u8) = .empty;
    try Scan.dir(a, src, "", &rows);
    std.mem.sort([]const u8, rows.items, {}, Scan.before);
    const listed: []const u8 = if (rows.items.len == 0) "(none)" else try std.mem.join(a, " ", rows.items);
    try std.testing.expectEqualStrings("(none)", listed);
}

test "P08 stored names: the providers the profile's auth.json names can be read after the file was let go" {
    // The model listing asks which providers have a stored credential and then compares each
    // provider with those names. The names of the profile's auth.json live in the loaded file.
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try iog.writeFile(tmp.dir, "auth.json",
        \\{"google-gemini-cli":{"type":"oauth","access":"fake-access","refresh":"fake-refresh","expires":4102444800000,"projectId":"stored-project"},"another-provider-with-a-longer-name":{"type":"api_key","key":"fake-key"}}
    );
    const home = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    var got = try storedProviderNamesIn(alloc, home, home);
    defer got.deinit(alloc);
    const names = got.names;
    const joined = try std.mem.join(alloc, ",", names);
    defer alloc.free(joined);
    try std.testing.expectEqualStrings("google-gemini-cli,another-provider-with-a-longer-name", joined);
}
