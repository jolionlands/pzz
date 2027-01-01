//! CLI argument parsing and validation.
const std = @import("std");
const core = @import("../core.zig");
const file_args = @import("file_args.zig");
const jstext = @import("../core/jstext.zig");
const patterns = @import("model_patterns.zig");
const pi_mode = @import("pi_mode.zig");
const permission = @import("../core/permission.zig");

pub const Mode = enum {
    tui,
    print,
    json,
    rpc,
    /// An Agent Client Protocol agent (`app/acp.zig`). Only `--mode` names it: a settings file
    /// cannot turn a run into a server.
    acp,
};

pub const ConfigSelection = union(enum) {
    auto,
    off,
    path: []const u8,
};

/// The TUI layout a run asks for (`--tui-mode`). pi offers the same two.
pub const TuiMode = enum {
    regular,
    fullscreen,
};

pub const ThinkingLevel = enum {
    off,
    minimal,
    low,
    medium,
    high,
    xhigh,
    /// pi's seventh level. It is its own level with its own budget, not an
    /// alias of `xhigh`.
    max,
    /// pz's own level: the provider picks the budget. pi has no `adaptive`.
    adaptive,

    const budget_minimal: u32 = 1024;
    const budget_low: u32 = 4096;
    const budget_medium: u32 = 10240;
    const budget_high: u32 = 32768;
    const budget_xhigh: u32 = 65536;
    const budget_max: u32 = 131072;

    pub fn toProviderOpts(self: ThinkingLevel) core.providers.Opts {
        return switch (self) {
            .off => .{ .thinking = .off },
            .adaptive => .{ .thinking = .adaptive },
            .minimal => .{ .thinking = .budget, .thinking_budget = budget_minimal },
            .low => .{ .thinking = .budget, .thinking_budget = budget_low },
            .medium => .{ .thinking = .budget, .thinking_budget = budget_medium },
            .high => .{ .thinking = .budget, .thinking_budget = budget_high },
            .xhigh => .{ .thinking = .budget, .thinking_budget = budget_xhigh },
            .max => .{ .thinking = .budget, .thinking_budget = budget_max },
        };
    }
};

/// Upper bound on repeatable `-e`/`--extension` entries held by one command line.
pub const max_extensions: usize = 64;

/// Upper bound on each repeatable path list (`--skill`, `--prompt-template`,
/// `--theme`) and on the `--append-system-prompt` list.
pub const max_paths: usize = 32;

/// Upper bound on the Pi parser diagnostics one command line can carry: `--mode`,
/// `--tui-mode`, `--tools` and two more.
pub const max_pi_diagnostics: usize = 5;

/// One diagnostic of Pi v1.4.0's parser, held as the finished text so that a
/// `Parsed` value stays plain data. The text is the message Pi prints after
/// `Error: ` or `Warning: ` (`main.js:69-73`, `:493-500`).
pub const PiDiagnostic = struct {
    buf: [max_pi_diagnostic_len]u8 = undefined,
    len: usize = 0,
    /// `main.js:69-73`: an `error` ends the run with the status 1, a `warning`
    /// is printed and the run continues.
    kind: Kind = .err,

    pub const Kind = enum { err, warning };

    pub fn text(self: *const PiDiagnostic) []const u8 {
        return self.buf[0..self.len];
    }

    pub fn isWarning(self: *const PiDiagnostic) bool {
        return self.kind == .warning;
    }
};

pub const max_pi_diagnostic_len: usize = 320;

fn emptyPiDiagnostics() [max_pi_diagnostics]PiDiagnostic {
    var out: [max_pi_diagnostics]PiDiagnostic = undefined;
    for (&out) |*slot| slot.* = .{};
    return out;
}

/// Add one Pi diagnostic, formatted like `std.fmt.bufPrint`. A text longer than
/// the buffer is dropped rather than truncated: a diagnostic that says half of
/// what Pi says is worse than the error pz reports when the list is full.
fn addPiDiagnosticKind(out: *Parsed, kind: PiDiagnostic.Kind, comptime fmt: []const u8, args: anytype) void {
    if (out.pi_diagnostic_count >= max_pi_diagnostics) return;
    const slot = &out.pi_diagnostics[out.pi_diagnostic_count];
    const text = std.fmt.bufPrint(&slot.buf, fmt, args) catch return;
    slot.len = text.len;
    slot.kind = kind;
    out.pi_diagnostic_count += 1;
}

/// An `error` diagnostic: printed as `Error: <message>`, and the run exits 1.
fn addPiDiagnostic(out: *Parsed, comptime fmt: []const u8, args: anytype) void {
    addPiDiagnosticKind(out, .err, fmt, args);
}

/// A `warning` diagnostic: printed as `Warning: <message>`, and the run goes on
/// (`cli/args.js:133-143` for `--thinking`).
fn addPiWarning(out: *Parsed, comptime fmt: []const u8, args: anytype) void {
    addPiDiagnosticKind(out, .warning, fmt, args);
}

/// Options pz gives to its own processes. The help does not name them, and a test keeps every other
/// option in it.
pub const internal_options = [_][]const u8{"--acp-session"};

pub const Parsed = struct {
    mode: Mode = .tui,
    mode_set: bool = false,
    /// `-p`/`--print`: Pi's own `result.print` boolean (`cli/args.js:145-152`).
    /// It is not a mode. `resolveMode` combines it with `--mode` the way Pi's
    /// `resolveAppMode` does (`main.js:81-92`): rpc wins, then json, then print.
    print: bool = false,
    /// The last `--mode` value, mapped to pz's modes. Pi stores it in
    /// `result.mode` and a repeat overwrites it (`cli/args.js:55`); `resolveMode`
    /// turns it into `mode`/`mode_set` at the end of the parse.
    mode_flag: ?Mode = null,
    /// `--acp-session`: this process is one session of an ACP agent. The agent starts it with
    /// this flag (`app/acp.zig`); it is not for a person, so the help does not name it.
    acp_session: bool = false,
    prompt: ?[]const u8 = null,
    cfg: ConfigSelection = .auto,
    /// Explicit external profile selection; preparation never guesses a profile.
    pi_profile: ?[]const u8 = null,
    /// True when `--pi-profile` was typed, rather than filled in by D-12's
    /// default (Pi's own agent directory). A Pi-profile run is a Pi-profile run
    /// either way; the difference is that only an explicit selection switches
    /// pz's own management commands off, because only then did the user ask for
    /// the profile's world instead of pz's.
    pi_profile_explicit: bool = false,
    /// `--native`: run pz's native mode even when Pi's agent directory exists
    /// (D-12). An explicit `--pi-profile` wins over it.
    native: bool = false,
    inspect_pi_profile: bool = false,
    hub_context: ?[]const u8 = null,
    session: SessionSel = .auto,
    no_session: bool = false,
    /// Which of Pi's session selectors the command line named (a Pi profile run keeps only the winner
    /// in `session`; the conflict text of `--fork` and `--session-id` lists every one given).
    saw_session: bool = false,
    saw_continue: bool = false,
    saw_resume: bool = false,
    tool_mask: u16 = core.tools.builtin.mask_all,
    /// True when `--tools`/`--no-tools` was given, not just defaulted.
    ///
    /// The command line wins over pi's `defaultTools`: the setting names the
    /// tools of the run only when the command line names none.
    tools_set: bool = false,
    /// The `--tools` list exactly as given. A selected Pi profile reads it with Pi's rules
    /// (names pz has no built-in for are allowed there); `tool_mask` is pz's reading of it.
    tools_raw: ?[]const u8 = null,
    /// The spelling of `--tools` as typed (`--tools` or `-t`): Pi's diagnostic names the flag
    /// (`cli/args.js:121`).
    tools_arg: ?[]const u8 = null,
    /// Built-in tools removed by `-xt`/`--exclude-tools`.
    exclude_mask: u16 = 0,
    /// Raw `-xt`/`--exclude-tools` list exactly as given.
    exclude_tools: ?[]const u8 = null,
    /// `-nbt`/`--no-builtin-tools`: the built-in tools are off. Tools that are
    /// not built in (extensions, MCP servers) stay enabled.
    no_builtin_tools: bool = false,
    /// `-nt`/`--no-tools`: every tool is off, built in or not.
    no_tools: bool = false,
    /// `-nt`/`--no-tools` was given, even when `--tools` was given too. Pi's `noTools: "all"`
    /// clears the default tool selection (`core/sdk.js:148`), so a selected Pi profile keeps the
    /// two facts apart; `no_tools` alone is pz's resolved choice, where `--tools` wins.
    no_tools_given: bool = false,
    /// `--no-mcp`: Pi's switch for the built-in MCP support (`cli/args.js:163-165`). A selected
    /// Pi profile reads it to start no MCP server; a native pz run starts none anyway.
    no_mcp: bool = false,
    plan: bool = false,
    patch_mode: ?core.tools.builtin.PatchMode = null,
    /// `--session-id <id>`: an exact project session id, created when missing.
    /// `SessionSel` resolves an existing session; this one names a new one.
    session_id: ?[]const u8 = null,
    /// `--fork <path|id>`: the session to fork into a new one.
    fork: ?[]const u8 = null,
    /// `-n`/`--name <name>`: the session display name, trimmed.
    session_name: ?[]const u8 = null,
    /// `--export <file>`: the session file to render as HTML.
    export_file: ?[]const u8 = null,
    /// The output path of `--export` (the first positional after it).
    export_out: ?[]const u8 = null,
    /// `-nc`/`--no-context-files`: AGENTS.md/CLAUDE.md discovery is off.
    no_context_files: bool = false,
    /// `--tui-mode <regular|fullscreen>`. Null means the command line did not
    /// name a layout: pi 1.4.0's default is `fullscreen`
    /// (`core/settings-defaults.js:61`), and a Pi-profile run reads pi's
    /// `tuiMode` setting before it (IR-8, owner decision D-13). Native pz
    /// keeps pz's own default, the alternate screen buffer (OPT-29, S2-33).
    tui_mode: ?TuiMode = null,
    /// `--permission-mode <ask|accept-edits|full>` (PZZ-13). Null means the
    /// command line named none and the settings or the `full` default decide.
    /// The last one of several wins, as for the other flags that take a value.
    permission_mode: ?permission.Mode = null,
    /// `-a`/`--approve` and `-na`/`--no-approve`: the per-run project trust
    /// decision. Null means undecided, and undecided is not trusted.
    approve: ?bool = null,
    /// `--skill <path>`, repeatable: extra skill files or directories.
    skill_paths: [max_paths][]const u8 = emptyPaths(),
    skill_count: usize = 0,
    /// `-ns`/`--no-skills`: skill discovery is off.
    no_skills: bool = false,
    /// `--prompt-template <path>`, repeatable: extra prompt template files or
    /// directories.
    prompt_template_paths: [max_paths][]const u8 = emptyPaths(),
    prompt_template_count: usize = 0,
    /// `-np`/`--no-prompt-templates`: prompt template discovery is off.
    no_prompt_templates: bool = false,
    /// `--theme <path>`, repeatable: extra theme files or directories.
    theme_paths: [max_paths][]const u8 = emptyPaths(),
    theme_count: usize = 0,
    /// `--use-theme <name>`: the theme to start with.
    use_theme: ?[]const u8 = null,
    /// `--no-themes`: theme discovery is off.
    no_themes: bool = false,
    /// `--private`: only models tagged "private" get a request.
    private: bool = false,
    /// `--worktree <name>`: the pz worktree the run starts in (P27, the owner's
    /// `pi-worktree` 1.3.3 package). The runtime resolves and enters it; the
    /// name itself is the package's own argument, which the inventory did not
    /// capture, so pz documented its own (`src/core/worktree.zig`).
    worktree: ?[]const u8 = null,
    /// `--preset <name>`: the model preset the run starts on (P18, the owner's
    /// `pi-spark` 0.23.1 package). The name is one of the presets the
    /// profile's `spark.json` defines.
    preset: ?[]const u8 = null,
    model: ?[]const u8 = null,
    /// Thinking level carried by a `--model provider/id:thinking` suffix.
    model_thinking: ?ThinkingLevel = null,
    models: ?[]const u8 = null, // comma-separated model list for cycling
    provider: ?[]const u8 = null,
    /// Secret. Store only: never log, print, or embed it in error text.
    api_key: ?[]const u8 = null,
    session_dir: ?[]const u8 = null,
    provider_cmd: ?[]const u8 = null,
    thinking: ThinkingLevel = .adaptive,
    /// True when `--thinking` was given, not just defaulted.
    thinking_set: bool = false,
    list_models: bool = false,
    /// Optional `--list-models` search term.
    list_models_search: ?[]const u8 = null,
    /// Index of the `auth` subcommand word when only flags that set neither a
    /// mode nor a prompt came before it (`pz --no-config auth ...`). Parsing
    /// stops there: the rest of argv belongs to the subcommand.
    auth_at: ?usize = null,
    /// Index of the `update` subcommand word (`pz update`). Parsing stops
    /// there, exactly as it does for `auth`.
    update_at: ?usize = null,
    /// Index of the `mcp` subcommand word, the same way `auth_at` works.
    /// The rest of argv belongs to the subcommand.
    mcp_at: ?usize = null,
    /// Config-free, explicit conversion of retired session formats.
    session_at: ?usize = null,
    /// Index of the `install` subcommand word, the same way `auth_at` works.
    install_at: ?usize = null,
    /// Index of the `remove` subcommand word. `pz uninstall` opens it too.
    remove_at: ?usize = null,
    /// Index of the `list` subcommand word.
    list_at: ?usize = null,
    /// Index of the `config` subcommand word. This is the resource
    /// configuration screen; it is not the `--config` file path flag.
    config_at: ?usize = null,
    /// `--verbose`: force verbose startup (pi's meaning).
    verbose: bool = false,
    /// `--print-metadata`: show the metadata block in print mode. This is what
    /// pz's `--verbose` used to do; the flag keeps the behaviour reachable
    /// after `--verbose` took pi's meaning.
    print_metadata: bool = false,
    /// `--offline`: no network except the model endpoint. `PI_OFFLINE` and
    /// `PZ_OFFLINE` set the same state; `cli.zig` combines the two.
    offline: bool = false,
    /// `--file-catalog`: the Hub catalog of the run is the hub's file
    /// (`<HUB_HOME>/config/providers.json`), the one Pi's extension reads:
    /// pz's cache of the hub's live catalog is not merged, the hub is not
    /// asked, and no background refresh runs (docs/hub.md).
    file_catalog: bool = false,
    system_prompt: ?[]const u8 = null,
    /// The first `--append-system-prompt` value.
    ///
    /// The flag is repeatable; this is the first value, kept for the policy
    /// lock, which asks whether the system prompt was touched at all. The
    /// whole list is in `append_system_prompts`.
    append_system_prompt: ?[]const u8 = null,
    /// `--append-system-prompt`, repeatable. pi pushes each occurrence into an
    /// array, so a second one adds to the first instead of replacing it.
    append_system_prompts: [max_paths][]const u8 = emptyPaths(),
    append_system_prompt_count: usize = 0,
    max_turns: u16 = 0,
    no_extensions: bool = false,
    /// Repeatable `-e`/`--extension` paths, stored only.
    extensions: [max_extensions][]const u8 = emptyExtensions(),
    extension_count: usize = 0,
    /// The words after a `--` end-of-options marker. They are messages, even
    /// when they start with a dash.
    post_args: [max_paths][]const u8 = emptyPaths(),
    post_arg_count: usize = 0,
    /// The `@file` arguments: the words that started with `@`, without the
    /// `@`. Their content goes into the message, not their path.
    file_args: [max_paths][]const u8 = emptyPaths(),
    file_arg_count: usize = 0,
    /// The positional messages. pi takes many of them; the first one is the
    /// prompt of the run and the rest are the turns that follow it.
    messages: [max_paths][]const u8 = emptyPaths(),
    message_count: usize = 0,
    /// The `--prompt` value. It is kept apart from `prompt`, because a
    /// prompt flag and a positional message cannot both be the prompt.
    prompt_flag: ?[]const u8 = null,
    show_help: bool = false,
    show_version: bool = false,
    show_upgrade: bool = false,
    show_changelog: bool = false,

    /// The diagnostics Pi v1.4.0's parser would report for this command line
    /// (`cli/args.js:41-56`, `:114-126`, `:215-226`). Pi prints each as
    /// `Error: <message>` on stderr and exits 1 (`main.js:493-500`), before the
    /// help, version or mode decision. Only a command line that selects a Pi
    /// profile fills this list; every other line keeps pz's own errors, which
    /// know the names pz adds.
    pi_diagnostics: [max_pi_diagnostics]PiDiagnostic = emptyPiDiagnostics(),
    pi_diagnostic_count: usize = 0,

    /// The built-in tools that are enabled for this run.
    ///
    /// The exclusion from `-xt`/`--exclude-tools` is applied here, not only
    /// where the mask is computed, so every consumer of the mask (the tool
    /// registry, the TUI tool list, the print-mode tool list, the agent loop)
    /// sees the same narrowed set. `--no-builtin-tools` empties the built-in
    /// set; tools that are not built in are not part of this mask and stay
    /// available.
    pub fn effectiveToolMask(self: *const Parsed) u16 {
        var mask = self.tool_mask & ~self.exclude_mask;
        if (self.no_builtin_tools) mask = 0;
        return mask;
    }

    /// The slices below take a pointer on purpose: the `Parsed` struct is
    /// large, and a by-value receiver would hand back a slice into a copy
    /// that is gone by the time the caller reads it.
    pub fn extensionSlice(self: *const Parsed) []const []const u8 {
        return self.extensions[0..self.extension_count];
    }

    pub fn skillPathSlice(self: *const Parsed) []const []const u8 {
        return self.skill_paths[0..self.skill_count];
    }

    pub fn promptTemplatePathSlice(self: *const Parsed) []const []const u8 {
        return self.prompt_template_paths[0..self.prompt_template_count];
    }

    /// The Pi parser diagnostics of this command line, in the order the flags
    /// were read. Empty unless a Pi profile is selected.
    pub fn piDiagnostics(self: *const Parsed) []const PiDiagnostic {
        return self.pi_diagnostics[0..self.pi_diagnostic_count];
    }

    pub fn themePathSlice(self: *const Parsed) []const []const u8 {
        return self.theme_paths[0..self.theme_count];
    }

    pub fn appendSystemPromptSlice(self: *const Parsed) []const []const u8 {
        return self.append_system_prompts[0..self.append_system_prompt_count];
    }

    pub fn postArgSlice(self: *const Parsed) []const []const u8 {
        return self.post_args[0..self.post_arg_count];
    }

    /// The `@file` arguments, without the `@`.
    pub fn fileArgSlice(self: *const Parsed) []const []const u8 {
        return self.file_args[0..self.file_arg_count];
    }

    /// The positional messages, in the order they were given.
    pub fn messageSlice(self: *const Parsed) []const []const u8 {
        return self.messages[0..self.message_count];
    }
};

/// Blank backing store for the repeatable path lists.
fn emptyPaths() [max_paths][]const u8 {
    const blank: []const u8 = "";
    var out: [max_paths][]const u8 = undefined;
    for (&out) |*slot| slot.* = blank;
    return out;
}

/// Blank backing store for `Parsed.extensions`; `-e` entries are written into it.
fn emptyExtensions() [max_extensions][]const u8 {
    const blank: []const u8 = "";
    var out: [max_extensions][]const u8 = undefined;
    for (&out) |*slot| slot.* = blank;
    return out;
}

pub const SessionSel = union(enum) {
    auto,
    cont,
    resm,
    explicit: []const u8,
};

pub const ParseError = error{
    DuplicatePlan,
    InvalidPlanValue,
    MissingPatchModeValue,
    DuplicatePatchMode,
    InvalidPatchMode,
    UnknownArg,
    UnexpectedPositional,
    TooManyMessages,
    TooManyFileArgs,
    MissingModeValue,
    MissingPromptValue,
    MissingConfigValue,
    MissingPiProfileValue,
    DuplicatePiProfile,
    DuplicatePiProfileInspection,
    PiProfileRequired,
    InvalidPiProfileInspectionValue,
    MissingHubContextValue,
    DuplicateHubContext,
    InvalidMode,
    DuplicateMode,
    ModeConflict,
    DuplicatePrompt,
    DuplicateConfig,
    ConfigConflict,
    PromptOnlyForPrint,
    MissingPrintPrompt,
    MissingSessionValue,
    DuplicateSession,
    SessionConflict,
    DuplicateNoSession,
    SessionNoSessionConflict,
    ForkSessionConflict,
    SessionIdConflict,
    InvalidSessionId,
    MissingToolsValue,
    InvalidTool,
    DuplicateTool,
    ToolsConflict,
    MissingModelValue,
    MissingModelsValue,
    DuplicateModel,
    MissingProviderValue,
    DuplicateProvider,
    MissingSessionDirValue,
    DuplicateSessionDir,
    MissingProviderCmdValue,
    DuplicateProviderCmd,
    MissingThinkingValue,
    InvalidThinking,
    MissingSystemPromptValue,
    MissingAppendSystemPromptValue,
    MissingMaxTurnsValue,
    InvalidMaxTurns,
    MissingApiKeyValue,
    DuplicateApiKey,
    DuplicateListModels,
    DuplicateNoBuiltinTools,
    MissingExcludeToolsValue,
    DuplicateExcludeTools,
    MissingExtensionValue,
    DuplicateExtension,
    TooManyExtensions,
    DuplicateNoExtensions,
    ExtensionNoExtensionsConflict,
    InvalidModel,
    InvalidModelThinking,
    ModelThinkingConflict,
    // The flags pi has and pz did not. Each name says what was wrong with the
    // value, never what the value was: a session id, a path or a name is not
    // a secret, but a value is never echoed back into an error either.
    MissingSessionIdValue,
    DuplicateSessionId,
    MissingForkValue,
    DuplicateFork,
    MissingNameValue,
    EmptyName,
    DuplicateName,
    MissingExportValue,
    DuplicateExport,
    MissingTuiModeValue,
    InvalidTuiMode,
    MissingPermissionModeValue,
    InvalidPermissionMode,
    DuplicateApprove,
    ApproveConflict,
    MissingSkillValue,
    DuplicateSkill,
    TooManySkills,
    SkillNoSkillsConflict,
    MissingPromptTemplateValue,
    DuplicatePromptTemplate,
    TooManyPromptTemplates,
    PromptTemplateConflict,
    MissingThemeValue,
    DuplicateTheme,
    TooManyThemes,
    MissingUseThemeValue,
    DuplicateUseTheme,
    DuplicateNoThemes,
    // P27 `--worktree <name>`: the flag of the owner's `pi-worktree` package.
    MissingWorktreeValue,
    DuplicateWorktree,
    // P18 `--preset <name>`: the flag of the owner's `pi-spark` package.
    MissingPresetValue,
    DuplicatePreset,
    TooManyAppendSystemPrompts,
    DuplicatePrintMetadata,
    // `--models` pattern errors are the matcher's own: `EmptyPattern` for a
    // malformed pattern, `EmptyList` for a list with no usable pattern. They
    // are surfaced as-is rather than renamed, so a report names the real
    // problem instead of a stand-in.
} || patterns.ParseError;

pub const mode_map = std.StaticStringMap(Mode).initComptime(.{
    .{ "tui", .tui },
    .{ "interactive", .tui },
    .{ "print", .print },
    .{ "json", .json },
    .{ "rpc", .rpc },
});

/// Pi v1.4.0 `cli/args.js:7` `VALID_THINKING_LEVELS`, in Pi's order: the levels
/// `--thinking` accepts there, and the list its warning names.
pub const pi_thinking_levels = "off, minimal, low, medium, high, xhigh, max";

const thinking_map = std.StaticStringMap(ThinkingLevel).initComptime(.{
    .{ "off", .off },
    .{ "none", .off },
    .{ "disabled", .off },
    .{ "minimal", .minimal },
    .{ "min", .minimal },
    .{ "low", .low },
    .{ "medium", .medium },
    .{ "med", .medium },
    .{ "high", .high },
    .{ "xhigh", .xhigh },
    .{ "max", .max },
    .{ "adaptive", .adaptive },
    .{ "auto", .adaptive },
});

/// The mode names `--mode` accepts. `text` is pi's name for the headless
/// print mode; the bare first word of a command line keeps pz's own names, so
/// `pz text` is still a prompt.
const mode_flag_map = std.StaticStringMap(Mode).initComptime(.{
    .{ "tui", .tui },
    .{ "interactive", .tui },
    .{ "print", .print },
    .{ "text", .print },
    .{ "json", .json },
    .{ "rpc", .rpc },
    .{ "acp", .acp },
});

/// The `--tui-mode` values.
const tui_mode_map = std.StaticStringMap(TuiMode).initComptime(.{
    .{ "regular", .regular },
    .{ "fullscreen", .fullscreen },
});

test "Hub context args retain explicit profile and launch document" {
    const got = try parse(&.{ "--pi-profile", "C:/selected", "--hub-context=C:/launch.json", "--mode=rpc" });
    try std.testing.expectEqualStrings("C:/launch.json", got.hub_context.?);
    try std.testing.expectEqualStrings("C:/selected", got.pi_profile.?);
}

test "Hub context args require one value and explicit profile" {
    try std.testing.expectError(error.MissingHubContextValue, parse(&.{"--hub-context"}));
    try std.testing.expectError(error.MissingHubContextValue, parse(&.{"--hub-context="}));
    try std.testing.expectError(error.PiProfileRequired, parse(&.{ "--hub-context", "C:/launch.json" }));
    try std.testing.expectError(error.DuplicateHubContext, parse(&.{ "--pi-profile", "C:/selected", "--hub-context", "C:/one.json", "--hub-context=C:/two.json" }));
}

test "profile selection args preserve explicit path and offline inspection" {
    const selected = try parse(&.{ "--pi-profile=C:/profiles/selected profile", "--inspect-pi-profile", "--print" });
    const summary = try std.fmt.allocPrint(std.testing.allocator, "{s}/{any}/{s}", .{ selected.pi_profile.?, selected.inspect_pi_profile, @tagName(selected.mode) });
    defer std.testing.allocator.free(summary);
    try (@import("ohsnap"){}).snap(@src(),
        \\[]u8
        \\  "C:/profiles/selected profile/true/print"
    ).expectEqual(summary);
}

test "D12 default pi profile: Args.pi_profile carries the Pi agent directory a plain run starts with" {
    // D-12's default is a profile the run starts in, not one the user named:
    // `--pi-profile` replaces it, and only the explicit spelling counts as a
    // selection of a profile's world.
    const injected = try parseWithDetailDefaults(&.{ "install", "pkg" }, null, .{ .pi_profile = "C:/Users/fixture/.pi/agent" });
    try std.testing.expectEqualStrings("C:/Users/fixture/.pi/agent", injected.pi_profile.?);
    try std.testing.expect(!injected.pi_profile_explicit);
    try std.testing.expectEqual(@as(?usize, 0), injected.install_at);

    const explicit = try parseWithDetailDefaults(&.{ "--pi-profile", "/profile" }, null, .{ .pi_profile = "/default" });
    try std.testing.expectEqualStrings("/profile", explicit.pi_profile.?);
    try std.testing.expect(explicit.pi_profile_explicit);

    // Two explicit values are still a usage error, even with a default in place.
    try std.testing.expectError(
        error.DuplicatePiProfile,
        parseWithDetailDefaults(&.{ "--pi-profile", "/a", "--pi-profile", "/b" }, null, .{ .pi_profile = "/default" }),
    );

    // `--native` is read whether or not the default filled a profile in.
    const native_flag = try parseWithDetailDefaults(&.{ "--native", "--print", "hi" }, null, .{ .pi_profile = "/default" });
    try std.testing.expect(native_flag.native);
    try std.testing.expect(!native_flag.pi_profile_explicit);
    try std.testing.expect(nativeFlagRequested(&.{ "--native", "--print", "hi" }));
    // After `--` a word is a message, never the flag.
    try std.testing.expect(!nativeFlagRequested(&.{ "--print", "hi", "--", "--native" }));
}

test "profile selection args reject missing conflicting and valued inspection flags" {
    try std.testing.expectError(error.MissingPiProfileValue, parse(&.{"--pi-profile"}));
    try std.testing.expectError(error.MissingPiProfileValue, parse(&.{"--pi-profile="}));
    try std.testing.expectError(error.DuplicatePiProfile, parse(&.{ "--pi-profile", "/selected", "--pi-profile", "/other" }));
    try std.testing.expectError(error.PiProfileRequired, parse(&.{"--inspect-pi-profile"}));
    try std.testing.expectError(error.DuplicatePiProfileInspection, parse(&.{ "--pi-profile", "/selected", "--inspect-pi-profile", "--inspect-pi-profile" }));
    try std.testing.expectError(error.InvalidPiProfileInspectionValue, parse(&.{ "--pi-profile", "/selected", "--inspect-pi-profile=false" }));
}

pub fn parse(argv: []const []const u8) ParseError!Parsed {
    return parseWithDetail(argv, null);
}

/// What the parser refused, when it refused something it can name.
///
/// The parser never echoes a value back into an error, but the name of an
/// option is not a value: a user who typed `--modle` has to learn which
/// option pz did not know.
pub const Detail = struct {
    /// The option the parser did not know, as it was typed.
    unknown_arg: ?[]const u8 = null,
};

/// The profile the run starts in when the command line names none (D-12: Pi's
/// own agent directory, when it exists). It is a default, not an instruction:
/// `--pi-profile` on the command line replaces it, and the run keeps pz's
/// management commands because the user did not ask for a profile's world.
pub const Defaults = struct {
    pi_profile: ?[]const u8 = null,
};

/// Parse the command line, and report the option the parser refused.
pub fn parseWithDetail(argv: []const []const u8, detail: ?*Detail) ParseError!Parsed {
    return parseWithDetailDefaults(argv, detail, .{});
}

/// Parse the command line with the defaults the caller resolved before the
/// parse, and report the option the parser refused.
pub fn parseWithDetailDefaults(argv: []const []const u8, detail: ?*Detail, defaults: Defaults) ParseError!Parsed {
    var native_tools_conflict = false;
    var out = parseInner(argv, &native_tools_conflict, detail, defaults) catch |err| {
        // Native parsing used to reject the pair immediately, before a later token's error.
        if (native_tools_conflict) return error.ToolsConflict;
        return err;
    };
    // Subcommands return before the normal post-argv validation below.
    try checkToolPair(&out);
    return out;
}

fn parseInner(argv: []const []const u8, native_tools_conflict: *bool, detail: ?*Detail, defaults: Defaults) ParseError!Parsed {
    var out = Parsed{ .pi_profile = defaults.pi_profile };
    var pi_profile_defaulted = defaults.pi_profile != null;
    errdefer native_tools_conflict.* = out.no_tools and out.tools_raw != null and out.pi_profile == null;
    var cfg_seen = false;
    var session_seen = false;
    // A Pi profile run takes Pi's precedence among the session flags instead of refusing the pair.
    // A defaulted profile (D-12) is a Pi profile run too, and the parse has to know that
    // before it reads the first flag.
    const lenient = piProfileRequested(argv) or pi_profile_defaulted;
    var end_of_options = false;

    const Flag = enum {
        plan,
        patch_mode,
        help,
        version,
        upgrade,
        cont,
        resm,
        session,
        no_session,
        tui,
        print,
        mode,
        prompt,
        config,
        no_config,
        pi_profile,
        native,
        inspect_pi_profile,
        hub_context,
        no_tools,
        no_mcp,
        tools,
        model,
        model_id,
        models,
        provider,
        session_dir,
        provider_cmd,
        thinking,
        verbose,
        offline,
        file_catalog,
        acp_session,
        system_prompt,
        append_system_prompt,
        changelog,
        max_turns,
        api_key,
        list_models,
        no_builtin_tools,
        exclude_tools,
        extension,
        no_extensions,
        session_id,
        fork,
        name,
        export_file,
        no_context_files,
        tui_mode,
        permission_mode,
        approve,
        no_approve,
        skill,
        no_skills,
        prompt_template,
        no_prompt_templates,
        theme,
        use_theme,
        no_themes,
        private,
        worktree,
        preset,
        print_metadata,
    };
    const flag_map = std.StaticStringMap(Flag).initComptime(.{
        .{ "-h", .help },
        .{ "--help", .help },
        .{ "-V", .version },
        .{ "--version", .version },
        .{ "-v", .version },
        .{ "--upgrade", .upgrade },
        .{ "--self-upgrade", .upgrade },
        .{ "-c", .cont },
        .{ "--continue", .cont },
        .{ "-r", .resm },
        .{ "--resume", .resm },
        .{ "--session", .session },
        .{ "--no-session", .no_session },
        .{ "--tui", .tui },
        .{ "--print", .print },
        .{ "-m", .mode },
        .{ "--mode", .mode },
        .{ "-p", .print },
        .{ "--prompt", .prompt },
        .{ "-C", .config },
        .{ "--config", .config },
        .{ "--no-config", .no_config },
        .{ "--pi-profile", .pi_profile },
        .{ "--native", .native },
        .{ "--inspect-pi-profile", .inspect_pi_profile },
        .{ "--hub-context", .hub_context },
        .{ "-nt", .no_tools },
        .{ "--no-tools", .no_tools },
        .{ "--plan", .plan },
        .{ "--patch-mode", .patch_mode },
        .{ "-t", .tools },
        .{ "--tools", .tools },
        .{ "-xt", .exclude_tools },
        .{ "--exclude-tools", .exclude_tools },
        .{ "-nbt", .no_builtin_tools },
        .{ "--no-builtin-tools", .no_builtin_tools },
        .{ "--model", .model },
        .{ "--model-id", .model_id },
        .{ "--models", .models },
        .{ "--provider", .provider },
        .{ "--session-dir", .session_dir },
        .{ "--provider-cmd", .provider_cmd },
        .{ "--thinking", .thinking },
        .{ "--verbose", .verbose },
        .{ "--offline", .offline },
        .{ "--file-catalog", .file_catalog },
        .{ "--acp-session", .acp_session },
        .{ "--system-prompt", .system_prompt },
        .{ "--append-system-prompt", .append_system_prompt },
        .{ "--changelog", .changelog },
        .{ "--max-turns", .max_turns },
        .{ "--api-key", .api_key },
        .{ "--list-models", .list_models },
        .{ "-e", .extension },
        .{ "--extension", .extension },
        .{ "--no-extensions", .no_extensions },
        .{ "-ne", .no_extensions },
        .{ "--no-mcp", .no_mcp },
        .{ "--session-id", .session_id },
        .{ "--fork", .fork },
        .{ "-n", .name },
        .{ "--name", .name },
        .{ "--export", .export_file },
        .{ "-nc", .no_context_files },
        .{ "--no-context-files", .no_context_files },
        .{ "--tui-mode", .tui_mode },
        .{ "--permission-mode", .permission_mode },
        .{ "-a", .approve },
        .{ "--approve", .approve },
        .{ "-na", .no_approve },
        .{ "--no-approve", .no_approve },
        .{ "--skill", .skill },
        .{ "-ns", .no_skills },
        .{ "--no-skills", .no_skills },
        .{ "--prompt-template", .prompt_template },
        .{ "-np", .no_prompt_templates },
        .{ "--no-prompt-templates", .no_prompt_templates },
        .{ "--theme", .theme },
        .{ "--use-theme", .use_theme },
        .{ "--no-themes", .no_themes },
        .{ "--private", .private },
        .{ "--worktree", .worktree },
        .{ "--preset", .preset },
        .{ "--print-metadata", .print_metadata },
    });
    var i: usize = 0;
    while (i < argv.len) : (i += 1) {
        const tok = argv[i];

        // `--` ends the options. Everything after it is a message, even when
        // it starts with a dash: `pz -p -- "- Summarize these points"`.
        if (!end_of_options and std.mem.eql(u8, tok, "--")) {
            end_of_options = true;
            continue;
        }

        // Split --flag=value form
        var flag_name = tok;
        var eq_val: ?[]const u8 = null;
        if (std.mem.startsWith(u8, tok, "--")) {
            if (std.mem.indexOfScalar(u8, tok[2..], '=')) |eq| {
                flag_name = tok[0 .. eq + 2];
                eq_val = tok[eq + 3 ..]; // may be empty for --flag=
            }
        }

        // After `--` nothing is a flag any more, so the lookup is skipped.
        const flag = if (end_of_options) null else flag_map.get(flag_name);
        if (flag) |f| {
            switch (f) {
                .help => out.show_help = true,
                .version => out.show_version = true,
                .upgrade => out.show_upgrade = true,
                .changelog => out.show_changelog = true,
                .cont => {
                    out.saw_continue = true;
                    try setSession(&out, &session_seen, .cont, lenient);
                },
                .resm => {
                    out.saw_resume = true;
                    try setSession(&out, &session_seen, .resm, lenient);
                },
                .session => {
                    const val = eq_val orelse takeVal(argv, &i) orelse return error.MissingSessionValue;
                    if (val.len == 0) return error.MissingSessionValue;
                    out.saw_session = true;
                    try setSession(&out, &session_seen, .{ .explicit = val }, lenient);
                },
                .no_session => try setNoSession(&out, session_seen, lenient),
                .tui => try setMode(&out, .tui),
                .print => try recordMode(&out, .print),
                .mode => {
                    // Pi v1.4.0 `cli/args.js:41-56` validates the value and reports a diagnostic
                    // instead of stopping the parse: a missing value, or a flag where the value
                    // belongs, leaves the token to be read as a flag. Every run reads it that
                    // way; pz keeps its own extra names (`tui`, `interactive`, `print`).
                    const mode: ?[]const u8 = eq_val orelse blk: {
                        const next = if (i + 1 < argv.len) argv[i + 1] else null;
                        if (next == null or isOpt(next.?)) break :blk null;
                        i += 1;
                        break :blk argv[i];
                    };
                    if (mode == null) {
                        addPiDiagnostic(&out, "--mode requires text, json, rpc", .{});
                    } else if (mode_flag_map.get(mode.?)) |m| {
                        try recordMode(&out, m);
                    } else {
                        addPiDiagnostic(&out, "Invalid mode \"{s}\". Valid values: text, json, rpc", .{mode.?});
                    }
                },
                .prompt => {
                    const val = eq_val orelse takeVal(argv, &i) orelse return error.MissingPromptValue;
                    if (val.len == 0) return error.MissingPromptValue;
                    try setPrompt(&out, val);
                },
                .config => {
                    const val = eq_val orelse takeVal(argv, &i) orelse return error.MissingConfigValue;
                    try setCfg(&out, &cfg_seen, .{ .path = val });
                },
                .no_config => try setCfg(&out, &cfg_seen, .off),
                .pi_profile => {
                    // D-12 fills this in from Pi's agent directory: an explicit
                    // `--pi-profile` replaces that default instead of colliding
                    // with it, and only the explicit spelling selects a
                    // profile's world over pz's own management commands.
                    if (out.pi_profile != null and !pi_profile_defaulted) return error.DuplicatePiProfile;
                    const val = eq_val orelse takeVal(argv, &i) orelse return error.MissingPiProfileValue;
                    if (val.len == 0) return error.MissingPiProfileValue;
                    out.pi_profile = val;
                    out.pi_profile_explicit = true;
                    pi_profile_defaulted = false;
                },
                // D-12: a switch, and repeating it is not an error.
                .native => out.native = true,
                .inspect_pi_profile => {
                    if (eq_val != null) return error.InvalidPiProfileInspectionValue;
                    if (out.inspect_pi_profile) return error.DuplicatePiProfileInspection;
                    out.inspect_pi_profile = true;
                },
                .hub_context => {
                    if (out.hub_context != null) return error.DuplicateHubContext;
                    const val = eq_val orelse takeVal(argv, &i) orelse return error.MissingHubContextValue;
                    if (val.len == 0) return error.MissingHubContextValue;
                    out.hub_context = val;
                },
                .no_tools => {
                    if (out.no_tools) return error.ToolsConflict;
                    out.tool_mask = 0;
                    out.tools_set = true;
                    out.no_tools = true;
                    out.no_tools_given = true;
                },
                // Pi v1.4.0 `cli/args.js:163-165`: a switch, and repeating it is not an error.
                .no_mcp => out.no_mcp = true,
                .tools => {
                    const val = eq_val orelse takeVal(argv, &i) orelse return error.MissingToolsValue;
                    if (val.len == 0) return error.MissingToolsValue;
                    // The mask is read after the loop, once it is known whether a Pi profile
                    // (whose tool names are Pi's) is selected.
                    if (out.tools_raw != null) return error.ToolsConflict;
                    out.tool_mask = 0;
                    out.tools_set = true;
                    out.tools_raw = val;
                    // Pi's diagnostic names the flag as it was typed (`cli/args.js:121`).
                    if (out.tools_arg == null) out.tools_arg = if (eq_val != null) flag_name else tok;
                },
                .model => {
                    const val = eq_val orelse takeVal(argv, &i) orelse return error.MissingModelValue;
                    if (val.len == 0) return error.MissingModelValue;
                    try setModel(&out, val);
                },
                // The whole value is the id: `--model` takes what stands
                // behind the last colon for a thinking level.
                .model_id => {
                    const val = eq_val orelse takeVal(argv, &i) orelse return error.MissingModelValue;
                    if (val.len == 0) return error.MissingModelValue;
                    if (out.model != null) return error.DuplicateModel;
                    out.model = val;
                },
                .models => {
                    const val = eq_val orelse takeVal(argv, &i) orelse return error.MissingModelsValue;
                    // Pi v1.4.0 `cli/args.js:102-106` drops empty patterns, so a list with none is
                    // an empty scope, not a usage error. Every run reads it that way; the native
                    // pattern rules still apply to the patterns that are left.
                    if (!lenient) try checkModelPatterns(val);
                    out.models = val;
                },
                .provider => {
                    const val = eq_val orelse takeVal(argv, &i) orelse return error.MissingProviderValue;
                    if (val.len == 0) return error.MissingProviderValue;
                    try setProvider(&out, val);
                },
                .session_dir => {
                    const val = eq_val orelse takeVal(argv, &i) orelse return error.MissingSessionDirValue;
                    if (val.len == 0) return error.MissingSessionDirValue;
                    try setSessionDir(&out, val);
                },
                .provider_cmd => {
                    const val = eq_val orelse takeVal(argv, &i) orelse return error.MissingProviderCmdValue;
                    if (val.len == 0) return error.MissingProviderCmdValue;
                    try setProviderCmd(&out, val);
                },
                .thinking => {
                    const val = eq_val orelse takeVal(argv, &i) orelse return error.MissingThinkingValue;
                    if (val.len == 0) return error.MissingThinkingValue;
                    // Symmetric with setModel: a `:thinking` suffix and --thinking
                    // may not both pick the level, in either order.
                    if (out.model_thinking != null) return error.ModelThinkingConflict;
                    if (parseThinking(val)) |level| {
                        out.thinking = level;
                        out.thinking_set = true;
                    } else if (lenient) {
                        // Pi v1.4.0 `cli/args.js:133-143`: a value that is not a level is a
                        // *warning* diagnostic, and the run goes on with the level it would
                        // have had without the flag. pz keeps its own extra names (`min`,
                        // `med`, `adaptive`, …) the way it keeps its own `--mode` names.
                        addPiWarning(&out, "Invalid thinking level \"{s}\". Valid values: {s}", .{ val, pi_thinking_levels });
                    } else {
                        return error.InvalidThinking;
                    }
                },
                .verbose => out.verbose = true,
                .print_metadata => {
                    if (out.print_metadata) return error.DuplicatePrintMetadata;
                    out.print_metadata = true;
                },
                .offline => out.offline = true,
                .file_catalog => out.file_catalog = true,
                .acp_session => {
                    out.acp_session = true;
                    try recordMode(&out, .acp);
                },
                .system_prompt => {
                    const val = eq_val orelse takeVal(argv, &i) orelse return error.MissingSystemPromptValue;
                    if (val.len == 0) return error.MissingSystemPromptValue;
                    out.system_prompt = val;
                },
                .append_system_prompt => {
                    const val = eq_val orelse takeVal(argv, &i) orelse return error.MissingAppendSystemPromptValue;
                    if (val.len == 0) return error.MissingAppendSystemPromptValue;
                    try addAppendSystemPrompt(&out, val);
                },
                .max_turns => {
                    const val = eq_val orelse takeVal(argv, &i) orelse return error.MissingMaxTurnsValue;
                    out.max_turns = std.fmt.parseInt(u16, val, 10) catch return error.InvalidMaxTurns;
                },
                .api_key => {
                    const val = eq_val orelse takeVal(argv, &i) orelse return error.MissingApiKeyValue;
                    if (val.len == 0) return error.MissingApiKeyValue;
                    try setApiKey(&out, val);
                },
                .list_models => {
                    if (out.list_models) return error.DuplicateListModels;
                    out.list_models = true;
                    // Optional search term: a bare token only, never the next flag.
                    if (eq_val orelse takeOptVal(argv, &i)) |search| {
                        if (search.len != 0) out.list_models_search = search;
                    }
                },
                .plan => {
                    if (eq_val != null) return error.InvalidPlanValue;
                    if (out.plan) return error.DuplicatePlan;
                    out.plan = true;
                },
                .patch_mode => {
                    if (out.patch_mode != null) return error.DuplicatePatchMode;
                    const val = eq_val orelse takeVal(argv, &i) orelse return error.MissingPatchModeValue;
                    if (val.len == 0) return error.MissingPatchModeValue;
                    out.patch_mode = std.meta.stringToEnum(core.tools.builtin.PatchMode, val) orelse return error.InvalidPatchMode;
                },
                .no_builtin_tools => try setNoBuiltinTools(&out),
                .exclude_tools => {
                    const val = eq_val orelse takeVal(argv, &i) orelse return error.MissingExcludeToolsValue;
                    if (val.len == 0) return error.MissingExcludeToolsValue;
                    try setExcludeTools(&out, val);
                },
                .extension => {
                    const val = eq_val orelse takeVal(argv, &i) orelse return error.MissingExtensionValue;
                    if (val.len == 0) return error.MissingExtensionValue;
                    try addExtension(&out, val);
                },
                .no_extensions => try setNoExtensions(&out),
                .session_id => {
                    const val = eq_val orelse takeVal(argv, &i) orelse return error.MissingSessionIdValue;
                    if (val.len == 0) return error.MissingSessionIdValue;
                    if (out.session_id != null) return error.DuplicateSessionId;
                    out.session_id = val;
                },
                .fork => {
                    const val = eq_val orelse takeVal(argv, &i) orelse return error.MissingForkValue;
                    if (val.len == 0) return error.MissingForkValue;
                    if (out.fork != null) return error.DuplicateFork;
                    out.fork = val;
                },
                .name => {
                    const val = eq_val orelse takeVal(argv, &i) orelse return error.MissingNameValue;
                    // The name is trimmed; an empty name is a usage error, not a
                    // silently unset name.
                    const trimmed = std.mem.trim(u8, val, " \t\r\n");
                    if (trimmed.len == 0) return error.EmptyName;
                    if (out.session_name != null) return error.DuplicateName;
                    out.session_name = trimmed;
                },
                .export_file => {
                    const val = eq_val orelse takeVal(argv, &i) orelse return error.MissingExportValue;
                    if (val.len == 0) return error.MissingExportValue;
                    if (out.export_file != null) return error.DuplicateExport;
                    out.export_file = val;
                },
                .no_context_files => out.no_context_files = true,
                .tui_mode => {
                    // Pi v1.4.0 `cli/args.js:213-226`: the same diagnostic shape as `--mode`.
                    if (lenient) {
                        const mode: ?[]const u8 = eq_val orelse blk: {
                            const next = if (i + 1 < argv.len) argv[i + 1] else null;
                            if (next == null or isOpt(next.?)) break :blk null;
                            i += 1;
                            break :blk argv[i];
                        };
                        if (mode == null) {
                            addPiDiagnostic(&out, "--tui-mode requires regular or fullscreen", .{});
                        } else if (tui_mode_map.get(mode.?)) |m| {
                            out.tui_mode = m;
                        } else {
                            addPiDiagnostic(&out, "Invalid TUI mode \"{s}\". Valid values: regular, fullscreen", .{mode.?});
                        }
                    } else {
                        const val = eq_val orelse takeVal(argv, &i) orelse return error.MissingTuiModeValue;
                        if (val.len == 0) return error.MissingTuiModeValue;
                        out.tui_mode = tui_mode_map.get(val) orelse return error.InvalidTuiMode;
                    }
                },
                .permission_mode => {
                    const val = eq_val orelse takeVal(argv, &i) orelse return error.MissingPermissionModeValue;
                    if (val.len == 0) return error.MissingPermissionModeValue;
                    out.permission_mode = permission.parse(val) orelse return error.InvalidPermissionMode;
                },
                .approve => try setApprove(&out, true),
                .no_approve => try setApprove(&out, false),
                .skill => {
                    const val = eq_val orelse takeVal(argv, &i) orelse return error.MissingSkillValue;
                    if (val.len == 0) return error.MissingSkillValue;
                    try addPath(&out.skill_paths, &out.skill_count, val, error.DuplicateSkill, error.TooManySkills);
                },
                .no_skills => {
                    if (out.no_skills) return error.SkillNoSkillsConflict;
                    if (out.skill_count > 0) return error.SkillNoSkillsConflict;
                    out.no_skills = true;
                },
                .prompt_template => {
                    const val = eq_val orelse takeVal(argv, &i) orelse return error.MissingPromptTemplateValue;
                    if (val.len == 0) return error.MissingPromptTemplateValue;
                    try addPath(
                        &out.prompt_template_paths,
                        &out.prompt_template_count,
                        val,
                        error.DuplicatePromptTemplate,
                        error.TooManyPromptTemplates,
                    );
                },
                .no_prompt_templates => {
                    if (out.no_prompt_templates) return error.PromptTemplateConflict;
                    if (out.prompt_template_count > 0) return error.PromptTemplateConflict;
                    out.no_prompt_templates = true;
                },
                .theme => {
                    const val = eq_val orelse takeVal(argv, &i) orelse return error.MissingThemeValue;
                    if (val.len == 0) return error.MissingThemeValue;
                    try addPath(&out.theme_paths, &out.theme_count, val, error.DuplicateTheme, error.TooManyThemes);
                },
                .use_theme => {
                    const val = eq_val orelse takeVal(argv, &i) orelse return error.MissingUseThemeValue;
                    if (val.len == 0) return error.MissingUseThemeValue;
                    if (out.use_theme != null) return error.DuplicateUseTheme;
                    out.use_theme = val;
                },
                .private => out.private = true,
                .no_themes => {
                    if (out.no_themes) return error.DuplicateNoThemes;
                    out.no_themes = true;
                },
                .worktree => {
                    const val = eq_val orelse takeVal(argv, &i) orelse return error.MissingWorktreeValue;
                    if (val.len == 0) return error.MissingWorktreeValue;
                    if (out.worktree != null) return error.DuplicateWorktree;
                    out.worktree = val;
                },
                .preset => {
                    const val = eq_val orelse takeVal(argv, &i) orelse return error.MissingPresetValue;
                    if (val.len == 0) return error.MissingPresetValue;
                    if (out.preset != null) return error.DuplicatePreset;
                    out.preset = val;
                },
            }
            continue;
        }

        // After `--` every word is a message, dash or not.
        if (end_of_options) {
            try addPostArg(&out, tok);
            continue;
        }

        if (!isOpt(tok)) {
            if (i == 0 and !modeNamed(&out) and mode_map.get(tok) != null) {
                try recordMode(&out, try parseMode(tok));
                continue;
            }
            // `auth` opens the subcommand when only flags that set neither a mode
            // nor a prompt came before it, so `pz --no-config auth ...` works like
            // `pz auth ...`. After `-p`, `--tui` or a prompt it stays a prompt.
            if (!modeNamed(&out) and out.prompt == null and std.mem.eql(u8, tok, "auth")) {
                out.auth_at = i;
                return out;
            }
            // `update` is a subcommand in pi too. It opens the same way `auth`
            // does, so `pz update` never collides with a prompt that was asked
            // for explicitly.
            if (!modeNamed(&out) and out.prompt == null and std.mem.eql(u8, tok, "update")) {
                out.update_at = i;
                return out;
            }
            // `--export <session>` takes the output path as its first
            // positional: `pz --export session.jsonl out.html`.
            if (out.export_file != null and out.export_out == null) {
                out.export_out = tok;
                continue;
            }
            // `mcp` opens the subcommand the same way `auth` does: only flags
            // that set neither a mode nor a prompt may come before it.
            if (!modeNamed(&out) and out.prompt == null and std.mem.eql(u8, tok, "mcp")) {
                out.mcp_at = i;
                return out;
            }
            if (!modeNamed(&out) and out.prompt == null and std.mem.eql(u8, tok, "session")) {
                out.session_at = i;
                return out;
            }
            // The package commands own their argv grammar the way `auth` and
            // `mcp` do: the word opens the subcommand and the rest of argv
            // belongs to it. `config` here is the resource configuration
            // screen; the `--config` flag is the config file path.
            if (!modeNamed(&out) and out.prompt == null) {
                if (std.mem.eql(u8, tok, "install")) {
                    out.install_at = i;
                    return out;
                }
                if (std.mem.eql(u8, tok, "remove") or std.mem.eql(u8, tok, "uninstall")) {
                    out.remove_at = i;
                    return out;
                }
                if (std.mem.eql(u8, tok, "list")) {
                    out.list_at = i;
                    return out;
                }
                if (std.mem.eql(u8, tok, "config")) {
                    out.config_at = i;
                    return out;
                }
            }
            // A word that starts with `@` names a file. Its content goes into
            // the message, not its path.
            if (file_args.argPath(tok)) |path| {
                try addFileArg(&out, path);
                continue;
            }
            // Collect positional args as messages, like pi does. pi takes
            // many of them; the first one is the prompt of the run. A
            // positional is not a prompt *flag*, so more of them may follow.
            if (out.prompt == null) {
                try addMessage(&out, tok);
                continue;
            }
            // `auth`, `mcp` and `update` open a subcommand. A prompt in front
            // of one of them is a conflict, not a second message.
            if (out.prompt != null and
                (std.mem.eql(u8, tok, "auth") or std.mem.eql(u8, tok, "mcp") or std.mem.eql(u8, tok, "update")))
            {
                return error.UnexpectedPositional;
            }
            // Collect positional args as messages, like pi does. pi takes
            // many of them; the first one is the prompt of the run.
            try addMessage(&out, tok);
            continue;
        }

        // The token is not an option pz knows. Its name is reported, so a
        // user who mistyped one learns which.
        if (detail) |d| d.unknown_arg = tok;
        return error.UnknownArg;
    }

    // Pi v1.4.0 `main.js:81-92` `resolveAppMode`: the flags decide the mode before
    // the terminal does. `--tui` is pz's own flag, so a pair Pi has no equivalent
    // for (`--tui -p`, `--tui --mode json`) keeps pz's conflict.
    try resolveMode(&out);

    // Defer until a profile selected anywhere on the command line is known.
    try checkToolPair(&out);

    // `--tools` and `--exclude-tools` name pz's tools. A selected Pi profile names Pi's
    // instead (`powershell`, extension tools), and the runtime checks those against the
    // profile's tool registry, so only a run without a profile is checked here.
    if (out.pi_profile == null) {
        if (out.tools_raw) |raw| out.tool_mask = try parseToolMask(raw);
        if (out.exclude_tools) |raw| out.exclude_mask = try parseExcludeMask(raw);
    } else if (out.tools_raw) |raw| {
        // Pi v1.4.0 `cli/args.js:114-126` reports the list with `getToolListError`
        // (`core/settings-manager.js:45-55`), naming the flag as it was typed. The list itself
        // is stored as given; `--exclude-tools` takes patterns and is not validated.
        var reason_buf: [256]u8 = undefined;
        if (piToolListReason(&reason_buf, raw)) |reason| {
            addPiDiagnostic(&out, "{s}: {s}", .{ out.tools_arg orelse "--tools", reason });
        }
    }

    if (out.show_help or out.show_version or out.show_upgrade) return out;
    if (out.hub_context != null and out.pi_profile == null) return error.PiProfileRequired;
    if (out.inspect_pi_profile) {
        if (out.pi_profile == null) return error.PiProfileRequired;
        return out;
    }
    if (out.list_models) return out;
    // A message after `--` is the prompt too, so the print-mode check counts
    // it. An `@file` argument is the prompt as well: its content goes into
    // the message, so a run with only `@file` arguments has one. In a Pi
    // profile `-p` alone reads the prompt from a piped stdin, as Pi does.
    if (out.pi_profile == null and out.mode_set and out.mode == .print and out.prompt == null and out.post_arg_count == 0 and out.file_arg_count == 0) {
        return error.MissingPrintPrompt;
    }
    return out;
}

fn checkToolPair(out: *Parsed) ParseError!void {
    if (out.no_tools and out.tools_raw != null) {
        if (out.pi_profile == null) return error.ToolsConflict;
        out.no_tools = false;
    }
}

/// `isToolModifier` of Pi v1.4.0 `core/settings-manager.js:39-41`: an entry that starts with
/// `+` or `-` adds a tool to, or removes one from, the default selection.
fn isToolModifier(entry: []const u8) bool {
    return entry.len > 0 and (entry[0] == '+' or entry[0] == '-');
}

/// `getToolListError` of Pi v1.4.0 `core/settings-manager.js:45-55` for a raw `--tools` value:
/// the message Pi appends to the flag name, or null when the list is valid. A list holds plain
/// names and `*` patterns, or only `+name`/`-name` entries, which take exact names.
fn piToolListReason(buf: []u8, csv: []const u8) ?[]const u8 {
    var total: usize = 0;
    var modifiers: usize = 0;
    var first_pattern: ?[]const u8 = null;
    var it = std.mem.splitScalar(u8, csv, ',');
    while (it.next()) |part| {
        // Pi splits, trims and drops empty entries before it validates (`cli/args.js:117-120`).
        const name = jstext.trim(part);
        if (name.len == 0) continue;
        total += 1;
        if (!isToolModifier(name)) continue;
        modifiers += 1;
        if (first_pattern == null and std.mem.indexOfScalar(u8, name, '*') != null) first_pattern = name;
    }
    if (modifiers == 0) return null;
    if (modifiers < total) return "tool names cannot be mixed with +name or -name entries";
    if (first_pattern) |pattern| {
        return std.fmt.bufPrint(buf, "+name and -name entries take exact tool names, not patterns: {s}", .{pattern}) catch null;
    }
    return null;
}

fn takeVal(argv: []const []const u8, i: *usize) ?[]const u8 {
    if (i.* + 1 >= argv.len) return null;
    i.* += 1;
    return argv[i.*];
}

/// Take the next token only when it is a bare value, never a following flag.
fn takeOptVal(argv: []const []const u8, i: *usize) ?[]const u8 {
    if (i.* + 1 >= argv.len) return null;
    const next = argv[i.* + 1];
    if (isOpt(next)) return null;
    i.* += 1;
    return next;
}

fn parseThinking(raw: []const u8) ?ThinkingLevel {
    return thinking_map.get(raw);
}

fn isOpt(tok: []const u8) bool {
    return tok.len > 0 and tok[0] == '-';
}

fn parseMode(raw: []const u8) ParseError!Mode {
    return mode_map.get(raw) orelse error.InvalidMode;
}

/// Store one path in a repeatable path list. A repeated path is a usage
/// error, not a silent second copy.
fn addPath(
    list: *[max_paths][]const u8,
    count: *usize,
    value: []const u8,
    dup_err: ParseError,
    too_many_err: ParseError,
) ParseError!void {
    for (list[0..count.*]) |existing| {
        if (std.mem.eql(u8, existing, value)) return dup_err;
    }
    if (count.* >= max_paths) return too_many_err;
    list[count.*] = value;
    count.* += 1;
}

/// `--append-system-prompt` is repeatable: pi pushes each occurrence into an
/// array, so a second one adds to the first.
fn addAppendSystemPrompt(out: *Parsed, value: []const u8) ParseError!void {
    if (out.append_system_prompt_count >= max_paths) return error.TooManyAppendSystemPrompts;
    if (out.append_system_prompt == null) out.append_system_prompt = value;
    out.append_system_prompts[out.append_system_prompt_count] = value;
    out.append_system_prompt_count += 1;
}

/// The per-run project trust decision. `--approve` and `--no-approve` may not
/// both be given, and the second one is an error rather than a silent
/// override.
fn setApprove(out: *Parsed, value: bool) ParseError!void {
    if (out.approve != null) return error.ApproveConflict;
    out.approve = value;
}

/// A word after `--`. It is a message, so a prompt that was already given
/// makes the two conflict.
fn addPostArg(out: *Parsed, value: []const u8) ParseError!void {
    if (out.prompt != null) return error.DuplicatePrompt;
    // A word after `--` may still name a file.
    if (file_args.argPath(value)) |path| {
        try addFileArg(out, path);
        return;
    }
    if (out.post_arg_count >= max_paths) return error.TooManyAppendSystemPrompts;
    out.post_args[out.post_arg_count] = value;
    out.post_arg_count += 1;
}

/// A positional message.
///
/// pi takes many of them. The first one is the prompt of the run, so the
/// rest of pz keeps working with a single prompt.
fn addMessage(out: *Parsed, value: []const u8) ParseError!void {
    // A prompt flag and a positional message cannot both be the prompt.
    if (out.prompt_flag != null) return error.DuplicatePrompt;
    if (out.message_count >= max_paths) return error.TooManyMessages;
    out.messages[out.message_count] = value;
    out.message_count += 1;
    if (out.prompt == null) out.prompt = value;
}

/// An `@file` argument, with the `@` already taken off.
fn addFileArg(out: *Parsed, path: []const u8) ParseError!void {
    if (out.file_arg_count >= max_paths) return error.TooManyFileArgs;
    out.file_args[out.file_arg_count] = path;
    out.file_arg_count += 1;
}

/// Record one mode choice of the command line.
///
/// Pi's own choices are Pi's own fields: `-p`/`--print` is a boolean
/// (`cli/args.js:145-152`) and `--mode` overwrites `result.mode`
/// (`cli/args.js:55`), so a repeat of either is not an error. pz's `--tui`
/// (and its `--mode tui`/bare `tui` spellings) is a flag Pi does not have, and
/// keeps pz's duplicate/conflict rule.
fn recordMode(out: *Parsed, mode: Mode) ParseError!void {
    switch (mode) {
        .tui => try setMode(out, .tui),
        .print => out.print = true,
        .json, .rpc, .acp => out.mode_flag = mode,
    }
}

/// pz's own explicit interactive mode: `--tui`, `--mode tui`/`interactive`, or
/// the bare first word. Set directly, so `resolveMode` can report the conflict
/// with a Pi mode flag in either order.
fn setMode(out: *Parsed, mode: Mode) ParseError!void {
    if (out.mode_set) {
        if (out.mode == mode) return error.DuplicateMode;
        return error.ModeConflict;
    }
    out.mode_set = true;
    out.mode = mode;
}

/// True when the command line has named a mode so far.
///
/// The subcommand words (`auth`, `mcp`, `update`, …) only open a subcommand
/// when no mode and no prompt came first, so `pz -p auth ...` is a print run
/// whose prompt is `auth`, as it was when `-p` was a mode of pz's own.
fn modeNamed(out: *const Parsed) bool {
    return out.mode_set or out.print or out.mode_flag != null;
}

/// Pi v1.4.0 `main.js:81-92` `resolveAppMode`, the half the command line
/// decides:
///
/// 1. `--mode rpc` wins;
/// 2. otherwise `--mode json` wins;
/// 3. otherwise `-p`/`--print` is the print mode;
/// 4. otherwise the mode stays open for the terminal probe (`cli.selectMode`).
///
/// Pi keeps `--mode` and `-p` apart (`cli/args.js:41-56`, `:145-152`), so
/// `--mode json -p` is a json run and `--mode text -p` is a print run with
/// text output (`main.js:93-95` `toPrintOutputMode`). pz's own reading of
/// Pi's `text` value is the print mode whether or not `-p` was given, so
/// `--mode text` alone keeps the meaning it had (`mode text is an alias of
/// print`). pz's `--tui` has no Pi equivalent: a command line that names it
/// together with a Pi mode flag is still refused, as it was when every mode
/// went through one field.
fn resolveMode(out: *Parsed) ParseError!void {
    if (out.mode_set) {
        if (out.print or out.mode_flag != null) return error.ModeConflict;
        return;
    }
    if (out.mode_flag) |mode| {
        out.mode = mode;
        out.mode_set = true;
        return;
    }
    if (out.print) {
        out.mode = .print;
        out.mode_set = true;
    }
}

fn setPrompt(out: *Parsed, prompt: []const u8) ParseError!void {
    if (out.prompt != null) return error.DuplicatePrompt;
    out.prompt = prompt;
    out.prompt_flag = prompt;
}

fn setCfg(out: *Parsed, cfg_seen: *bool, cfg: ConfigSelection) ParseError!void {
    if (cfg_seen.*) {
        if (std.meta.activeTag(out.cfg) == std.meta.activeTag(cfg)) return error.DuplicateConfig;
        return error.ConfigConflict;
    }
    cfg_seen.* = true;
    out.cfg = cfg;
}

/// `--pi-profile` appears on the command line (before any `--`).
fn piProfileRequested(argv: []const []const u8) bool {
    for (argv) |tok| {
        if (std.mem.eql(u8, tok, "--")) return false;
        if (std.mem.eql(u8, tok, "--pi-profile") or std.mem.startsWith(u8, tok, "--pi-profile=")) return true;
    }
    return false;
}

/// `--native` appears on the command line (before any `--`).
///
/// The caller reads the flag before the parse because D-12's default profile
/// has to be known *while* the command line is parsed (the parser's Pi rules
/// depend on whether a profile is selected). `Parsed.native` is the same fact
/// once the flags have been read.
pub fn nativeFlagRequested(argv: []const []const u8) bool {
    for (argv) |tok| {
        if (std.mem.eql(u8, tok, "--")) return false;
        if (std.mem.eql(u8, tok, "--native")) return true;
    }
    return false;
}

fn sessionRank(s: SessionSel) u8 {
    return switch (s) {
        .explicit => 3,
        .resm => 2,
        .cont => 1,
        .auto => 0,
    };
}

fn setSession(out: *Parsed, session_seen: *bool, session: SessionSel, lenient: bool) ParseError!void {
    if (lenient) {
        // main.js createSessionManager: --session, then --resume, then --continue win in that order
        // (:299, :320, :335); the last of the same flag wins (args.js:80); --no-session wins over all (:280).
        if (!session_seen.* or sessionRank(session) >= sessionRank(out.session)) out.session = session;
        session_seen.* = true;
        return;
    }
    if (out.no_session) return error.SessionNoSessionConflict;
    if (session_seen.*) {
        if (std.meta.activeTag(out.session) == std.meta.activeTag(session)) return error.DuplicateSession;
        return error.SessionConflict;
    }
    session_seen.* = true;
    out.session = session;
}

fn setNoSession(out: *Parsed, session_seen: bool, lenient: bool) ParseError!void {
    if (lenient) {
        out.no_session = true;
        return;
    }
    if (out.no_session) return error.DuplicateNoSession;
    if (session_seen) return error.SessionNoSessionConflict;
    out.no_session = true;
}

/// The session flags that may not be combined, and the session id rule.
///
/// pi refuses `--fork` next to `--session`, `--continue`, `--resume` or
/// `--no-session`, and it refuses `--session-id` next to `--session`,
/// `--continue` or `--resume`. A `--session-id` that is not a session id is
/// refused as well.
///
/// The check runs after the whole command line is parsed, so the order of the
/// flags does not matter: `pz --fork x --continue` is refused the same way
/// `pz --continue --fork x` is.
pub fn validateSessionFlags(out: *const Parsed) ParseError!void {
    if (out.fork != null) {
        if (out.no_session) return error.ForkSessionConflict;
        switch (out.session) {
            .explicit, .cont, .resm => return error.ForkSessionConflict,
            .auto => {},
        }
    }
    if (out.session_id) |sid| {
        switch (out.session) {
            .explicit, .cont, .resm => return error.SessionIdConflict,
            .auto => {},
        }
        try core.session.path.validateSessionId(sid);
    }
}

/// Pi's text for a refused session flag pair (`validateForkFlags` and `validateSessionIdFlags`,
/// main.js:224-248): `Error: --fork cannot be combined with --session, --continue` and the
/// `--session-id` equivalent, listing every conflicting flag given. Null when the pair is fine.
pub fn piSessionConflictText(buf: []u8, out: *const Parsed) ?[]const u8 {
    var w = std.Io.Writer.fixed(buf);
    const who: []const u8 = if (out.fork != null) "--fork" else if (out.session_id != null) "--session-id" else return null;
    var n: usize = 0;
    const flags = [_]struct { on: bool, name: []const u8 }{
        .{ .on = out.saw_session, .name = "--session" },
        .{ .on = out.saw_continue, .name = "--continue" },
        .{ .on = out.saw_resume, .name = "--resume" },
        .{ .on = out.fork != null and out.no_session, .name = "--no-session" },
    };
    w.print("Error: {s} cannot be combined with ", .{who}) catch return null;
    for (flags) |f| if (f.on) {
        if (n > 0) w.writeAll(", ") catch return null;
        w.writeAll(f.name) catch return null;
        n += 1;
    };
    if (n == 0) return null;
    w.writeAll("\n") catch return null;
    return w.buffered();
}

/// The tool mask of a native `--tools` list.
///
/// Pi v1.4.0 `cli/args.js:114-126` and `core/settings-manager.js:39-73`: the list
/// holds plain names and `*` patterns, or only `+name`/`-name` entries, which
/// add to or remove from the defaults instead of replacing them. A native run
/// reads the list the same way, with pz's own tool names.
fn parseToolMask(raw: []const u8) ParseError!u16 {
    if (raw.len == 0) return error.MissingToolsValue;

    // Pi splits, trims and drops the empty entries (`cli/args.js:117-120`).
    var total: usize = 0;
    var modifiers: usize = 0;
    {
        var it = std.mem.splitScalar(u8, raw, ',');
        while (it.next()) |part_raw| {
            const part = std.mem.trim(u8, part_raw, " \t\r\n");
            if (part.len == 0) continue;
            total += 1;
            if (isToolModifier(part)) modifiers += 1;
        }
    }
    // A list of only `+name`/`-name` entries changes the defaults; a list that
    // mixes them with names is refused (`core/settings-manager.js:45-55`).
    if (modifiers != 0 and modifiers != total) return error.InvalidTool;

    if (modifiers == total) {
        // The defaults are pz's own: every built-in tool.
        var mask = core.tools.builtin.mask_all;
        var it = std.mem.splitScalar(u8, raw, ',');
        while (it.next()) |part_raw| {
            const part = std.mem.trim(u8, part_raw, " \t\r\n");
            if (part.len == 0) continue;
            const name = part[1..];
            // A modifier names one tool: a pattern is not a name.
            if (name.len == 0 or std.mem.indexOfScalar(u8, name, '*') != null) return error.InvalidTool;
            const bit = core.tools.builtin.maskForName(name) orelse return error.InvalidTool;
            if (part[0] == '+') mask |= bit else mask &= ~bit;
        }
        return mask;
    }

    // Plain names and patterns: they replace the defaults.
    var mask: u16 = 0;
    var named: u16 = 0;
    var it = std.mem.splitScalar(u8, raw, ',');
    while (it.next()) |part_raw| {
        const part = std.mem.trim(u8, part_raw, " \t\r\n");
        if (part.len == 0) continue;
        if (std.mem.indexOfScalar(u8, part, '*') != null) {
            mask |= maskForToolPattern(part);
            continue;
        }
        const bit = core.tools.builtin.maskForName(part) orelse return error.InvalidTool;
        if ((named & bit) != 0) return error.DuplicateTool;
        named |= bit;
        mask |= bit;
    }
    return mask;
}

/// The mask of the tools `--exclude-tools` takes out.
///
/// Pi v1.4.0 `cli/args.js:127-131`: the list is a denylist of names and
/// patterns, and it is not validated. A `+name`/`-name` entry is not a
/// modifier here: it names a tool pz does not have.
fn parseExcludeMask(raw: []const u8) ParseError!u16 {
    if (raw.len == 0) return error.MissingToolsValue;
    var mask: u16 = 0;
    var it = std.mem.splitScalar(u8, raw, ',');
    while (it.next()) |part_raw| {
        const part = std.mem.trim(u8, part_raw, " \t\r\n");
        if (part.len == 0) return error.InvalidTool;
        if (std.mem.indexOfScalar(u8, part, '*') != null) {
            mask |= maskForToolPattern(part);
            continue;
        }
        const bit = core.tools.builtin.maskForName(part) orelse return error.InvalidTool;
        if ((mask & bit) != 0) return error.DuplicateTool;
        mask |= bit;
    }
    return mask;
}

/// The mask of the built-in tools whose name matches the pattern.
///
/// Pi v1.4.0 `core/mcp-servers.js:11-27`: `*` stands for any run of
/// characters, every other character is literal, and the whole name has to
/// match.
fn maskForToolPattern(pattern: []const u8) u16 {
    var mask: u16 = 0;
    for (core.tools.builtin.nativeToolNames()) |name| {
        if (pi_mode.globMatch(pattern, name)) mask |= core.tools.builtin.maskForName(name).?;
    }
    return mask;
}

/// Store `--model`, splitting an optional `provider/id:thinking` suffix.
fn setModel(out: *Parsed, model: []const u8) ParseError!void {
    if (out.model != null) return error.DuplicateModel;

    var id = model;
    var level: ?ThinkingLevel = null;
    if (std.mem.lastIndexOfScalar(u8, model, ':')) |colon| {
        // pi spec is <provider>/<id>[:<thinking>]. The split is at the last
        // colon and the suffix is validated, so a tag-style id with an unknown
        // suffix is rejected rather than silently guessed at.
        level = parseThinking(model[colon + 1 ..]) orelse return error.InvalidModelThinking;
        if (out.thinking_set) return error.ModelThinkingConflict;
        id = model[0..colon];
        if (id.len == 0) return error.InvalidModel;
    }

    out.model = id;
    out.model_thinking = level;
}

/// Store-only: the key is a secret and is never rendered back to the user.
fn setApiKey(out: *Parsed, key: []const u8) ParseError!void {
    if (out.api_key != null) return error.DuplicateApiKey;
    out.api_key = key;
}

/// Check a `--models` list before it is stored: every comma-separated segment
/// must be a usable `model_patterns.Pattern`. Blank segments are skipped
/// exactly as `model_patterns.parseList` skips them when the cycle list is
/// built, so `--models "a,,b"` means what it says. A list with no pattern left
/// is an empty scope (`cli/args.js:102-106`), not a usage error.
/// Allocation-free, like `parse`.
fn checkModelPatterns(csv: []const u8) ParseError!void {
    var it = std.mem.splitScalar(u8, csv, ',');
    while (it.next()) |segment| {
        if (std.mem.trim(u8, segment, " \t\r\n").len == 0) continue;
        _ = try patterns.Pattern.parse(segment);
    }
}

fn setNoBuiltinTools(out: *Parsed) ParseError!void {
    if (out.no_builtin_tools) return error.DuplicateNoBuiltinTools;
    out.no_builtin_tools = true;
}

fn setExcludeTools(out: *Parsed, list: []const u8) ParseError!void {
    if (out.exclude_tools != null) return error.DuplicateExcludeTools;
    // The names are checked after the whole command line is read (see `parse`).
    out.exclude_tools = list;
}

fn addExtension(out: *Parsed, path: []const u8) ParseError!void {
    if (out.no_extensions) return error.ExtensionNoExtensionsConflict;
    for (out.extensions[0..out.extension_count]) |existing| {
        if (std.mem.eql(u8, existing, path)) return error.DuplicateExtension;
    }
    if (out.extension_count >= max_extensions) return error.TooManyExtensions;
    out.extensions[out.extension_count] = path;
    out.extension_count += 1;
}

fn setNoExtensions(out: *Parsed) ParseError!void {
    if (out.no_extensions) return error.DuplicateNoExtensions;
    if (out.extension_count > 0) return error.ExtensionNoExtensionsConflict;
    out.no_extensions = true;
}

fn setProvider(out: *Parsed, provider: []const u8) ParseError!void {
    if (out.provider != null) return error.DuplicateProvider;
    out.provider = provider;
}

fn setSessionDir(out: *Parsed, session_dir: []const u8) ParseError!void {
    if (out.session_dir != null) return error.DuplicateSessionDir;
    out.session_dir = session_dir;
}

fn setProviderCmd(out: *Parsed, cmd: []const u8) ParseError!void {
    if (out.provider_cmd != null) return error.DuplicateProviderCmd;
    out.provider_cmd = cmd;
}

// ── The package commands ──────────────────────────────────────────────────

/// The package commands pz has, and the option set they carry.
///
/// The set is pi's: `-l` picks the project scope, `--approve` and
/// `--no-approve` decide whether the project settings are trusted, and
/// `update` adds `--self`, `--extensions`, `--models`, `--all` and
/// `--extension`.
pub const PackageCmd = enum {
    install,
    remove,
    update,
    list,
    config,
};

test "plan and patch mode options preserve the no-tools ceiling and reject ambiguity" {
    const alloc = std.testing.allocator;
    const parsed = try parse(&.{ "--plan", "--patch-mode=on", "--no-tools" });
    const raw = try std.json.Stringify.valueAlloc(alloc, parsed, .{});
    defer alloc.free(raw);
    const value = try std.json.parseFromSlice(std.json.Value, alloc, raw, .{});
    defer value.deinit();
    const active = value.value.object.get("plan") orelse return error.MissingPlanFlag;
    try std.testing.expect(active.bool);
    try std.testing.expectEqualStrings("on", value.value.object.get("patch_mode").?.string);
    try std.testing.expect(parsed.no_tools);
    try std.testing.expectEqual(@as(u16, 0), parsed.effectiveToolMask());
    try std.testing.expectError(error.DuplicatePlan, parse(&.{ "--plan", "--plan" }));
    try std.testing.expectError(error.InvalidPatchMode, parse(&.{ "--patch-mode", "yes" }));
    try std.testing.expectError(error.DuplicatePatchMode, parse(&.{ "--patch-mode", "on", "--patch-mode", "off" }));
    try std.testing.expectError(error.MissingPatchModeValue, parse(&.{"--patch-mode"}));
}

/// What an `update` is asked to update.
pub const UpdateTarget = union(enum) {
    /// pz itself and every installed package.
    all,
    /// pz itself.
    self,
    /// The installed packages. The source names one of them; null is all.
    extensions: ?[]const u8,
    /// The model catalogs.
    models,
};

/// The parsed options of a package command.
///
/// A problem is carried in the struct rather than returned as an error: the
/// message names the option that caused it, and pi's parser collects the
/// same way.
pub const PackageOpts = struct {
    cmd: PackageCmd,
    /// The source the command names.
    source: ?[]const u8 = null,
    /// `-l` / `--local`: the project scope.
    local: bool = false,
    /// `--force`.
    force: bool = false,
    /// `--approve` / `--no-approve`: the project trust decision.
    approve: ?bool = null,
    /// What an `update` updates.
    target: UpdateTarget = .self,
    /// `-h` / `--help`.
    help: bool = false,
    /// The first option the command does not take.
    invalid_option: ?[]const u8 = null,
    /// The first argument the command does not take.
    invalid_argument: ?[]const u8 = null,
    /// The first option that is missing its value.
    missing_value: ?[]const u8 = null,
    /// The first pair of options that cannot be combined.
    conflicting: ?[]const u8 = null,
};

/// Parse the arguments of a package command.
///
/// The grammar is pi's: the options come in any order, the source is the
/// one argument that is not an option, and the combinations that cannot
/// hold are refused rather than guessed at.
pub fn parsePackage(cmd: PackageCmd, args: []const []const u8) PackageOpts {
    var out = PackageOpts{ .cmd = cmd };
    var self_flag = false;
    var extensions_flag = false;
    var models_flag = false;
    var all_flag = false;
    var extension_flag: ?[]const u8 = null;

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) {
            out.help = true;
            continue;
        }
        if (std.mem.eql(u8, arg, "-l") or std.mem.eql(u8, arg, "--local")) {
            if (cmd == .install or cmd == .remove or cmd == .config) {
                out.local = true;
            } else {
                out.invalid_option = out.invalid_option orelse arg;
            }
            continue;
        }
        if (std.mem.eql(u8, arg, "--self")) {
            if (cmd == .update) {
                self_flag = true;
            } else {
                out.invalid_option = out.invalid_option orelse arg;
            }
            continue;
        }
        if (std.mem.eql(u8, arg, "--extensions")) {
            if (cmd == .update) {
                extensions_flag = true;
            } else {
                out.invalid_option = out.invalid_option orelse arg;
            }
            continue;
        }
        if (std.mem.eql(u8, arg, "--models")) {
            if (cmd == .update) {
                models_flag = true;
            } else {
                out.invalid_option = out.invalid_option orelse arg;
            }
            continue;
        }
        if (std.mem.eql(u8, arg, "--all")) {
            if (cmd == .update) {
                all_flag = true;
            } else {
                out.invalid_option = out.invalid_option orelse arg;
            }
            continue;
        }
        if (std.mem.eql(u8, arg, "--approve") or std.mem.eql(u8, arg, "-a")) {
            out.approve = true;
            continue;
        }
        if (std.mem.eql(u8, arg, "--no-approve") or std.mem.eql(u8, arg, "-na")) {
            out.approve = false;
            continue;
        }
        if (std.mem.eql(u8, arg, "--force")) {
            if (cmd == .update) {
                out.force = true;
            } else {
                out.invalid_option = out.invalid_option orelse arg;
            }
            continue;
        }
        if (std.mem.eql(u8, arg, "--extension")) {
            if (cmd != .update) {
                out.invalid_option = out.invalid_option orelse arg;
                continue;
            }
            const value: ?[]const u8 = if (i + 1 < args.len) args[i + 1] else null;
            if (value == null or value.?.len == 0 or value.?[0] == '-') {
                out.missing_value = out.missing_value orelse arg;
            } else if (extension_flag != null) {
                out.conflicting = out.conflicting orelse "--extension can only be provided once";
                i += 1;
            } else {
                extension_flag = value.?;
                i += 1;
            }
            continue;
        }
        if (arg.len > 0 and arg[0] == '-') {
            out.invalid_option = out.invalid_option orelse arg;
            continue;
        }
        if (out.source == null) {
            out.source = arg;
        } else {
            out.invalid_argument = out.invalid_argument orelse arg;
        }
    }

    if (cmd == .update) {
        if (all_flag and (self_flag or extensions_flag or models_flag or extension_flag != null)) {
            out.conflicting = out.conflicting orelse
                "--all cannot be combined with --self, --extensions, --models, or --extension";
        }
        if (all_flag and out.source != null) {
            out.conflicting = out.conflicting orelse "--all cannot be combined with a positional source";
        }
        if (models_flag) {
            if (self_flag or extensions_flag or all_flag or extension_flag != null) {
                out.conflicting = out.conflicting orelse
                    "--models cannot be combined with --self, --extensions, --all, or --extension";
            }
            if (out.source != null) {
                out.conflicting = out.conflicting orelse "--models cannot be combined with a positional source";
            }
            out.target = .models;
        } else if (extension_flag) |src| {
            if (self_flag or extensions_flag or all_flag) {
                out.conflicting = out.conflicting orelse
                    "--extension cannot be combined with --self, --extensions, or --all";
            }
            if (out.source != null) {
                out.conflicting = out.conflicting orelse "--extension cannot be combined with a positional source";
            }
            out.target = .{ .extensions = src };
        } else if (out.source) |src| {
            const is_self = std.mem.eql(u8, src, "self") or std.mem.eql(u8, src, "pi");
            if (is_self) {
                out.target = if (extensions_flag) UpdateTarget.all else UpdateTarget.self;
            } else {
                if (extensions_flag or self_flag or all_flag) {
                    out.conflicting = out.conflicting orelse
                        "positional update targets cannot be combined with --self, --extensions, or --all";
                }
                out.target = .{ .extensions = src };
            }
        } else if (all_flag) {
            out.target = .all;
        } else if (self_flag and extensions_flag) {
            out.target = .all;
        } else if (self_flag) {
            out.target = .self;
        } else if (extensions_flag) {
            out.target = .{ .extensions = null };
        } else {
            out.target = .self;
        }
    }

    return out;
}
test "a package subcommand word is never the prompt" {
    // `install`, `remove`, `uninstall`, `list` and `config` open their
    // subcommand; they are never the message pz would send to a model.
    // This test is the one that fails before the package commands exist.
    for ([_][]const u8{ "install", "remove", "uninstall", "list", "config" }) |word| {
        const parsed = try parse(&.{word});
        try std.testing.expect(parsed.prompt == null);
    }
}

test "the package option set is pi's" {
    // `-l` picks the project scope, and only the commands that have a scope
    // take it.
    const install = parsePackage(.install, &.{ "./pkg", "-l" });
    try std.testing.expectEqualStrings("./pkg", install.source.?);
    try std.testing.expect(install.local);

    const list = parsePackage(.list, &.{"-l"});
    try std.testing.expect(list.invalid_option != null);

    // `--approve` and `--no-approve` are the project trust decision.
    const approved = parsePackage(.install, &.{"--approve"});
    try std.testing.expectEqual(@as(?bool, true), approved.approve);
    const refused = parsePackage(.install, &.{"--no-approve"});
    try std.testing.expectEqual(@as(?bool, false), refused.approve);

    // An option the command does not take is refused, not ignored.
    const bad = parsePackage(.install, &.{"--nope"});
    try std.testing.expect(bad.invalid_option != null);

    // A second argument is refused too.
    const two = parsePackage(.install, &.{ "a", "b" });
    try std.testing.expect(two.invalid_argument != null);

    // `--force` belongs to update.
    const forced = parsePackage(.update, &.{"--force"});
    try std.testing.expect(forced.force);
    const unforced = parsePackage(.install, &.{"--force"});
    try std.testing.expect(unforced.invalid_option != null);
}

test "the update targets are pi's" {
    // No target at all updates pz itself.
    const none = parsePackage(.update, &.{});
    switch (none.target) {
        .self => {},
        else => return error.TestUnexpectedResult,
    }

    // `self` and `pi` are the same target.
    const self = parsePackage(.update, &.{"self"});
    switch (self.target) {
        .self => {},
        else => return error.TestUnexpectedResult,
    }
    const pi = parsePackage(.update, &.{"pi"});
    switch (pi.target) {
        .self => {},
        else => return error.TestUnexpectedResult,
    }

    // A source updates one package.
    const one = parsePackage(.update, &.{"./pkg"});
    switch (one.target) {
        .extensions => |src| try std.testing.expectEqualStrings("./pkg", src.?),
        else => return error.TestUnexpectedResult,
    }

    // `--extensions` updates every package.
    const every = parsePackage(.update, &.{"--extensions"});
    switch (every.target) {
        .extensions => |src| try std.testing.expect(src == null),
        else => return error.TestUnexpectedResult,
    }

    // `--extension <source>` updates one package.
    const named = parsePackage(.update, &.{ "--extension", "./pkg" });
    switch (named.target) {
        .extensions => |src| try std.testing.expectEqualStrings("./pkg", src.?),
        else => return error.TestUnexpectedResult,
    }

    // `--models` refreshes the model catalogs.
    const models = parsePackage(.update, &.{"--models"});
    switch (models.target) {
        .models => {},
        else => return error.TestUnexpectedResult,
    }

    // `--all` updates pz and every package.
    const all = parsePackage(.update, &.{"--all"});
    switch (all.target) {
        .all => {},
        else => return error.TestUnexpectedResult,
    }

    // Combinations that cannot hold are refused.
    const clash = parsePackage(.update, &.{ "--all", "--models" });
    try std.testing.expect(clash.conflicting != null);
    const clash2 = parsePackage(.update, &.{ "--models", "./pkg" });
    try std.testing.expect(clash2.conflicting != null);
    const missing = parsePackage(.update, &.{"--extension"});
    try std.testing.expect(missing.missing_value != null);
}

test "the package subcommand words open the subcommand" {
    const install = try parse(&.{ "install", "./pkg" });
    try std.testing.expectEqual(@as(?usize, 0), install.install_at);

    const remove = try parse(&.{ "uninstall", "./pkg" });
    try std.testing.expectEqual(@as(?usize, 0), remove.remove_at);

    const list = try parse(&.{"list"});
    try std.testing.expectEqual(@as(?usize, 0), list.list_at);

    const config = try parse(&.{ "config", "-l" });
    try std.testing.expectEqual(@as(?usize, 0), config.config_at);

    // The words are the subcommands, not a prompt.
    const prompt = try parse(&.{"hello"});
    try std.testing.expectEqual(@as(?usize, null), prompt.install_at);
    try std.testing.expectEqualStrings("hello", prompt.prompt.?);
}

test "parse defaults to tui and auto config" {
    const out = try parse(&.{});

    try std.testing.expectEqual(Mode.tui, out.mode);
    try std.testing.expect(out.prompt == null);
    try std.testing.expect(std.meta.activeTag(out.cfg) == .auto);
}

test "parse models validates every pattern in a comma-separated list" {
    const out = try parse(&.{ "--models", "sonnet, anthropic/claude-*,o3" });
    try std.testing.expectEqualStrings("sonnet, anthropic/claude-*,o3", out.models.?);

    // Blank segments are skipped, exactly as model_patterns.parseList does, so
    // the stored list is the one the cycle will later split.
    const blanks = try parse(&.{"--models=a,,b,"});
    try std.testing.expectEqualStrings("a,,b,", blanks.models.?);

    const eq = try parse(&.{"--models=claude-sonnet-4-5:high"});
    try std.testing.expectEqualStrings("claude-sonnet-4-5:high", eq.models.?);

    // Every failure is an explicit error: a bad list is never stored raw and is
    // never quietly dropped, which would leave cycling off with no diagnostic.
    try std.testing.expectError(error.MissingModelsValue, parse(&.{"--models"}));
    try std.testing.expectError(error.EmptyPattern, parse(&.{ "--models", "anthropic/" }));
    try std.testing.expectError(error.EmptyPattern, parse(&.{ "--models", "sonnet,/" }));
    try std.testing.expectError(error.EmptyPattern, parse(&.{ "--models", ":high" }));
    try std.testing.expectError(
        error.EmptyPattern,
        parse(&.{ "--models", "gpt-4o", "--models", "/" }),
    );

    // Pi v1.4.0 `cli/args.js:102-106` drops the empty patterns, so a list with
    // none is an empty scope, not a usage error.
    const empty = try parse(&.{"--models", ""});
    try std.testing.expectEqualStrings("", empty.models.?);
    const only_blanks = try parse(&.{ "--models", " , ," });
    try std.testing.expectEqualStrings(" , ,", only_blanks.models.?);
}

// The renderer is imported for the flag test below only: `--list-models` is a
// parse result plus a table, and the table is what the user actually sees.
const list_models = @import("list_models.zig");

/// A registry slice in the shape the CLI reads; the product table is the one in
/// core/providers/models.zig, and it cannot be imported from here without
/// dragging the whole core into this file's test graph.
const test_registry = [_]list_models.Entry{
    .{ .provider = "anthropic", .id = "claude-sonnet-4-5", .name = "Claude Sonnet 4.5" },
    .{ .provider = "anthropic", .id = "claude-opus-4-1", .name = "Claude Opus 4.1" },
    .{ .provider = "openai", .id = "gpt-4o", .name = "GPT-4o" },
};

test "parse --list-models <search> picks the rows the command prints" {
    const alloc = std.testing.allocator;

    const parsed = try parse(&.{ "--list-models", "claude-opus" });
    try std.testing.expect(parsed.list_models);

    const table = try list_models.render(alloc, &test_registry, parsed.list_models_search);
    defer alloc.free(table);
    try std.testing.expectEqualStrings(
        \\PROVIDER   ID               NAME
        \\anthropic  claude-opus-4-1  Claude Opus 4.1
        \\
    , table);

    // An unknown search is an explicit empty result, never a full listing.
    const unknown = try parse(&.{"--list-models=definitely-not-a-model"});
    const empty = try list_models.render(alloc, &test_registry, unknown.list_models_search);
    defer alloc.free(empty);
    try std.testing.expectEqualStrings(
        "No models match \"definitely-not-a-model\".\n",
        empty,
    );
}

test "parse print subcommand positional prompt and config path" {
    const out = try parse(&.{ "print", "hello", "--config", "/tmp/pz.json" });

    try std.testing.expectEqual(Mode.print, out.mode);
    try std.testing.expect(out.prompt != null);
    try std.testing.expect(std.mem.eql(u8, out.prompt.?, "hello"));

    switch (out.cfg) {
        .path => |path| try std.testing.expect(std.mem.eql(u8, path, "/tmp/pz.json")),
        else => return error.TestUnexpectedResult,
    }
}

test "parse long forms with equals syntax" {
    const out = try parse(&.{ "--mode=print", "--prompt=ship-it", "--config=/tmp/pz.toml" });

    try std.testing.expectEqual(Mode.print, out.mode);
    try std.testing.expect(out.prompt != null);
    try std.testing.expect(std.mem.eql(u8, out.prompt.?, "ship-it"));

    switch (out.cfg) {
        .path => |path| try std.testing.expect(std.mem.eql(u8, path, "/tmp/pz.toml")),
        else => return error.TestUnexpectedResult,
    }
}

test "parse no config option" {
    const out = try parse(&.{ "--tui", "--no-config" });

    try std.testing.expectEqual(Mode.tui, out.mode);
    try std.testing.expect(std.meta.activeTag(out.cfg) == .off);
}

test "parse supports json and rpc modes" {
    const json = try parse(&.{ "--mode", "json" });
    try std.testing.expectEqual(Mode.json, json.mode);

    const rpc = try parse(&.{"rpc"});
    try std.testing.expectEqual(Mode.rpc, rpc.mode);
}

test "parse accepts interactive alias for tui mode" {
    const pos = try parse(&.{"interactive"});
    try std.testing.expectEqual(Mode.tui, pos.mode);

    const flag = try parse(&.{ "--mode", "interactive" });
    try std.testing.expectEqual(Mode.tui, flag.mode);
}

test "session-undo: session import bypasses prompt and provider configuration" {
    const parsed = try parse(&.{ "session", "import", "--from", "pz-v1", "old.jsonl", "new.jsonl" });
    try std.testing.expectEqual(@as(?usize, 0), parsed.session_at);
    try std.testing.expect(parsed.prompt == null);
    const quoted = try parse(&.{ "print", "--", "session" });
    try std.testing.expect(quoted.session_at == null);
    try std.testing.expectEqual(@as(usize, 1), quoted.post_arg_count);
    try std.testing.expectEqualStrings("session", quoted.post_args[0]);
}

test "parse help and version flags" {
    const help = try parse(&.{"--help"});
    try std.testing.expect(help.show_help);
    try std.testing.expect(!help.show_version);

    const ver = try parse(&.{"--version"});
    try std.testing.expect(!ver.show_help);
    try std.testing.expect(ver.show_version);

    const short = try parse(&.{ "-h", "-V" });
    try std.testing.expect(short.show_help);
    try std.testing.expect(short.show_version);
}

test "parse upgrade flags" {
    const up = try parse(&.{"--upgrade"});
    try std.testing.expect(up.show_upgrade);

    const self_up = try parse(&.{"--self-upgrade"});
    try std.testing.expect(self_up.show_upgrade);
}

test "errors on unknown arg" {
    try std.testing.expectError(error.UnknownArg, parse(&.{"--wat"}));
}

test "positional after mode becomes prompt" {
    const out = try parse(&.{ "tui", "hello world" });
    try std.testing.expectEqual(Mode.tui, out.mode);
    try std.testing.expectEqualStrings("hello world", out.prompt.?);
}

test "w3a positional accepts many messages" {
    // pi takes many positional messages; the first one is the prompt of the
    // run and the rest follow it.
    const parsed = try parse(&.{ "tui", "a", "b", "c" });
    try std.testing.expectEqualStrings("a", parsed.prompt.?);
    const messages = parsed.messageSlice();
    try std.testing.expectEqual(@as(usize, 3), messages.len);
    try std.testing.expectEqualStrings("a", messages[0]);
    try std.testing.expectEqualStrings("b", messages[1]);
    try std.testing.expectEqualStrings("c", messages[2]);
}

test "w3a positional a subcommand word after a prompt is still a conflict" {
    // `auth`, `mcp` and `update` open a subcommand, so a prompt in front of
    // one of them is a conflict and not a second message.
    try std.testing.expectError(error.UnexpectedPositional, parse(&.{ "hello", "auth", "print-api-key" }));
    try std.testing.expectError(error.UnexpectedPositional, parse(&.{ "hello", "mcp" }));
    try std.testing.expectError(error.UnexpectedPositional, parse(&.{ "hello", "update" }));
}

test "w3a positional an @word is a file argument and not a message" {
    const parsed = try parse(&.{ "print", "@notes.md", "what is this" });
    const files = parsed.fileArgSlice();
    try std.testing.expectEqual(@as(usize, 1), files.len);
    try std.testing.expectEqualStrings("notes.md", files[0]);
    try std.testing.expectEqualStrings("what is this", parsed.prompt.?);
    const messages = parsed.messageSlice();
    try std.testing.expectEqual(@as(usize, 1), messages.len);
}

test "auth opens the subcommand at argv[0] or after global flags" {
    const bare = try parse(&.{ "auth", "print-api-key", "--provider", "openai" });
    try std.testing.expectEqual(@as(?usize, 0), bare.auth_at);

    // Global flags that set neither a mode nor a prompt may come first.
    const after_flags = try parse(&.{ "--no-config", "--verbose", "-c", "auth", "print-api-key" });
    try std.testing.expectEqual(@as(?usize, 3), after_flags.auth_at);
}

test "a flag value named auth is not the subcommand" {
    const prompt = try parse(&.{ "-p", "auth" });
    try std.testing.expectEqual(@as(?usize, null), prompt.auth_at);
    try std.testing.expectEqualStrings("auth", prompt.prompt.?);

    const search = try parse(&.{ "--list-models", "auth" });
    try std.testing.expectEqual(@as(?usize, null), search.auth_at);
    try std.testing.expectEqualStrings("auth", search.list_models_search.?);
}

test "mcp opens the subcommand at argv[0] or after global flags" {
    const bare = try parse(&.{ "mcp", "list" });
    try std.testing.expectEqual(@as(?usize, 0), bare.mcp_at);
    try std.testing.expectEqual(@as(?usize, null), bare.auth_at);

    // Global flags that set neither a mode nor a prompt may come first.
    const after_flags = try parse(&.{ "--no-config", "-e", "ext", "mcp", "approve", "fs", "fs_glob" });
    try std.testing.expectEqual(@as(?usize, 3), after_flags.mcp_at);
    try std.testing.expectEqual(@as(usize, 1), after_flags.extension_count);
    try std.testing.expectEqualStrings("ext", after_flags.extensionSlice()[0]);
}

test "mcp after a mode word or prompt keeps its old meaning" {
    const after_mode = try parse(&.{ "tui", "mcp" });
    try std.testing.expectEqual(@as(?usize, null), after_mode.mcp_at);
    try std.testing.expectEqualStrings("mcp", after_mode.prompt.?);
}

test "auth after a mode word or prompt keeps its old meaning" {
    const after_mode = try parse(&.{ "tui", "auth" });
    try std.testing.expectEqual(@as(?usize, null), after_mode.auth_at);
    try std.testing.expectEqualStrings("auth", after_mode.prompt.?);

    try std.testing.expectError(
        error.UnexpectedPositional,
        parse(&.{ "hello", "auth", "print-api-key" }),
    );
}

test "errors on missing mode value" {
    // Pi v1.4.0 `cli/args.js:41-56`: the value is a diagnostic, not a stop.
    const missing = try parse(&.{"--mode"});
    try std.testing.expectEqualStrings("--mode requires text, json, rpc", try piDiag(&missing, 0));
}

test "errors on invalid mode value" {
    const invalid = try parse(&.{ "--mode", "headless" });
    try std.testing.expectEqualStrings("Invalid mode \"headless\". Valid values: text, json, rpc", try piDiag(&invalid, 0));
}

test "errors on mode conflict" {
    try std.testing.expectError(error.ModeConflict, parse(&.{ "--tui", "--print" }));
}

test "CLI-MODE --mode json with -p is the json mode, as Pi resolves it" {
    // Pi v1.4.0: `--mode` sets `result.mode` (`cli/args.js:41-56`), `-p` sets the
    // separate `result.print` boolean (`cli/args.js:145-152`), and `resolveAppMode`
    // (`main.js:81-92`) picks json before print. The json runner writes JSON lines,
    // so this is the line `pz --mode json -p "hi"` must take.
    const out = try parse(&.{ "--mode", "json", "-p", "hi" });
    try std.testing.expectEqual(Mode.json, out.mode);
    try std.testing.expect(out.mode_set);
    try std.testing.expectEqualStrings("hi", out.prompt.?);
}

test "CLI-MODE -p before --mode json is the json mode, as Pi resolves it" {
    // The flags are independent in Pi, so their order does not matter.
    const out = try parse(&.{ "-p", "--mode", "json", "hi" });
    try std.testing.expectEqual(Mode.json, out.mode);
    try std.testing.expect(out.mode_set);
    try std.testing.expectEqualStrings("hi", out.prompt.?);
}

test "CLI-MODE --mode rpc with -p is the rpc mode, as Pi resolves it" {
    // main.js:82-84: rpc wins over json and print.
    const out = try parse(&.{ "--mode", "rpc", "-p" });
    try std.testing.expectEqual(Mode.rpc, out.mode);
    try std.testing.expect(out.mode_set);

    const reversed = try parse(&.{ "-p", "--mode", "rpc" });
    try std.testing.expectEqual(Mode.rpc, reversed.mode);
}

test "CLI-MODE --mode text with -p is the print mode, as Pi resolves it" {
    // main.js:93-95 `toPrintOutputMode`: only the json app mode writes JSON;
    // text is the print runner's text output.
    const out = try parse(&.{ "--mode", "text", "-p", "hi" });
    try std.testing.expectEqual(Mode.print, out.mode);
    try std.testing.expect(out.mode_set);
    try std.testing.expectEqualStrings("hi", out.prompt.?);
}

test "CLI-MODE a repeated --mode takes the last value, as Pi does" {
    // cli/args.js:55 `result.mode = mode`: a repeat is not a diagnostic, and the
    // last occurrence wins.
    const twice = try parse(&.{ "--mode", "json", "--mode", "json", "hi" });
    try std.testing.expectEqual(Mode.json, twice.mode);

    const switched = try parse(&.{ "--mode", "json", "--mode", "rpc", "hi" });
    try std.testing.expectEqual(Mode.rpc, switched.mode);

    const back = try parse(&.{ "--mode", "rpc", "--mode", "json", "hi" });
    try std.testing.expectEqual(Mode.json, back.mode);

    // The last value is Pi's `parsed.mode`, and rpc/json still beat the print flag.
    const with_print = try parse(&.{ "-p", "--mode", "json", "--mode", "rpc", "hi" });
    try std.testing.expectEqual(Mode.rpc, with_print.mode);
}

test "CLI-MODE a repeated -p is the print mode, as Pi does" {
    // cli/args.js:146 `result.print = true`: a boolean, so a repeat is not an
    // error. `-p -p hi`: the first -p does not take the second as its message
    // (`:148` drops a token that starts with a dash), so the second takes `hi`.
    const twice = try parse(&.{ "-p", "-p", "hi" });
    try std.testing.expectEqual(Mode.print, twice.mode);
    try std.testing.expectEqualStrings("hi", twice.prompt.?);

    const longs = try parse(&.{ "--print", "--print", "hi" });
    try std.testing.expectEqual(Mode.print, longs.mode);
    try std.testing.expectEqualStrings("hi", longs.prompt.?);

    // With no message at all pz's own MissingPrintPrompt still speaks, not a
    // duplicate-flag error: Pi reads stdin instead of refusing.
    try std.testing.expectError(error.MissingPrintPrompt, parse(&.{ "-p", "-p" }));
}

test "CLI-MODE --print with --mode print keeps the print mode" {
    // `--mode print` is pz's own spelling of Pi's `--mode text`; with the print
    // flag it is still the one print mode, not a duplicate.
    const out = try parse(&.{ "--print", "--mode=print", "hi" });
    try std.testing.expectEqual(Mode.print, out.mode);
    try std.testing.expect(out.mode_set);
    try std.testing.expectEqualStrings("hi", out.prompt.?);
}

test "errors on missing prompt value" {
    try std.testing.expectError(error.MissingPromptValue, parse(&.{ "--print", "--prompt" }));
}

test "errors on duplicate prompt" {
    try std.testing.expectError(error.DuplicatePrompt, parse(&.{ "--print", "--prompt", "a", "--prompt", "b" }));
}

test "tui mode accepts prompt" {
    const out = try parse(&.{ "--tui", "--prompt", "hello" });
    try std.testing.expectEqualStrings("hello", out.prompt.?);
    try std.testing.expect(out.mode == .tui);
}

test "JSON-STDIN -p without a prompt is a Pi profile run that can read stdin" {
    const out = try parse(&.{ "--pi-profile", "/tmp/profile", "-p" });
    try std.testing.expectEqual(Mode.print, out.mode);
    try std.testing.expect(out.prompt == null);
}

test "errors when print mode has no prompt" {
    try std.testing.expectError(error.MissingPrintPrompt, parse(&.{"--print"}));
}

test "CLI-03 an @file argument is the prompt of a print run" {
    // pi reads the content of an `@file` into the message, so a run with
    // only `@file` arguments has a prompt (`cli/file-processor.js`).
    const out = try parse(&.{ "-p", "@notes.txt" });
    try std.testing.expectEqual(@as(usize, 1), out.file_arg_count);
    try std.testing.expectEqualStrings("notes.txt", out.fileArgSlice()[0]);
}

test "CLI-04 the parser names the option it did not know" {
    var detail = Detail{};
    try std.testing.expectError(error.UnknownArg, parseWithDetail(&.{"--not-a-flag"}, &detail));
    try std.testing.expectEqualStrings("--not-a-flag", detail.unknown_arg.?);
}

test "json mode accepts missing prompt for stdin-driven headless use" {
    const out = try parse(&.{"json"});
    try std.testing.expect(out.mode == .json);
    try std.testing.expect(out.prompt == null);
}

test "help bypasses prompt requirement checks" {
    const out = try parse(&.{ "--print", "--help" });
    try std.testing.expect(out.show_help);
    try std.testing.expectEqual(Mode.print, out.mode);
    try std.testing.expect(out.prompt == null);
}

test "upgrade bypasses prompt requirement checks" {
    const out = try parse(&.{ "--print", "--upgrade" });
    try std.testing.expect(out.show_upgrade);
    try std.testing.expectEqual(Mode.print, out.mode);
    try std.testing.expect(out.prompt == null);
}

test "parse allows prompt when mode is not explicitly set" {
    const out = try parse(&.{ "--prompt", "hello" });
    try std.testing.expectEqual(Mode.tui, out.mode);
    try std.testing.expect(out.prompt != null);
    try std.testing.expectEqualStrings("hello", out.prompt.?);
}

test "errors on missing config value" {
    try std.testing.expectError(error.MissingConfigValue, parse(&.{ "--print", "--prompt", "hi", "--config" }));
}

test "errors on duplicate config path" {
    try std.testing.expectError(
        error.DuplicateConfig,
        parse(&.{ "--print", "--prompt", "hi", "--config", "/a", "--config", "/b" }),
    );
}

test "errors on config conflict" {
    try std.testing.expectError(
        error.ConfigConflict,
        parse(&.{ "--print", "--prompt", "hi", "--config", "/a", "--no-config" }),
    );
}

test "parse accepts session control flags" {
    const cont = try parse(&.{"--continue"});
    try std.testing.expect(std.meta.activeTag(cont.session) == .cont);

    const res = try parse(&.{"-r"});
    try std.testing.expect(std.meta.activeTag(res.session) == .resm);

    const sel = try parse(&.{ "--session", "abc123" });
    switch (sel.session) {
        .explicit => |v| try std.testing.expectEqualStrings("abc123", v),
        else => return error.TestUnexpectedResult,
    }

    const no_session = try parse(&.{"--no-session"});
    try std.testing.expect(no_session.no_session);
}

test "errors on session flag conflicts" {
    try std.testing.expectError(error.MissingSessionValue, parse(&.{"--session"}));
    try std.testing.expectError(error.SessionConflict, parse(&.{ "--continue", "--resume" }));
    try std.testing.expectError(error.SessionNoSessionConflict, parse(&.{ "--continue", "--no-session" }));
    try std.testing.expectError(error.DuplicateNoSession, parse(&.{ "--no-session", "--no-session" }));
}

test "parse accepts tool selection flags" {
    const subset = try parse(&.{ "--tools", "read,bash" });
    try std.testing.expectEqual(
        core.tools.builtin.mask_read | core.tools.builtin.mask_bash,
        subset.tool_mask,
    );

    const none = try parse(&.{"--no-tools"});
    try std.testing.expectEqual(@as(u16, 0), none.tool_mask);
}

test "errors on tool selection conflicts and invalid values" {
    try std.testing.expectError(error.MissingToolsValue, parse(&.{"--tools"}));
    try std.testing.expectError(error.InvalidTool, parse(&.{ "--tools", "read,wat" }));
    try std.testing.expectError(error.DuplicateTool, parse(&.{ "--tools", "read,read" }));
    try std.testing.expectError(error.ToolsConflict, parse(&.{ "--no-tools", "--tools", "read" }));
}

test "parse accepts model and provider command overrides" {
    const out = try parse(&.{ "--model", "m-x", "--provider", "p-x", "--session-dir", "/tmp/s", "--provider-cmd", "echo ok" });
    try std.testing.expect(out.model != null);
    try std.testing.expectEqualStrings("m-x", out.model.?);
    try std.testing.expect(out.provider != null);
    try std.testing.expectEqualStrings("p-x", out.provider.?);
    try std.testing.expect(out.session_dir != null);
    try std.testing.expectEqualStrings("/tmp/s", out.session_dir.?);
    try std.testing.expect(out.provider_cmd != null);
    try std.testing.expectEqualStrings("echo ok", out.provider_cmd.?);
}

test "errors on duplicate and missing model or provider command args" {
    try std.testing.expectError(error.MissingModelValue, parse(&.{"--model"}));
    try std.testing.expectError(error.DuplicateModel, parse(&.{ "--model", "a", "--model", "b" }));
    try std.testing.expectError(error.MissingProviderValue, parse(&.{"--provider"}));
    try std.testing.expectError(error.DuplicateProvider, parse(&.{ "--provider", "a", "--provider", "b" }));
    try std.testing.expectError(error.MissingSessionDirValue, parse(&.{"--session-dir"}));
    try std.testing.expectError(error.DuplicateSessionDir, parse(&.{ "--session-dir", "a", "--session-dir", "b" }));
    try std.testing.expectError(error.MissingProviderCmdValue, parse(&.{"--provider-cmd"}));
    try std.testing.expectError(
        error.DuplicateProviderCmd,
        parse(&.{ "--provider-cmd", "a", "--provider-cmd", "b" }),
    );
}

test "parse max-turns flag" {
    const out = try parse(&.{ "--max-turns", "10" });
    try std.testing.expectEqual(@as(u16, 10), out.max_turns);

    const eq = try parse(&.{"--max-turns=5"});
    try std.testing.expectEqual(@as(u16, 5), eq.max_turns);

    try std.testing.expectError(error.MissingMaxTurnsValue, parse(&.{"--max-turns"}));
    try std.testing.expectError(error.InvalidMaxTurns, parse(&.{ "--max-turns", "abc" }));
}

test "parse api-key stores the value without echoing it" {
    const out = try parse(&.{ "--api-key", "sk-secret-value" });
    try std.testing.expectEqualStrings("sk-secret-value", out.api_key.?);

    const eq = try parse(&.{"--api-key=sk-other-value"});
    try std.testing.expectEqualStrings("sk-other-value", eq.api_key.?);

    // Every api-key failure is a named, payload-free error, so no parse path
    // can carry the secret back out in error text.
    try std.testing.expectError(error.MissingApiKeyValue, parse(&.{"--api-key"}));
    try std.testing.expectError(error.MissingApiKeyValue, parse(&.{"--api-key="}));
    try std.testing.expectError(
        error.DuplicateApiKey,
        parse(&.{ "--api-key", "sk-a", "--api-key", "sk-b" }),
    );
}

test "parse list-models with optional search value" {
    const bare = try parse(&.{"--list-models"});
    try std.testing.expect(bare.list_models);
    try std.testing.expect(bare.list_models_search == null);

    const search = try parse(&.{ "--list-models", "sonnet" });
    try std.testing.expect(search.list_models);
    try std.testing.expectEqualStrings("sonnet", search.list_models_search.?);

    const eq = try parse(&.{"--list-models=opus"});
    try std.testing.expectEqualStrings("opus", eq.list_models_search.?);

    const empty = try parse(&.{"--list-models="});
    try std.testing.expect(empty.list_models);
    try std.testing.expect(empty.list_models_search == null);

    // The next flag is never swallowed as a search term.
    const next_flag = try parse(&.{ "--list-models", "--verbose" });
    try std.testing.expect(next_flag.list_models);
    try std.testing.expect(next_flag.list_models_search == null);
    try std.testing.expect(next_flag.verbose);

    // Listing models never needs a prompt.
    const print_mode = try parse(&.{ "--print", "--list-models" });
    try std.testing.expect(print_mode.list_models);
    try std.testing.expect(print_mode.prompt == null);

    try std.testing.expectError(
        error.DuplicateListModels,
        parse(&.{ "--list-models", "--list-models" }),
    );
}

test "parse no-builtin-tools aliases" {
    const long = try parse(&.{"--no-builtin-tools"});
    try std.testing.expect(long.no_builtin_tools);

    const short = try parse(&.{"-nbt"});
    try std.testing.expect(short.no_builtin_tools);

    try std.testing.expectError(
        error.DuplicateNoBuiltinTools,
        parse(&.{ "-nbt", "--no-builtin-tools" }),
    );
    try std.testing.expectError(error.DuplicateNoBuiltinTools, parse(&.{ "-nbt", "-nbt" }));
}

test "parse exclude-tools list narrows the built-in mask" {
    const short = try parse(&.{ "-xt", "bash,grep" });
    try std.testing.expectEqualStrings("bash,grep", short.exclude_tools.?);
    try std.testing.expectEqual(
        core.tools.builtin.mask_bash | core.tools.builtin.mask_grep,
        short.exclude_mask,
    );
    try std.testing.expectEqual(
        core.tools.builtin.mask_all & ~(core.tools.builtin.mask_bash | core.tools.builtin.mask_grep),
        short.effectiveToolMask(),
    );

    const long = try parse(&.{"--exclude-tools=write"});
    try std.testing.expectEqual(core.tools.builtin.mask_write, long.exclude_mask);

    // Exclusion narrows an explicit allowlist rather than conflicting with it.
    const both = try parse(&.{ "--tools", "read,bash", "-xt", "bash" });
    try std.testing.expectEqual(core.tools.builtin.mask_read, both.effectiveToolMask());

    try std.testing.expectError(error.MissingExcludeToolsValue, parse(&.{"-xt"}));
    try std.testing.expectError(error.MissingExcludeToolsValue, parse(&.{"--exclude-tools"}));
    try std.testing.expectError(error.MissingExcludeToolsValue, parse(&.{"--exclude-tools="}));
    try std.testing.expectError(error.InvalidTool, parse(&.{ "-xt", "read,wat" }));
    try std.testing.expectError(error.DuplicateTool, parse(&.{ "-xt", "read,read" }));
    try std.testing.expectError(
        error.DuplicateExcludeTools,
        parse(&.{ "-xt", "read", "--exclude-tools", "bash" }),
    );
}

test "parse tools and no-tools short aliases" {
    const short = try parse(&.{ "-t", "read,write" });
    try std.testing.expectEqual(core.tools.builtin.mask_read | core.tools.builtin.mask_write, short.tool_mask);

    const long = try parse(&.{"--tools=read"});
    try std.testing.expectEqual(core.tools.builtin.mask_read, long.tool_mask);

    const none = try parse(&.{"-nt"});
    try std.testing.expectEqual(@as(u16, 0), none.tool_mask);
    try std.testing.expectEqual(@as(u16, 0), none.effectiveToolMask());

    try std.testing.expectError(error.MissingToolsValue, parse(&.{"-t"}));
    try std.testing.expectError(error.MissingToolsValue, parse(&.{"--tools="}));
    try std.testing.expectError(error.InvalidTool, parse(&.{ "-t", "read,wat" }));
    try std.testing.expectError(error.ToolsConflict, parse(&.{ "-nt", "-t", "read" }));
}

test "parse continue and print short aliases" {
    const cont = try parse(&.{"-c"});
    try std.testing.expect(std.meta.activeTag(cont.session) == .cont);

    // `-p` selects print mode; a following bare token becomes the prompt.
    const print = try parse(&.{ "-p", "hello" });
    try std.testing.expectEqual(Mode.print, print.mode);
    try std.testing.expectEqualStrings("hello", print.prompt.?);

    const long_print = try parse(&.{ "--print", "hi" });
    try std.testing.expectEqualStrings("hi", long_print.prompt.?);

    try std.testing.expectError(error.MissingPrintPrompt, parse(&.{"-p"}));
    // A repeated `-p` is Pi's boolean print flag seen twice, not a duplicate
    // mode (`cli/args.js:145-152`); the CLI-MODE tests cover the resolution.
    const twice = try parse(&.{ "-p", "-p", "hi" });
    try std.testing.expectEqual(Mode.print, twice.mode);
    try std.testing.expectEqualStrings("hi", twice.prompt.?);
}

test "parse extension paths are repeatable and stored only" {
    const one = try parse(&.{ "-e", "ext-a" });
    try std.testing.expectEqual(@as(usize, 1), one.extension_count);
    try std.testing.expectEqualStrings("ext-a", one.extensionSlice()[0]);

    const many = try parse(&.{ "-e", "ext-a", "--extension", "ext-b", "--extension=ext-c" });
    try std.testing.expectEqual(@as(usize, 3), many.extension_count);
    try std.testing.expectEqualStrings("ext-a", many.extensionSlice()[0]);
    try std.testing.expectEqualStrings("ext-b", many.extensionSlice()[1]);
    try std.testing.expectEqualStrings("ext-c", many.extensionSlice()[2]);

    try std.testing.expectError(error.MissingExtensionValue, parse(&.{"-e"}));
    try std.testing.expectError(error.MissingExtensionValue, parse(&.{"--extension"}));
    try std.testing.expectError(error.MissingExtensionValue, parse(&.{"--extension="}));
    try std.testing.expectError(
        error.DuplicateExtension,
        parse(&.{ "-e", "ext-a", "-e", "ext-a" }),
    );
}

test "parse rejects more extensions than the stored capacity" {
    var paths: [max_extensions + 1][8]u8 = undefined;
    var at_cap_argv: [max_extensions * 2][]const u8 = undefined;
    var over_argv: [max_extensions * 2 + 2][]const u8 = undefined;
    for (0..max_extensions + 1) |n| {
        _ = std.fmt.bufPrint(paths[n][0..], "ext-{d}", .{n}) catch unreachable;
    }
    for (0..max_extensions) |n| {
        at_cap_argv[n * 2] = "-e";
        at_cap_argv[n * 2 + 1] = paths[n][0..];
        over_argv[n * 2] = "-e";
        over_argv[n * 2 + 1] = paths[n][0..];
    }
    over_argv[max_extensions * 2] = "-e";
    over_argv[max_extensions * 2 + 1] = paths[max_extensions][0..];

    const at_cap = try parse(&at_cap_argv);
    try std.testing.expectEqual(max_extensions, at_cap.extension_count);

    try std.testing.expectError(error.TooManyExtensions, parse(&over_argv));
}

test "parse no-extensions flag" {
    const off = try parse(&.{"--no-extensions"});
    try std.testing.expect(off.no_extensions);
    try std.testing.expectEqual(@as(usize, 0), off.extension_count);

    try std.testing.expectError(
        error.DuplicateNoExtensions,
        parse(&.{ "--no-extensions", "--no-extensions" }),
    );
    try std.testing.expectError(
        error.ExtensionNoExtensionsConflict,
        parse(&.{ "-e", "ext-a", "--no-extensions" }),
    );
    try std.testing.expectError(
        error.ExtensionNoExtensionsConflict,
        parse(&.{ "--no-extensions", "-e", "ext-a" }),
    );
}

test "parse thinking validates every documented level" {
    const default_thinking = try parse(&.{});
    try std.testing.expectEqual(ThinkingLevel.adaptive, default_thinking.thinking);
    try std.testing.expect(!default_thinking.thinking_set);

    const cases = [_]struct { name: []const u8, level: ThinkingLevel }{
        .{ .name = "off", .level = .off },
        .{ .name = "minimal", .level = .minimal },
        .{ .name = "low", .level = .low },
        .{ .name = "medium", .level = .medium },
        .{ .name = "high", .level = .high },
        .{ .name = "xhigh", .level = .xhigh },
        .{ .name = "max", .level = .max },
    };
    for (cases) |c| {
        const argv = [_][]const u8{ "--thinking", c.name };
        const out = try parse(&argv);
        try std.testing.expect(out.thinking_set);
        try std.testing.expectEqual(c.level, out.thinking);

        var buf: [32]u8 = undefined;
        const eq_argv = [_][]const u8{try std.fmt.bufPrint(buf[0..], "--thinking={s}", .{c.name})};
        const eq = try parse(&eq_argv);
        try std.testing.expectEqual(c.level, eq.thinking);
    }

    try std.testing.expectError(error.MissingThinkingValue, parse(&.{"--thinking"}));
    try std.testing.expectError(error.MissingThinkingValue, parse(&.{"--thinking="}));
    try std.testing.expectError(error.InvalidThinking, parse(&.{ "--thinking", "turbo" }));
}

test "parse model splits provider id and thinking suffix" {
    const plain = try parse(&.{ "--model", "gpt-x" });
    try std.testing.expectEqualStrings("gpt-x", plain.model.?);
    try std.testing.expect(plain.model_thinking == null);

    const scoped = try parse(&.{ "--model", "openai/gpt-x:high" });
    try std.testing.expectEqualStrings("openai/gpt-x", scoped.model.?);
    try std.testing.expectEqual(ThinkingLevel.high, scoped.model_thinking.?);

    const eq = try parse(&.{"--model=anthropic/claude-x:max"});
    try std.testing.expectEqualStrings("anthropic/claude-x", eq.model.?);
    try std.testing.expectEqual(ThinkingLevel.max, eq.model_thinking.?);

    // The split happens at the LAST colon.
    const last_colon = try parse(&.{ "--model", "vendor:region:low" });
    try std.testing.expectEqualStrings("vendor:region", last_colon.model.?);
    try std.testing.expectEqual(ThinkingLevel.low, last_colon.model_thinking.?);

    try std.testing.expectError(error.MissingModelValue, parse(&.{"--model"}));
    try std.testing.expectError(error.MissingModelValue, parse(&.{"--model="}));
    try std.testing.expectError(error.InvalidModelThinking, parse(&.{ "--model", "gpt-x:turbo" }));
    const exact = try parse(&.{ "--model-id", "vendor/flash:0731", "--thinking", "low" });
    try std.testing.expectEqualStrings("vendor/flash:0731", exact.model.?);
    try std.testing.expect(exact.model_thinking == null);
    try std.testing.expectError(error.DuplicateModel, parse(&.{ "--model-id", "a", "--model", "b" }));
    try std.testing.expectError(error.InvalidModelThinking, parse(&.{ "--model", "gpt-x:" }));
    try std.testing.expectError(error.InvalidModel, parse(&.{ "--model", ":high" }));
    try std.testing.expectError(error.DuplicateModel, parse(&.{ "--model", "a", "--model", "b" }));
    try std.testing.expectError(
        error.ModelThinkingConflict,
        parse(&.{ "--thinking", "low", "--model", "gpt-x:high" }),
    );
    try std.testing.expectError(
        error.ModelThinkingConflict,
        parse(&.{ "--model", "gpt-x:high", "--thinking", "low" }),
    );
}

test "parse --file-catalog is a bare flag that never takes a value" {
    try std.testing.expect(!(try parse(&.{})).file_catalog);
    const out = try parse(&.{ "--file-catalog", "--list-models" });
    try std.testing.expect(out.file_catalog);
    try std.testing.expect(out.list_models);
    const msg = try parse(&.{ "--file-catalog", "hello" });
    try std.testing.expect(msg.file_catalog);
    try std.testing.expectEqualStrings("hello", msg.prompt.?);
}

test "parse --offline is a bare flag that never takes a value" {
    try std.testing.expect(!(try parse(&.{})).offline);

    // The next token stays a positional prompt, it is not swallowed as a value.
    const out = try parse(&.{ "--offline", "hello" });
    try std.testing.expect(out.offline);
    try std.testing.expectEqualStrings("hello", out.prompt.?);

    const both = try parse(&.{ "--verbose", "--offline" });
    try std.testing.expect(both.offline);
    try std.testing.expect(both.verbose);
}

fn need(value: ?[]const u8) ![]const u8 {
    return value orelse error.TestUnexpectedResult;
}

test "CA1A a selected Pi profile keeps the raw tool lists and does not check the names against pz's tools" {
    const got = try parse(&.{ "--pi-profile", "C:/profile", "--tools", "read,powershell,web_fetch,nope", "-xt", "bash,whatever" });
    try std.testing.expectEqualStrings("read,powershell,web_fetch,nope", (try need(got.tools_raw)));
    try std.testing.expectEqualStrings("bash,whatever", (try need(got.exclude_tools)));
    try std.testing.expect(got.tools_set);
    // The order of the flags does not matter.
    const reversed = try parse(&.{ "-t", "nope", "-xt", "ghost", "--pi-profile", "C:/profile" });
    try std.testing.expectEqualStrings("nope", (try need(reversed.tools_raw)));
    try std.testing.expectEqualStrings("ghost", (try need(reversed.exclude_tools)));
    // Duplicate flags stay errors.
    try std.testing.expectError(error.DuplicateExcludeTools, parse(&.{ "--pi-profile", "C:/profile", "-xt", "a", "-xt", "b" }));
}

test "CA1A in Pi mode --tools wins over --no-tools in either flag order" {
    // Source-derived, oracle pending: pi-coding-agent/dist/core/sdk.js:141-144 and cli/args.js:94-106.
    const cases = [_][]const []const u8{
        &.{ "--pi-profile", "C:/profile", "-nt", "-t", "read" },
        &.{ "-t", "read", "-nt", "--pi-profile", "C:/profile" },
        &.{ "--no-tools", "--pi-profile", "C:/profile", "--tools", "read" },
        &.{ "--tools", "read", "--no-tools", "--pi-profile", "C:/profile" },
    };
    for (cases) |argv| {
        const got = try parse(argv);
        const summary = try std.fmt.allocPrint(std.testing.allocator, "tools={s}; no_tools={}; tools_set={}", .{ try need(got.tools_raw), got.no_tools, got.tools_set });
        defer std.testing.allocator.free(summary);
        try (@import("ohsnap"){}).snap(@src(),
            \\[]u8
            \\  "tools=read; no_tools=false; tools_set=true"
        ).expectEqual(summary);
    }
}

test "CA1A native mode still rejects --tools with --no-tools in either order" {
    try std.testing.expectError(error.ToolsConflict, parse(&.{ "-nt", "-t", "read" }));
    try std.testing.expectError(error.ToolsConflict, parse(&.{ "--tools", "read", "--no-tools" }));
}

/// The Pi profile's first diagnostic, for the tests below.
fn piDiag(out: *const Parsed, at: usize) ![]const u8 {
    const list = out.piDiagnostics();
    if (at >= list.len) return error.TestUnexpectedResult;
    return list[at].text();
}

test "pi 1.4.0 args: --mode reports Pi's diagnostics instead of pz's errors" {
    // cli/args.js:41-56:
    //     "--mode requires text, json, rpc"
    //     `Invalid mode "${mode}". Valid values: text, json, rpc`
    // A flag where the value belongs is not consumed: the next token is read as a flag.
    const flag_in_place = try parse(&.{ "--pi-profile", "P", "--mode", "--print", "go" });
    try std.testing.expectEqualStrings("--mode requires text, json, rpc", try piDiag(&flag_in_place, 0));
    try std.testing.expectEqual(Mode.print, flag_in_place.mode);
    try std.testing.expectEqual(@as(usize, 1), flag_in_place.pi_diagnostic_count);

    const at_end = try parse(&.{ "--pi-profile", "P", "--print", "go", "--mode" });
    try std.testing.expectEqualStrings("--mode requires text, json, rpc", try piDiag(&at_end, 0));
    try std.testing.expectEqual(Mode.print, at_end.mode);

    const invalid = try parse(&.{ "--pi-profile", "P", "--mode", "hologram", "--print", "go" });
    try std.testing.expectEqualStrings("Invalid mode \"hologram\". Valid values: text, json, rpc", try piDiag(&invalid, 0));
    try std.testing.expectEqual(Mode.print, invalid.mode);

    // The three names Pi takes are taken, and the parse keeps going.
    for ([_]struct { raw: []const u8, want: Mode }{
        .{ .raw = "text", .want = .print },
        .{ .raw = "json", .want = .json },
        .{ .raw = "rpc", .want = .rpc },
    }) |case| {
        const ok = try parse(&.{ "--pi-profile", "P", "--mode", case.raw, "go" });
        try std.testing.expectEqual(@as(usize, 0), ok.pi_diagnostic_count);
        try std.testing.expectEqual(case.want, ok.mode);
    }

    // A native run validates the mode with Pi's text as well (P-56: "the --mode branch
    // validate text|json|rpc for every run, not only Pi ones").
    const native = try parse(&.{ "--mode", "hologram" });
    try std.testing.expectEqualStrings("Invalid mode \"hologram\". Valid values: text, json, rpc", try piDiag(&native, 0));
    // `--print` is not swallowed as the `--mode` value: it is read as the mode flag it is, so
    // the run needs the prompt every explicit print mode of pz needs. That rule is pz's own
    // and P-56 did not touch it (decision D-4 keeps the native refusal), so the diagnostic is
    // the run's only complaint once a prompt is there.
    const native_missing = try parse(&.{ "--mode", "--print", "go" });
    try std.testing.expectEqualStrings("--mode requires text, json, rpc", try piDiag(&native_missing, 0));
    try std.testing.expectEqual(Mode.print, native_missing.mode);
    try std.testing.expectEqualStrings("go", native_missing.prompt.?);
    // Without the prompt the same command line is a native print run with no prompt, which
    // pz refuses before the diagnostic is reported (`errors when print mode has no prompt`).
    try std.testing.expectError(error.MissingPrintPrompt, parse(&.{ "--mode", "--print" }));
}

test "pi 1.4.0 args: --tui-mode reports Pi's diagnostics" {
    // cli/args.js:213-226: "--tui-mode requires regular or fullscreen", and
    // `Invalid TUI mode "${mode}". Valid values: regular, fullscreen`.
    const missing = try parse(&.{ "--pi-profile", "P", "--tui-mode" });
    try std.testing.expectEqualStrings("--tui-mode requires regular or fullscreen", try piDiag(&missing, 0));
    const invalid = try parse(&.{ "--pi-profile", "P", "--tui-mode", "hologram" });
    try std.testing.expectEqualStrings("Invalid TUI mode \"hologram\". Valid values: regular, fullscreen", try piDiag(&invalid, 0));
    const ok = try parse(&.{ "--pi-profile", "P", "--tui-mode", "regular" });
    try std.testing.expectEqual(@as(usize, 0), ok.pi_diagnostic_count);
    try std.testing.expectEqual(TuiMode.regular, ok.tui_mode.?);
    // A native run keeps pz's own error.
    try std.testing.expectError(error.InvalidTuiMode, parse(&.{ "--tui-mode", "hologram" }));
}

test "pi 1.4.0 --tui-mode default is fullscreen" {
    // v1.4.0 `core/settings-defaults.js:61` (`tuiMode: "fullscreen"`) and `cli/args.js:333`
    // ("TUI mode: fullscreen (default) or regular"). v0.85.1 defaulted to `regular`.
    // The flag has no value until it is given: the default is resolved where the
    // settings are read (IR-8, owner decision D-13), so that a Pi-profile run can
    // take `tuiMode` from `settings.json` without the command line saying anything.
    const plain = try parse(&.{});
    try std.testing.expectEqual(@as(?TuiMode, null), plain.tui_mode);
    const explicit = try parse(&.{ "--tui-mode", "regular" });
    try std.testing.expectEqual(TuiMode.regular, explicit.tui_mode.?);
}

test "pi 1.4.0 args: --tools diagnostics name the flag and quote getToolListError" {
    // cli/args.js:114-126 pushes `${arg}: ${error}` with the flag as typed, and
    // core/settings-manager.js:45-55 supplies the two texts.
    const mixed = try parse(&.{ "--pi-profile", "P", "--tools", "read,+bash" });
    try std.testing.expectEqualStrings("--tools: tool names cannot be mixed with +name or -name entries", try piDiag(&mixed, 0));
    // The list is stored as given, so the selection can read it.
    try std.testing.expectEqualStrings("read,+bash", try need(mixed.tools_raw));

    const short = try parse(&.{ "--pi-profile", "P", "-t", "read,+bash" });
    try std.testing.expectEqualStrings("-t: tool names cannot be mixed with +name or -name entries", try piDiag(&short, 0));
    try std.testing.expectEqualStrings("-t", try need(short.tools_arg));

    // A modifier list is checked for patterns only when every entry is a modifier
    // (settings-manager.js:48-53).
    const pattern = try parse(&.{ "--pi-profile", "P", "--tools", "+mcp__*,-read" });
    try std.testing.expectEqualStrings("--tools: +name and -name entries take exact tool names, not patterns: +mcp__*", try piDiag(&pattern, 0));

    // A valid list - plain names with patterns, or only modifiers - has no diagnostic.
    for ([_][]const u8{ "read,powershell,web_fetch,nope", "read,*_fetch", "+codemode,-write", "read" }) |list| {
        const ok = try parse(&.{ "--pi-profile", "P", "--tools", list });
        try std.testing.expectEqual(@as(usize, 0), ok.pi_diagnostic_count);
    }
    // `--exclude-tools` takes patterns and is never validated.
    const excluded = try parse(&.{ "--pi-profile", "P", "-xt", "mcp__radius__*,todo_*" });
    try std.testing.expectEqual(@as(usize, 0), excluded.pi_diagnostic_count);

    // A native run keeps pz's own errors.
    try std.testing.expectError(error.InvalidTool, parse(&.{ "--tools", "read,+bash" }));
}

test "pi 1.4.0 args: --models drops empty patterns in a Pi profile" {
    // cli/args.js:102-106: `.split(",").map(trim).filter(pattern => pattern.length > 0)` - a list
    // with no pattern left is an empty scope (`main.js:661-663`), not a usage error.
    for ([_][]const u8{ ",", "", " , ", ",," }) |list| {
        const ok = try parse(&.{ "--pi-profile", "P", "--models", list });
        try std.testing.expectEqual(@as(usize, 0), ok.pi_diagnostic_count);
        try std.testing.expectEqualStrings(list, try need(ok.models));
    }
    // P-56 gave the `--models` scope Pi's rule in every run: a list with no pattern left is
    // an empty scope there too, not a usage error. What a native run keeps is pz's pattern
    // language for the patterns that are left (`error.EmptyPattern` above).
    const native_scope = try parse(&.{ "--models", "," });
    try std.testing.expectEqualStrings(",", try need(native_scope.models));
    try std.testing.expectEqual(@as(usize, 0), native_scope.pi_diagnostic_count);
    const native_empty = try parse(&.{ "--models", "" });
    try std.testing.expectEqualStrings("", try need(native_empty.models));
    // A `--models` with no value at all stays pz's error: there is no list to read.
    try std.testing.expectError(error.MissingModelsValue, parse(&.{ "--models" }));
}

test "pi 1.4.0 args: --thinking reports Pi's warning instead of pz's error" {
    // cli/args.js:133-143: a value that is not a level is a `warning` diagnostic - `main.js:69-73`
    // prints `Warning: <message>` - and `result.thinking` keeps what it had.
    const warned = try parse(&.{ "--pi-profile", "P", "--thinking", "bogus" });
    try std.testing.expectEqual(@as(usize, 1), warned.pi_diagnostic_count);
    const diagnostic = &warned.pi_diagnostics[0];
    try std.testing.expect(diagnostic.isWarning());
    try std.testing.expectEqualStrings(
        "Invalid thinking level \"bogus\". Valid values: off, minimal, low, medium, high, xhigh, max",
        diagnostic.text(),
    );
    try std.testing.expect(!warned.thinking_set);
    const bare = try parse(&.{ "--pi-profile", "P" });
    try std.testing.expectEqual(bare.thinking, warned.thinking);

    // A native run keeps pz's own refusal, and an error diagnostic still reads as one.
    try std.testing.expectError(error.InvalidThinking, parse(&.{ "--thinking", "bogus" }));
    const mode_error = try parse(&.{ "--pi-profile", "P", "--mode", "hologram" });
    try std.testing.expect(!mode_error.pi_diagnostics[0].isWarning());
}

test "pi 1.4.0 args: --no-mcp is accepted, as Pi's own switch" {
    // cli/args.js:163-165: `else if (arg === "--no-mcp") { result.noMcp = true; }`
    const native = try parse(&.{"--no-mcp"});
    try std.testing.expect(native.no_mcp);
    const selected = try parse(&.{ "--pi-profile", "P", "--no-mcp", "--print", "go" });
    try std.testing.expect(selected.no_mcp);
    try std.testing.expectEqual(@as(usize, 0), selected.pi_diagnostic_count);
    // Repeating it is not an error in Pi either.
    const twice = try parse(&.{ "--no-mcp", "--no-mcp" });
    try std.testing.expect(twice.no_mcp);
}

test "P27 --worktree names the worktree the run starts in" {
    // P27 (`pi-worktree` 1.3.3): the package's flag, in both spellings Pi's
    // own value flags accept.
    const plain = try parse(&.{ "--worktree", "feat-1" });
    try std.testing.expectEqualStrings("feat-1", plain.worktree.?);
    const joined = try parse(&.{"--worktree=feat-1"});
    try std.testing.expectEqualStrings("feat-1", joined.worktree.?);
    // A Pi-profile run parses the same flag: it is pz's own, so the profile's
    // rule set does not turn it into a diagnostic.
    const selected = try parse(&.{ "--pi-profile", "P", "--worktree", "feat-1", "--print", "go" });
    try std.testing.expectEqualStrings("feat-1", selected.worktree.?);
    try std.testing.expectEqual(@as(usize, 0), selected.pi_diagnostic_count);
    // A value flag needs a value, and a second one is a usage error. A value
    // that only looks like a flag (`--worktree --print`) is the value, the way
    // every pz value flag reads it; the name rule refuses it at use.
    try std.testing.expectError(error.MissingWorktreeValue, parse(&.{"--worktree"}));
    try std.testing.expectError(error.MissingWorktreeValue, parse(&.{"--worktree="}));
    try std.testing.expectError(error.DuplicateWorktree, parse(&.{ "--worktree", "a", "--worktree", "b" }));
    // After `--` it is a message, not the flag.
    const message = try parse(&.{ "--", "--worktree" });
    try std.testing.expectEqual(@as(?[]const u8, null), message.worktree);
    try std.testing.expectEqual(@as(usize, 1), message.post_arg_count);
}

test "P18 the --preset flag names the model preset the run starts on" {
    // P18 (`pi-spark` 0.23.1): the package's flag, registered when the
    // extension loads (`src/features/presets/index.ts:12-15`).
    const plain = try parse(&.{ "--preset", "deepseek" });
    try std.testing.expectEqualStrings("deepseek", plain.preset.?);
    const joined = try parse(&.{"--preset=deepseek"});
    try std.testing.expectEqualStrings("deepseek", joined.preset.?);
    // A Pi-profile run parses the same flag: it is pz's own, so the profile's
    // rule set does not turn it into a diagnostic.
    const selected = try parse(&.{ "--pi-profile", "P", "--preset", "deepseek", "--print", "go" });
    try std.testing.expectEqualStrings("deepseek", selected.preset.?);
    try std.testing.expectEqual(@as(usize, 0), selected.pi_diagnostic_count);
    // A value flag needs a value, and a second one is a usage error.
    try std.testing.expectError(error.MissingPresetValue, parse(&.{"--preset"}));
    try std.testing.expectError(error.MissingPresetValue, parse(&.{"--preset="}));
    try std.testing.expectError(error.DuplicatePreset, parse(&.{ "--preset", "a", "--preset", "b" }));
    // After `--` it is a message, not the flag.
    const message = try parse(&.{ "--", "--preset" });
    try std.testing.expectEqual(@as(?[]const u8, null), message.preset);
    try std.testing.expectEqual(@as(usize, 1), message.post_arg_count);
}

test "CA1A native tool conflicts cannot escape through a subcommand" {
    const subcommands = [_][]const u8{ "auth", "update", "mcp", "session", "install", "remove", "uninstall", "list", "config" };
    for (subcommands) |subcommand| {
        try std.testing.expectError(error.ToolsConflict, parse(&.{ "-nt", "-t", "read", subcommand }));
        try std.testing.expectError(error.ToolsConflict, parse(&.{ "--tools", "read", "--no-tools", subcommand }));
    }
}

test "CA1A native tool conflicts retain precedence over a later argument error" {
    try std.testing.expectError(error.ToolsConflict, parse(&.{ "-nt", "-t", "read", "--unknown" }));
    try std.testing.expectError(error.ToolsConflict, parse(&.{ "-t", "read", "-nt", "--model" }));
    try std.testing.expectError(error.UnknownArg, parse(&.{ "--pi-profile", "/profile", "-nt", "-t", "read", "--unknown" }));
}

test "CA1A without a profile --tools still means pz's tools and rejects other names" {
    const got = try parse(&.{ "--tools", "read,write" });
    try std.testing.expectEqualStrings("read,write", (try need(got.tools_raw)));
    try std.testing.expectEqual(core.tools.builtin.mask_read | core.tools.builtin.mask_write, got.tool_mask);
    try std.testing.expectError(error.InvalidTool, parse(&.{ "--tools", "read,powershell" }));
    try std.testing.expectError(error.InvalidTool, parse(&.{ "-xt", "web_fetch" }));
    // A bad name is still reported when the command line also asks for help.
    try std.testing.expectError(error.InvalidTool, parse(&.{ "--tools", "wat", "--help" }));
    const excluded = try parse(&.{ "-xt", "write" });
    try std.testing.expectEqual(core.tools.builtin.mask_write, excluded.exclude_mask);
}

const pi_tab = struct {
    fn run(argv: []const []const u8) []const u8 {
        const S = struct {
            var buf: [512]u8 = undefined;
        };
        var a: [16][]const u8 = undefined;
        a[0] = "--pi-profile";
        a[1] = "p";
        for (argv, 0..) |t, i| a[2 + i] = t;
        const full = a[0 .. 2 + argv.len];
        const parsed = parse(full) catch |err| return std.fmt.bufPrint(&S.buf, "parse:{s}", .{@errorName(err)}) catch "overflow";
        validateSessionFlags(&parsed) catch |err| {
            var text_buf: [256]u8 = undefined;
            const text = piSessionConflictText(&text_buf, &parsed) orelse "-";
            return std.fmt.bufPrint(&S.buf, "refused:{s}:{s}", .{ @errorName(err), text }) catch "overflow";
        };
        const src: []const u8 = switch (parsed.session) {
            .auto => "auto",
            .cont => "continue",
            .resm => "resume",
            .explicit => |v| v,
        };
        return std.fmt.bufPrint(&S.buf, "{s} no_session={}", .{ src, parsed.no_session }) catch "overflow";
    }
};

test "C06 Pi-profile session flag precedence follows main.js createSessionManager" {
    // main.js: noSession :280, fork :285, session :299, resume :320, continue :335, sessionId :340;
    // validateForkFlags :224-236 and validateSessionIdFlags :238-257 refuse the pairs;
    // cli/args.js:80 stores the last --session.
    const cases = [_]struct { argv: []const []const u8, want: []const u8 }{
        .{ .argv = &.{ "--continue", "--session", "a" }, .want = "a no_session=false" },
        .{ .argv = &.{ "--session", "a", "--resume" }, .want = "a no_session=false" },
        .{ .argv = &.{ "--continue", "--resume" }, .want = "resume no_session=false" },
        .{ .argv = &.{ "--resume", "--continue" }, .want = "resume no_session=false" },
        .{ .argv = &.{ "--session", "a", "--session", "b" }, .want = "b no_session=false" },
        .{ .argv = &.{ "--continue", "--continue" }, .want = "continue no_session=false" },
        .{ .argv = &.{ "--session", "a", "--no-session" }, .want = "a no_session=true" },
        .{ .argv = &.{ "--no-session", "--continue" }, .want = "continue no_session=true" },
        .{ .argv = &.{ "--no-session", "--no-session" }, .want = "auto no_session=true" },
        .{ .argv = &.{ "--session-id", "abc", "--no-session" }, .want = "auto no_session=true" },
        .{ .argv = &.{ "--fork", "x", "--session", "a", "--continue" }, .want = "refused:ForkSessionConflict:Error: --fork cannot be combined with --session, --continue\n" },
        .{ .argv = &.{ "--fork", "x", "--no-session" }, .want = "refused:ForkSessionConflict:Error: --fork cannot be combined with --no-session\n" },
        .{ .argv = &.{ "--fork", "x", "--resume", "--no-session" }, .want = "refused:ForkSessionConflict:Error: --fork cannot be combined with --resume, --no-session\n" },
        .{ .argv = &.{ "--session-id", "abc", "--continue", "--resume" }, .want = "refused:SessionIdConflict:Error: --session-id cannot be combined with --continue, --resume\n" },
        .{ .argv = &.{ "--session-id", "abc", "--session", "a" }, .want = "refused:SessionIdConflict:Error: --session-id cannot be combined with --session\n" },
    };
    for (cases) |c| {
        const got = pi_tab.run(c.argv);
        std.testing.expectEqualStrings(c.want, got) catch |err| {
            std.debug.print("argv:", .{});
            for (c.argv) |t| std.debug.print(" {s}", .{t});
            std.debug.print("\n", .{});
            return err;
        };
    }
}

test "C06 native session flag pairs are still refused" {
    try std.testing.expectError(error.SessionConflict, parse(&.{ "--continue", "--session", "a" }));
    try std.testing.expectError(error.SessionNoSessionConflict, parse(&.{ "--session", "a", "--no-session" }));
    try std.testing.expectError(error.SessionNoSessionConflict, parse(&.{ "--no-session", "--continue" }));
    try std.testing.expectError(error.DuplicateSession, parse(&.{ "--continue", "--continue" }));
}
