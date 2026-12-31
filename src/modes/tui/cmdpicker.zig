//! Slash-command picker with prefix and fuzzy matching.

const std = @import("std");
const frame_mod = @import("frame.zig");
const theme_mod = @import("theme.zig");
const fuzzy_mod = @import("fuzzy.zig");
const wcwidth_mod = @import("wcwidth.zig");
const locale_order = @import("../../core/locale_order.zig");
/// P20 part B: the nineteen `pi-subagents` commands. The picker takes their
/// names, descriptions and usage hints from the one module that answers them,
/// so a row and the handler cannot drift apart.
const subagents_cmds = @import("../../app/subagents_cmds.zig");
/// Row P09: the owner's `provider-hub.ts` and its two `hub-*` commands.
const hub_activity = @import("../../app/hub_activity.zig");
/// Row P21: the five `pi-advisor-flow` command descriptions, from the module
/// that answers them, so a picker row and the handler cannot drift apart.
const advisor_cmds = @import("../../app/advisor.zig");
/// P17: the four `pi-blackhole` commands. The picker takes their names and
/// descriptions from the module that answers them, so a row and the handler
/// cannot drift apart.
pub const blackhole_cmd = @import("../../app/blackhole.zig");
/// P23 part B: the four `pi-web-access` commands, from the module that
/// answers them.
const web_access_cmds = @import("../../app/web_access_cmds.zig");

const Frame = frame_mod.Frame;
const Style = frame_mod.Style;

pub const Cmd = struct {
    name: []const u8,
    desc: []const u8,
    /// Pi's `argumentHint`: the placeholder of the argument the command takes
    /// (`<provider/model>`, `<description>`, ...). One field, because the hint
    /// is one thing: the picker shows it in front of the description, joined
    /// with " — ", the way pi does.
    hint: []const u8 = "",
    /// A command the `pi-worktree` package registers (P27): a Pi-profile run
    /// lists it only when that profile installs the package, a native run
    /// always has it.
    worktree: bool = false,
    /// A command the `pi-subagents` package registers (P20 part B): listed only
    /// when the profile loads that package.
    subagents: bool = false,
    /// The command the `pi-simplify` package registers (P25): a Pi-profile run
    /// lists it only when that profile installs the package, and no native run
    /// has it.
    simplify: bool = false,
    /// The commands the owner's `provider-hub.ts` registers (P09): a
    /// Pi-profile run lists them only when that profile loads the extension.
    hub: bool = false,
    /// The command the owner's `pi-files-widget-overlay` 0.6.2 package registers
    /// (P19): `/readfiles` exists only while the profile loads the package.
    files: bool = false,
    /// A command the `pi-advisor-flow` package registers (P21): listed only
    /// when the profile loads that package.
    advisor: bool = false,
    /// A command the `pi-blackhole` package registers (P17): one of
    /// `blackhole`, `blackhole-memory`, `blackhole-recall`, `blackhole-export`.
    /// A Pi-profile run lists them only when the profile loads the package.
    blackhole: bool = false,
    /// The command the `pi-spark` package registers (P18): a Pi-profile run
    /// lists it only when that profile installs the package and defines a
    /// preset, and no native run has it.
    spark: bool = false,
    /// A command the `pi-web-access` package registers (P23 part B): listed
    /// only when the profile loads that package.
    web: bool = false,
};

/// A picker row's description. pi joins the argument hint and the description
/// with " — " (`CombinedAutocompleteProvider.getSuggestions`); with no hint the
/// description stands alone. `buf` backs the joined text.
pub fn describe(cmd: Cmd, buf: []u8) []const u8 {
    if (cmd.hint.len == 0) return cmd.desc;
    if (cmd.desc.len == 0) return cmd.hint;
    return std.fmt.bufPrint(buf, "{s} — {s}", .{ cmd.hint, cmd.desc }) catch cmd.desc;
}

/// One row of the `/model` picker: a provider plus one of its model ids.
/// Supplied by the caller (built-ins and models.json custom entries alike),
/// so the picker never has to know where a model list comes from.
pub const ModelEntry = struct {
    provider: []const u8,
    id: []const u8,
};

/// The four descriptions `pi-worktree@1.3.3` registers, verbatim
/// (`.pi-ref/packages/pi-worktree@1.3.3/extensions/worktree.ts:436`, `:466`,
/// `:471`, `:476`). Pi shows a command's `description` in its slash menu, so
/// these are model-facing text, not pz's own.
pub const worktree_desc = "Git worktree management. Usage: /worktree [name], /worktree create [name], /worktree destroy <name>, /worktree list";
pub const worktree_create_desc = "Create a new git worktree (shortcut for /worktree create)";
pub const worktree_destroy_desc = "Destroy a git worktree (shortcut for /worktree destroy)";
pub const worktree_list_desc = "List all git worktrees (shortcut for /worktree list)";

/// The description `pi-simplify@0.2.3` registers for its one command, verbatim
/// (`.pi-ref/packages/pi-simplify@0.2.3/src/index.ts:9-10`). The package calls
/// `pi.registerCommand` with a description and no `argumentHint`, so Pi shows
/// the description alone; its usage (`--staged`, `--ref=<ref>`, file paths,
/// `README.md`) is not a hint Pi would render, and pz does not invent one.
pub const simplify_desc = "Review recently changed code for clarity, consistency, and maintainability improvements";

/// The description `pi-files-widget-overlay@0.6.2` registers for `/readfiles`,
/// verbatim (`src/index.ts:119-121`). The package passes no `argumentHint`, so
/// Pi shows the description alone; `/readfiles <path>` is the usage the
/// description itself names.
pub const readfiles_desc = "Open file browser as a floating overlay (optional: /readfiles <path> to start outside the current directory)";
/// The description `pi-spark@0.23.1` registers for its one command, verbatim
/// (`.pi-ref/packages/pi-spark@0.23.1/src/features/presets/index.ts:30`). Pi
/// shows a command's `description` in its slash menu, so this is model-facing
/// text, not pz's.
pub const spark_preset_desc = "Switch model preset";

/// `/startup`: pz's own command, in both pickers.
pub const goal_desc = "Keep working until a goal is reached";
pub const private_desc = "Keep the session on private models";
const goal_hint = "[text | pause | resume | edit | clear]";
pub const startup_desc = "Show the full startup help and loaded resources";

// These names are fallbacks after installed prompts and skills. Pi's empty
// menu keeps its own ordering. A typed prefix can discover the local names.
const session_aliases = [_]Cmd{
    .{ .name = "context", .desc = "Estimate active context and remaining tokens" },
    .{ .name = "rename", .hint = "<name>", .desc = "Rename this session" },
    .{ .name = "status", .desc = "Provider, model and session stats" },
};

// Keep short searches such as /co and /re in the built-in command list.
const min_alias_prefix = 3;

pub fn completions(prefix: []const u8) []const Cmd {
    return if (prefix.len >= min_alias_prefix) &native_all_cmds else &cmds;
}

pub const cmds = [_]Cmd{
    .{ .name = "changelog", .desc = "What's new" },
    .{ .name = "clear", .desc = "Clear transcript" },
    .{ .name = "compact", .desc = "Compact session" },
    .{ .name = "copy", .desc = "Copy last response" },
    .{ .name = "cost", .desc = "Show token costs" },
    .{ .name = "exit", .desc = "Exit" },
    .{ .name = "export", .desc = "Export to HTML" },
    .{ .name = "fork", .desc = "Fork session" },
    .{ .name = "help", .desc = "Show commands" },
    .{ .name = "hotkeys", .desc = "Keyboard shortcuts" },
    .{ .name = "login", .desc = "Login (OAuth)" },
    .{ .name = "logout", .desc = "Logout" },
    .{ .name = "mcp", .desc = "Show MCP servers and tools" },
    .{ .name = "keys", .desc = "Edit keyboard shortcuts" },
    .{ .name = "image", .hint = "<path>", .desc = "Preview a local image" },
    .{ .name = "model", .desc = "Set model" },
    .{ .name = "name", .desc = "Name session" },
    .{ .name = "new", .desc = "New session" },
    .{ .name = "provider", .desc = "Set/show provider" },
    .{ .name = "quit", .desc = "Exit" },
    .{ .name = "reload", .desc = "Reload context and skills" },
    .{ .name = "resume", .desc = "Resume session" },
    .{ .name = "scoped-models", .desc = "Edit Ctrl+P model cycle set" },
    .{ .name = "session", .desc = "Session info" },
    .{ .name = "sessions", .desc = "List sessions" },
    .{ .name = "settings", .hint = "[search]", .desc = "Open settings" },
    .{ .name = "share", .desc = "Share session via a Radius artifact or a GitHub gist" },
    .{ .name = "startup", .desc = startup_desc },
    .{ .name = "goal", .hint = goal_hint, .desc = goal_desc },
    .{ .name = "private", .hint = "[on | off | status]", .desc = private_desc },
    .{ .name = "thinking", .desc = "Set thinking level" },
    .{ .name = "tools", .desc = "Set/show tools" },
    .{ .name = "tree", .desc = "Session tree" },
    .{ .name = "undo", .desc = "Undo the last user turn (usage: /undo [n])" },
    .{ .name = "upgrade", .desc = "Self-update" },
    .{ .name = "voice", .desc = "Voice models, playback and dictation (/voice key)" },
    // P27: the four commands of the owner's `pi-worktree` 1.3.3 package. A
    // native run always has them (a Pi-profile run has them only when its
    // profile installs the package, see `pi_cmds`).
    .{ .name = "worktree", .hint = "[name]", .desc = worktree_desc },
    .{ .name = "worktree-create", .hint = "[name]", .desc = worktree_create_desc },
    .{ .name = "worktree-destroy", .hint = "<name>", .desc = worktree_destroy_desc },
    .{ .name = "worktree-list", .desc = worktree_list_desc },
    .{ .name = "bg", .desc = "Background jobs" },
    // pi 1.4.0 (F.4) added `/bug`. The command surface only: pz has no upload
    // endpoint, so the command prints the report it would carry.
    .{ .name = "bug", .hint = "<description>", .desc = "Report a bug to the Pi developers" },
};

const native_all_cmds = cmds ++ session_aliases;

/// Max visible rows in the dropdown (pi uses 5).
pub const max_vis: u8 = 5;

/// pi's `SLASH_COMMAND_SELECT_LIST_LAYOUT`: the name column is the widest label
/// plus a two-space gap, clamped to this range; the description follows.
const pi_min_primary: usize = 12;
const pi_max_primary: usize = 32;
const pi_primary_gap: usize = 2;
/// pi only draws a description when more than this many columns are left.
const pi_min_desc: usize = 10;

/// pi's `SelectList` empty state (select-list.js:41): the line a list with no
/// row draws instead of its rows.
const pi_no_match_text = "  No matching commands";

/// pi 1.4.0's slash commands: `BUILTIN_SLASH_COMMANDS` in its own order, then
/// the two commands its built-in extensions register (`llama`, `mcp`). The
/// Pi-profile picker lists exactly these, in exactly this order.
pub const pi_cmds = [_]Cmd{
    .{ .name = "settings", .hint = "[search]", .desc = "Open settings" },
    .{ .name = "model", .hint = "<provider/model>", .desc = "Select model (opens selector UI)" },
    .{ .name = "tree", .desc = "Navigate session tree (switch branches)" },
    .{ .name = "thinking", .hint = "<level>", .desc = "Set thinking level" },
    .{ .name = "scoped-models", .desc = "Enable/disable models for Ctrl+P cycling" },
    .{ .name = "export", .desc = "Export session (HTML default, or specify path: .html/.jsonl)" },
    .{ .name = "import", .hint = "<path.jsonl>", .desc = "Import a session from a local JSONL file" },
    .{ .name = "share", .desc = "Share session via a Radius artifact or a GitHub gist" },
    .{ .name = "bug", .hint = "<description>", .desc = "Report a bug to the Pi developers" },
    .{ .name = "copy", .desc = "Copy last agent message to clipboard" },
    .{ .name = "name", .desc = "Set session display name" },
    .{ .name = "session", .desc = "Show session info and stats" },
    .{ .name = "changelog", .desc = "Show changelog entries" },
    .{ .name = "hotkeys", .desc = "Show all keyboard shortcuts" },
    .{ .name = "fork", .desc = "Create a new fork from a previous user message" },
    .{ .name = "clone", .desc = "Duplicate the current session at the current position" },
    .{ .name = "trust", .desc = "Show project trust options for this run" },
    .{ .name = "login", .hint = "<provider>", .desc = "Configure provider authentication" },
    .{ .name = "logout", .desc = "Remove provider authentication" },
    .{ .name = "new", .desc = "Start a new session" },
    .{ .name = "compact", .desc = "Manually compact the session context" },
    .{ .name = "resume", .desc = "Resume a different session" },
    .{ .name = "reload", .desc = "Reload keybindings, extensions, skills, prompts, themes, and context files" },
    .{ .name = "quit", .desc = "Quit pi" },
    .{ .name = "llama", .desc = "Show how to use local llama.cpp models" },
    .{ .name = "mcp", .desc = "Show MCP servers and tools" },
    .{ .name = "keys", .desc = "Edit keyboard shortcuts" },
    .{ .name = "image", .hint = "<path>", .desc = "Preview a local image" },
    // pz's own: the full startup help and loaded resources the summary
    // startup condenses into a few lines.
    .{ .name = "startup", .desc = startup_desc },
    .{ .name = "goal", .hint = goal_hint, .desc = goal_desc },
    .{ .name = "private", .hint = "[on | off | status]", .desc = private_desc },
    .{ .name = "voice", .desc = "Voice models, playback and dictation (/voice key)" },
    // P19: the one command of the owner's `pi-files-widget-overlay` 0.6.2
    // package. Like the other extension rows it comes after pi's own and only
    // while the profile loads the package. It sits before the worktree rows so
    // those tests that name the last worktree/subagents row keep their order.
    .{ .name = "readfiles", .desc = readfiles_desc, .files = true },
    // The owner's `pi-worktree` 1.3.3 (row P27): an extension's commands, so
    // they come after pi's own and only when the profile installs the package.
    // The descriptions are the package's; Pi has no `argumentHint` for an
    // extension command, so `[name]` and `<name>` are the package's own usage
    // syntax (`extensions/worktree.ts:436`, `:466`, `:471`), not an invention.
    .{ .name = "worktree", .hint = "[name]", .desc = worktree_desc, .worktree = true },
    .{ .name = "worktree-create", .hint = "[name]", .desc = worktree_create_desc, .worktree = true },
    .{ .name = "worktree-destroy", .hint = "<name>", .desc = worktree_destroy_desc, .worktree = true },
    .{ .name = "worktree-list", .desc = worktree_list_desc, .worktree = true },
    // P20 part B: the nineteen commands of the owner's `pi-subagents` 0.73.1
    // package. Like the worktree rows these are an extension's commands, so
    // they come after pi's own and only while the profile loads the package.
    // The descriptions are the package's (`slash-commands.js:593-1004`,
    // `prompt-workflows.js:236`, `register-main.js:381`); pi has no
    // `argumentHint` for an extension command, so a hint is the usage syntax
    // the package's own handler prints.
    .{ .name = "subagents", .hint = subagents_cmds.argumentHint(.subagents), .desc = subagents_cmds.description(.subagents), .subagents = true },
    .{ .name = "run", .hint = subagents_cmds.argumentHint(.run), .desc = subagents_cmds.description(.run), .subagents = true },
    .{ .name = "subagent-cost", .desc = subagents_cmds.description(.subagent_cost), .subagents = true },
    .{ .name = "subagents-doctor", .desc = subagents_cmds.description(.subagents_doctor), .subagents = true },
    .{ .name = "subagents-inspect-rpc", .desc = subagents_cmds.description(.subagents_inspect_rpc), .subagents = true },
    .{ .name = "subagents-guide", .hint = subagents_cmds.argumentHint(.subagents_guide), .desc = subagents_cmds.description(.subagents_guide), .subagents = true },
    .{ .name = "subagents-refine", .hint = subagents_cmds.argumentHint(.subagents_refine), .desc = subagents_cmds.description(.subagents_refine), .subagents = true },
    .{ .name = "subagents-fleet", .desc = subagents_cmds.description(.subagents_fleet), .subagents = true },
    .{ .name = "subagents-detach", .desc = subagents_cmds.description(.subagents_detach), .subagents = true },
    .{ .name = "subagents-stop", .hint = subagents_cmds.argumentHint(.subagents_stop), .desc = subagents_cmds.description(.subagents_stop), .subagents = true },
    .{ .name = "subagents-steer", .hint = subagents_cmds.argumentHint(.subagents_steer), .desc = subagents_cmds.description(.subagents_steer), .subagents = true },
    .{ .name = "prompt-workflow", .hint = subagents_cmds.argumentHint(.prompt_workflow), .desc = subagents_cmds.description(.prompt_workflow), .subagents = true },
    .{ .name = "workflows", .hint = subagents_cmds.argumentHint(.workflows), .desc = subagents_cmds.description(.workflows), .subagents = true },
    .{ .name = "subagents-models", .hint = subagents_cmds.argumentHint(.subagents_models), .desc = subagents_cmds.description(.subagents_models), .subagents = true },
    .{ .name = "subagents-profiles", .desc = subagents_cmds.description(.subagents_profiles), .subagents = true },
    .{ .name = "subagents-load-profile", .hint = subagents_cmds.argumentHint(.subagents_load_profile), .desc = subagents_cmds.description(.subagents_load_profile), .subagents = true },
    .{ .name = "subagents-refresh-provider-models", .hint = subagents_cmds.argumentHint(.subagents_refresh_provider_models), .desc = subagents_cmds.description(.subagents_refresh_provider_models), .subagents = true },
    .{ .name = "subagents-generate-profiles", .hint = subagents_cmds.argumentHint(.subagents_generate_profiles), .desc = subagents_cmds.description(.subagents_generate_profiles), .subagents = true },
    .{ .name = "subagents-check-profile", .hint = subagents_cmds.argumentHint(.subagents_check_profile), .desc = subagents_cmds.description(.subagents_check_profile), .subagents = true },
    .{ .name = "subagents-watchdog", .hint = subagents_cmds.argumentHint(.subagents_watchdog), .desc = subagents_cmds.description(.subagents_watchdog), .subagents = true },
    // The owner's `pi-simplify` 0.2.3 (row P25): one command, its own
    // description (`src/index.ts:9-10`), and no hint because the package
    // registers none.
    .{ .name = "simplify", .desc = simplify_desc, .simplify = true },
    // Row P09: the owner's `provider-hub.ts` extension registers the two
    // `hub-*` commands. Like the worktree rows these are an extension's
    // commands, so they come after pi's own and only while the profile loads
    // the extension. The inventory records the two names and no description,
    // so the descriptions are pz's own.
    .{ .name = "hub-activity-status", .desc = hub_activity.status_description, .hub = true },
    .{ .name = "hub-refresh", .desc = hub_activity.refresh_description, .hub = true },
    // The owner's `pi-advisor-flow` 0.8.3 (row P21): five commands, with the
    // descriptions the package registers (`commands/model-commands.ts:20-21`,
    // `:26-27`; `commands/manual-command.ts:18-19`;
    // `commands/settings-commands.ts:21`, `:58`).
    .{ .name = "advisor", .desc = advisor_cmds.advisor_desc, .advisor = true },
    .{ .name = "advisor-manual", .desc = advisor_cmds.advisor_manual_desc, .advisor = true },
    .{ .name = "advisor-models", .desc = advisor_cmds.advisor_models_desc, .advisor = true },
    .{ .name = "advisor-settings", .desc = advisor_cmds.advisor_settings_desc, .advisor = true },
    .{ .name = "advisor-off", .desc = advisor_cmds.advisor_off_desc, .advisor = true },
    // The owner's `pi-blackhole` 0.5.3 (row P17): four commands, in the order
    // `index.ts:61-64` registers them, with the package's own descriptions
    // (`src/commands/pi-vcc.ts:29-32`, `memory.ts:116-118`,
    // `vcc-recall.ts:51-52`, `blackhole-export.ts:19-20`). `/blackhole`'s
    // subcommand list is the package's usage syntax, so it is the hint.
    .{ .name = "blackhole", .desc = blackhole_cmd.blackhole_description, .blackhole = true },
    .{ .name = "blackhole-memory", .hint = "[status|view|full]", .desc = blackhole_cmd.memory_description, .blackhole = true },
    .{ .name = "blackhole-recall", .hint = "<query>", .desc = blackhole_cmd.recall_description, .blackhole = true },
    .{ .name = "blackhole-export", .hint = "[out:<path>]", .desc = blackhole_cmd.export_description, .blackhole = true },
    // The owner's `pi-spark` 0.23.1 (row P18): one command, its own
    // description (`src/features/presets/index.ts:30`), and no hint because
    // the package registers none. The package registers it at `session_start`
    // and only when `spark.json` defines a preset
    // (`src/features/presets/index.ts:16-24`).
    .{ .name = "preset", .desc = spark_preset_desc, .spark = true },
    // P23 part B: the four commands of the owner's `pi-web-access` 0.33.0
    // package. Like the other package rows these come after pi's own and only
    // while the profile loads the package. The descriptions are verbatim
    // (`index.ts:3266`, `:3529`, `:3571`, `:3619`); the package registers no
    // `argumentHint`, so the hint is the usage syntax its own handler and
    // README spell (`app/web_access_cmds.zig` `argumentHint`).
    .{ .name = "websearch", .hint = web_access_cmds.argumentHint(.websearch), .desc = web_access_cmds.description(.websearch), .web = true },
    .{ .name = "curator", .hint = web_access_cmds.argumentHint(.curator), .desc = web_access_cmds.description(.curator), .web = true },
    .{ .name = "google-account", .desc = web_access_cmds.description(.google_account), .web = true },
    .{ .name = "search", .desc = web_access_cmds.description(.search), .web = true },
};

/// The Pi-profile commands that come from a loaded plugin rather than from Pi itself.
/// the Pi profile inventory records them under its row IDs: `pi-plan` 0.1.1 (P24)
/// registers `plan` and `plan:status`; `pi-undo` 0.1.0 (P26) registers `undo`. Pi lists an
/// extension command in its slash menu only while the extension is loaded, so the picker
/// asks which of the profile's plugins are active.
pub const PiPlugin = enum { plan, undo };

pub const PiPlugins = struct {
    /// The `pi-plan` package is loaded: `/plan` and `/plan:status` exist. pz answers both
    /// by typing in any Pi-profile run; this flag is the picker's discoverability.
    plan: bool = false,
    /// The `pi-undo` package is loaded: `/undo [n]` exists.
    undo: bool = false,
    /// The `pi-worktree` package is loaded (P27): its four `worktree` commands exist.
    /// Those rows sit in `pi_cmds` with `.worktree = true` and are skipped while this is false.
    worktree: bool = false,
    /// The `pi-subagents` package is loaded (P20 part B): its nineteen commands
    /// exist. Those rows sit in `pi_cmds` with `.subagents = true` and are
    /// skipped while this is false.
    subagents: bool = false,
    /// The `pi-simplify` package is loaded (P25): `/simplify` exists. Its row sits in
    /// `pi_cmds` with `.simplify = true` and is skipped while this is false.
    simplify: bool = false,
    /// The owner's `provider-hub.ts` extension is loaded (P09): the two
    /// `hub-*` commands exist. Their rows sit in `pi_cmds` with
    /// `.hub = true` and are skipped while this is false.
    hub: bool = false,
    /// The owner's `pi-files-widget-overlay` package is loaded (P19): `/readfiles`
    /// exists. Its row sits in `pi_cmds` with `.files = true` and is skipped
    /// while this is false.
    files: bool = false,
    /// The `pi-advisor-flow` package is loaded (P21): its five `advisor*`
    /// commands exist. Those rows sit in `pi_cmds` with `.advisor = true` and
    /// are skipped while this is false.
    advisor: bool = false,
    /// The `pi-blackhole` package is loaded (P17): `/blackhole`,
    /// `/blackhole-memory`, `/blackhole-recall` and `/blackhole-export` exist.
    /// Those rows sit in `pi_cmds` with `.blackhole = true` and are skipped
    /// while this is false.
    blackhole: bool = false,
    /// The `pi-spark` package is loaded (P18): `/preset` exists. Its row sits
    /// in `pi_cmds` with `.spark = true` and is skipped while this is false.
    spark: bool = false,
    /// The `pi-web-access` package is loaded (P23 part B): its four commands
    /// exist. Those rows sit in `pi_cmds` with `.web = true` and are skipped
    /// while this is false.
    web: bool = false,

    pub fn active(self: PiPlugins, plugin: PiPlugin) bool {
        return switch (plugin) {
            .plan => self.plan,
            .undo => self.undo,
        };
    }
};

/// The plugin commands in the order Pi loads the packages (`packages` of the inventory:
/// `pi-plan` before `pi-undo`), with each command's Pi description, verbatim:
/// `pi-plan@0.1.1` `extensions/plan/index.ts:135` (`plan`) and `:140` (`plan:status`);
/// `pi-undo@0.1.0` `index.ts:40` (`undo`). Pi shows a command's `description` in its
/// slash menu, so these are the package's texts and not pz's.
const pi_plugin_cmds = [_]struct { plugin: PiPlugin, cmd: Cmd }{
    .{ .plugin = .plan, .cmd = .{ .name = "plan", .desc = "Toggle plan mode (read-only exploration)" } },
    .{ .plugin = .plan, .cmd = .{ .name = "plan:status", .desc = "Show current plan and progress" } },
    .{ .plugin = .undo, .cmd = .{ .name = "undo", .desc = "Undo the last user turn (usage: /undo [n])" } },
};

/// Pi's own list, then the plugin commands. A picker row indexes this table; the first
/// `pi_cmds.len` rows are Pi's, so an index into `pi_cmds` stays an index here.
const pi_alias_start = pi_cmds.len + pi_plugin_cmds.len;
pub const pi_all_cmds: [pi_alias_start + session_aliases.len]Cmd = blk: {
    var all: [pi_alias_start + session_aliases.len]Cmd = undefined;
    for (pi_cmds, 0..) |cmd, i| all[i] = cmd;
    for (pi_plugin_cmds, pi_cmds.len..) |entry, i| all[i] = entry.cmd;
    for (session_aliases, pi_alias_start..) |cmd, i| all[i] = cmd;
    break :blk all;
};

/// Description column start (pi: prefix=2 + value padded to 30 → col 32).
const desc_col: usize = 32;

/// The most rows one picker holds. It grows with the command table: pz's own
/// table crossed 32 when P27 added the four `pi-worktree` commands, the
/// Pi-profile table crossed 48 when P20 part B added the nineteen
/// `pi-subagents` commands, and a cap that is one row too small silently drops
/// the tail of an unfiltered list.
const max_match: u8 = 96;

/// Longest "provider/id" label materialised for fuzzy scoring. Prefix matching
/// never uses this buffer, so an oversized entry still matches by prefix; it is
/// only skipped by the fuzzy fallback (see modelLabel/modelScoreLabel).
const max_label: usize = 256;

pub const Picker = struct {
    matches: [max_match]u32,
    n: u8,
    sel: u8 = 0,
    scroll: u8 = 0,
    arg_src: ?[]const []const u8 = null, // non-null = arg mode
    model_src: ?[]const ModelEntry = null, // non-null = /model picker mode
    /// Pi-profile mode: `matches` index `pi_cmds` and the dropdown is pi's
    /// (bare names, pi's description column, accent selection).
    pi: bool = false,
    /// UX-39: pi's `autocompleteMaxVisible` (`core/settings-defaults.js:48`,
    /// default 5): the most item rows the dropdown shows. `pi-tui`'s editor
    /// clamps it to 3..20 (`pi-tui/dist/components/editor.js:268-269`).
    max_visible: u8 = max_vis,

    /// The command table `matches` indexes.
    fn table(self: *const Picker) []const Cmd {
        return if (self.pi) &pi_all_cmds else &native_all_cmds;
    }

    pub fn update(prefix: []const u8) ?Picker {
        var cp = Picker{ .matches = undefined, .n = 0 };
        // Try prefix matching first
        for (completions(prefix), 0..) |cmd, i| {
            if (cp.n >= max_match) break;
            if (prefix.len <= cmd.name.len and std.mem.startsWith(u8, cmd.name, prefix)) {
                cp.matches[cp.n] = @intCast(i);
                cp.n += 1;
            }
        }
        if (cp.n > 0) return cp;
        // Fallback to fuzzy matching
        var scores: [cmds.len]i32 = undefined;
        for (cmds, 0..) |cmd, i| {
            if (cp.n >= max_match) break;
            if (fuzzy_mod.score(prefix, cmd.name)) |s| {
                scores[cp.n] = s;
                cp.matches[cp.n] = @intCast(i);
                cp.n += 1;
            }
        }
        if (cp.n == 0) return null;
        // Sort by score (lower = better) using insertion sort
        sortByScore(&cp, scores[0..cp.n]);
        return cp;
    }

    /// Stable insertion sort of matches[0..n] by fuzzy score (lower = better).
    /// Shared by the command and model pickers so both rank identically.
    fn sortByScore(cp: *Picker, scores: []i32) void {
        var j: u8 = 1;
        while (j < cp.n) : (j += 1) {
            const key_score = scores[j];
            const key_match = cp.matches[j];
            var k: u8 = j;
            while (k > 0 and scores[k - 1] > key_score) : (k -= 1) {
                scores[k] = scores[k - 1];
                cp.matches[k] = cp.matches[k - 1];
            }
            scores[k] = key_score;
            cp.matches[k] = key_match;
        }
    }

    /// pi's slash list: pi runs `fuzzyFilter` over its whole command table, so
    /// an empty query keeps pi's table order and a query sorts every match by
    /// pi's score (no prefix pass first, unlike the native picker).
    ///
    /// A query that matches nothing is pi's empty list: the picker keeps the
    /// menu open and draws pi's "No matching commands" line.
    ///
    /// This is the Pi-profile table with no plugin loaded. A run passes the
    /// plugins its profile loads to `updatePiWith`.
    pub fn updatePi(prefix: []const u8) ?Picker {
        return updatePiWith(prefix, .{});
    }

    /// `updatePi` over the commands the profile's loaded plugins add. A plugin
    /// command is a candidate only while its package is active, as in pi, where
    /// an extension command exists only when its extension loaded.
    pub fn updatePiWith(prefix: []const u8, plugins: PiPlugins) ?Picker {
        var cp = Picker{ .matches = undefined, .n = 0, .pi = true };
        var scores: [pi_all_cmds.len]i32 = undefined;
        for (pi_all_cmds, 0..) |cmd, i| {
            if (i >= pi_alias_start) {
                if (prefix.len < min_alias_prefix or !std.ascii.startsWithIgnoreCase(cmd.name, prefix)) continue;
            } else if (i >= pi_cmds.len and !plugins.active(pi_plugin_cmds[i - pi_cmds.len].plugin)) continue;
            if (cp.n >= max_match) break;
            if (cmd.worktree and !plugins.worktree) continue;
            if (cmd.subagents and !plugins.subagents) continue;
            if (cmd.simplify and !plugins.simplify) continue;
            if (cmd.hub and !plugins.hub) continue;
            if (cmd.files and !plugins.files) continue;
            if (cmd.advisor and !plugins.advisor) continue;
            if (cmd.blackhole and !plugins.blackhole) continue;
            if (cmd.spark and !plugins.spark) continue;
            if (cmd.web and !plugins.web) continue;
            // `commands.<name>.enabled: false` unregisters one command
            // (`index.ts:390-400`): the picker has no row for it either.
            if (cmd.web and !web_access_cmds.commandPublished(cmd.name)) continue;
            if (piFilterScore(prefix, cmd.name)) |s| {
                cp.matches[cp.n] = @intCast(i);
                scores[cp.n] = s;
                cp.n += 1;
            }
        }
        if (cp.n == 0) return cp;
        sortByScore(&cp, scores[0..cp.n]);
        cp.sel = piBestMatch(&pi_all_cmds, cp.matches[0..cp.n], prefix);
        return cp;
    }

    /// pi-tui `fuzzyFilter`'s score for one candidate against the query, in tenths
/// so the arithmetic stays integral (pi adds `index * 0.1` per match). The
/// query is split on whitespace and `/`, every token must match, and a lower
/// total is a better match. Null means the candidate is filtered out.
fn piFilterScore(query: []const u8, text: []const u8) ?i32 {
    var tokens = std.mem.tokenizeAny(u8, query, " \t\r\n/");
    var total: i32 = 0;
    var seen = false;
    while (tokens.next()) |tok| {
        total += piMatchScore(tok, text) orelse return null;
        seen = true;
    }
    return if (seen) total else 0;
}

/// pi-tui `fuzzyMatch` for one token (`score` in tenths). Consecutive matches
/// earn -5 each, a word boundary -10, an exact match -100, each skipped
/// character costs +2 and a later match +0.1.
fn piMatchScore(token: []const u8, text: []const u8) ?i32 {
    if (token.len == 0) return 0;
    if (token.len > text.len) return null;
    var score: i32 = 0;
    var last: isize = -1;
    var consecutive: i32 = 0;
    for (token, 0..) |want, qi| {
        const c = std.ascii.toLower(want);
        var found: ?usize = null;
        var i: usize = if (last < 0) 0 else @intCast(last + 1);
        while (i < text.len) : (i += 1) {
            if (std.ascii.toLower(text[i]) == c) {
                found = i;
                break;
            }
        }
        const at = found orelse return null;
        const boundary = at == 0 or switch (text[at - 1]) {
            ' ', '\t', '\n', '\r', '-', '_', '.', '/', ':' => true,
            else => false,
        };
        if (last >= 0 and @as(usize, @intCast(last)) + 1 == at) {
            consecutive += 1;
            score -= consecutive * 50;
        } else {
            consecutive = 0;
            if (last >= 0) score += @as(i32, @intCast(at - @as(usize, @intCast(last)) - 1)) * 20;
        }
        if (boundary) score -= 100;
        score += @as(i32, @intCast(at));
        last = @intCast(at);
        _ = qi;
    }
    var same = token.len == text.len;
    if (same) {
        for (token, 0..) |want, i| {
            if (std.ascii.toLower(want) != std.ascii.toLower(text[i])) same = false;
        }
        if (same) score -= 1000;
    }
    return score;
}

/// Filter arg items by prefix match.
    pub fn updateArgs(src: []const []const u8, prefix: []const u8) ?Picker {
        var cp = Picker{ .matches = undefined, .n = 0, .arg_src = src };
        for (src, 0..) |item, i| {
            if (cp.n >= max_match) break;
            if (prefix.len == 0 or (prefix.len <= item.len and std.mem.startsWith(u8, item, prefix))) {
                cp.matches[cp.n] = @intCast(i);
                cp.n += 1;
            }
        }
        if (cp.n > 0) return cp;
        // Fuzzy fallback
        for (src, 0..) |item, i| {
            if (cp.n >= max_match) break;
            if (fuzzy_mod.score(prefix, item) != null) {
                cp.matches[cp.n] = @intCast(i);
                cp.n += 1;
            }
        }
        if (cp.n == 0) return null;
        return cp;
    }

    /// UXJ-15: the `/model <text>` completions. The same model refs `/model`
    /// lists, filtered by the typed text and ordered by how the text names the
    /// model: its id exactly, the id's start, the start of a `/`-separated
    /// segment of the id, a match at a word boundary, and finally a plain
    /// subsequence. Ties keep the order the list came in, which is Pi's.
    pub fn updateModelArgs(src: []const []const u8, prefix: []const u8) ?Picker {
        return updateProviderModelArgs(src, prefix, "");
    }

    pub fn updateProviderModelArgs(src: []const []const u8, prefix: []const u8, provider: []const u8) ?Picker {
        var cp = Picker{ .matches = undefined, .n = 0, .arg_src = src };
        if (prefix.len == 0) {
            for (src, 0..) |_, i| {
                if (cp.n >= max_match) break;
                cp.matches[cp.n] = @intCast(i);
                cp.n += 1;
            }
            return if (cp.n == 0) null else cp;
        }
        // Enter accepts the first match. A reload can change registry order,
        // so put the active provider's exact ID ahead of namesakes. Look
        // through the full scope before truncating the visible matches.
        var preferred: ?usize = null;
        if (provider.len != 0) {
            for (src, 0..) |item, i| {
                const slash = std.mem.indexOfScalar(u8, item, '/') orelse continue;
                if (std.mem.eql(u8, item[0..slash], provider) and std.mem.eql(u8, item[slash + 1 ..], prefix)) {
                    preferred = i;
                    break;
                }
                if (preferred == null and std.mem.eql(u8, item, prefix)) preferred = i;
            }
        }
        if (preferred) |i| {
            cp.matches[0] = @intCast(i);
            cp.n = 1;
        }
        // One pass per tier, so the matches of a tier keep the list's order
        // (Pi's order) instead of being sorted again.
        var tier: u8 = 0;
        while (tier <= model_tier_last) : (tier += 1) {
            for (src, 0..) |item, i| {
                if (cp.n >= max_match) return cp;
                if (preferred == i) continue;
                const rank = modelMatchTier(item, prefix) orelse continue;
                if (rank != tier) continue;
                cp.matches[cp.n] = @intCast(i);
                cp.n += 1;
            }
        }
        return if (cp.n == 0) null else cp;
    }

    /// Build the `/model` picker over caller-supplied models (built-ins plus
    /// custom ones). The prefix is matched against the displayed "provider/id"
    /// label, with a fuzzy fallback over the same label.
    pub fn updateModels(src: []const ModelEntry, prefix: []const u8) ?Picker {
        var cp = Picker{ .matches = undefined, .n = 0, .model_src = src };
        for (src, 0..) |entry, i| {
            if (cp.n >= max_match) break;
            if (modelPrefixMatch(entry, prefix)) {
                cp.matches[cp.n] = @intCast(i);
                cp.n += 1;
            }
        }
        if (cp.n > 0) return cp;
        // Fallback to fuzzy matching over the same label
        var scores: [max_match]i32 = undefined;
        for (src, 0..) |entry, i| {
            if (cp.n >= max_match) break;
            if (modelScoreLabel(entry, prefix)) |s| {
                scores[cp.n] = s;
                cp.matches[cp.n] = @intCast(i);
                cp.n += 1;
            }
        }
        if (cp.n == 0) return null;
        sortByScore(&cp, scores[0..cp.n]);
        return cp;
    }

    /// Navigate up, wrapping to bottom (matches pi).
    pub fn up(self: *Picker) void {
        if (self.n == 0) return;
        if (self.sel > 0) {
            self.sel -= 1;
        } else {
            self.sel = self.n - 1;
        }
        self.fixScroll();
    }

    /// Navigate down, wrapping to top (matches pi).
    pub fn down(self: *Picker) void {
        if (self.n == 0) return;
        if (self.sel + 1 < self.n) {
            self.sel += 1;
        } else {
            self.sel = 0;
        }
        self.fixScroll();
    }

    fn fixScroll(self: *Picker) void {
        // Center selection in visible window (pi: selectedIndex - floor(maxVisible/2))
        const vis: u8 = self.max_visible;
        const half = vis / 2;
        if (self.n <= vis) {
            self.scroll = 0;
        } else if (self.sel < half) {
            self.scroll = 0;
        } else if (self.sel + vis - half > self.n) {
            self.scroll = self.n - vis;
        } else {
            self.scroll = self.sel - half;
        }
    }

    pub fn selected(self: *const Picker) Cmd {
        return self.table()[self.matches[self.sel]];
    }

    /// Return the selected arg text (arg mode only).
    pub fn selectedArg(self: *const Picker) ?[]const u8 {
        const src = self.arg_src orelse return null;
        if (self.sel >= self.n) return null;
        const idx = self.matches[self.sel];
        if (idx >= src.len) return null;
        return src[idx];
    }

    /// Return the selected model entry (/model picker mode only).
    pub fn selectedModel(self: *const Picker) ?ModelEntry {
        const src = self.model_src orelse return null;
        if (self.sel >= self.n) return null;
        const idx = self.matches[self.sel];
        if (idx >= src.len) return null;
        return src[idx];
    }

    /// Returns total visible rows (items + optional scroll indicator).
    pub fn visRows(self: *const Picker) usize {
        // pi's empty list still draws its one "No matching commands" line.
        if (self.n == 0) return if (self.pi) 1 else 0;
        const item_rows = @min(@as(usize, self.n) - self.scroll, self.max_visible);
        const has_scroll = self.scroll > 0 or self.scroll + self.max_visible < self.n;
        return item_rows + @as(usize, if (has_scroll) 1 else 0);
    }

    /// Render the dropdown downward from y_start, matching pi's layout.
    /// Visual format: "→ /name" (selected) or "  /name" + description at col 32.
    pub fn renderDown(self: *const Picker, frm: *Frame, y_start: usize, w: usize, h: usize) !void {
        if (self.pi and self.arg_src == null and self.model_src == null)
            return self.renderPiDown(frm, y_start, w, h);
        const avail = if (h > y_start) h - y_start else return;
        const t = theme_mod.get();
        const item_vis: usize = @min(@min(@as(usize, self.n) - self.scroll, self.max_visible), avail);
        const has_scroll = self.scroll > 0 or self.scroll + self.max_visible < self.n;
        const scroll_row = has_scroll and item_vis + 1 <= avail;
        if (item_vis == 0 or w < 6) return;

        const is_arg = self.arg_src != null;
        const is_model = self.model_src != null;
        var i: usize = 0;
        while (i < item_vis) : (i += 1) {
            const idx = self.scroll + @as(u8, @intCast(i));
            const is_sel = idx == self.sel;
            const y = y_start + i;

            const sel_st = Style{ .fg = t.text, .bold = true };
            const name_st = if (is_sel) sel_st else Style{ .fg = t.text };
            const prefix_st = if (is_sel) sel_st else Style{};

            // Clear row
            var x: usize = 0;
            while (x < w) : (x += 1) {
                try frm.set(x, y, ' ', .{});
            }

            // Prefix: "→ " or "  "
            if (is_sel) {
                try frm.set(0, y, 0x2192, prefix_st); // →
                try frm.set(1, y, ' ', prefix_st);
            }

            x = 2;
            if (is_arg) {
                // Arg mode: just show the item text
                const src = self.arg_src.?;
                if (self.matches[idx] < src.len) {
                    for (src[self.matches[idx]]) |ch| {
                        if (x >= w -| 1) break;
                        try frm.set(x, y, ch, name_st);
                        x += 1;
                    }
                }
            } else if (is_model) {
                // Model mode: "provider/id"
                const src = self.model_src.?;
                if (self.matches[idx] < src.len) {
                    const entry = src[self.matches[idx]];
                    for (entry.provider) |ch| {
                        if (x >= w) break;
                        try frm.set(x, y, ch, name_st);
                        x += 1;
                    }
                    if (x < w) {
                        try frm.set(x, y, '/', name_st);
                        x += 1;
                    }
                    for (entry.id) |ch| {
                        if (x >= w) break;
                        try frm.set(x, y, ch, name_st);
                        x += 1;
                    }
                }
            } else {
                // Cmd mode: "/name" + description
                const cmd = self.table()[self.matches[idx]];
                if (x < w) {
                    try frm.set(x, y, '/', name_st);
                    x += 1;
                }
                for (cmd.name) |ch| {
                    if (x >= w) break;
                    try frm.set(x, y, ch, name_st);
                    x += 1;
                }

                // Description at desc_col (only if terminal wide enough, pi: width > 40).
                // A command that takes an argument shows pi's hint in front of
                // the description: "<description> — Report a bug ...".
                if (w > 40) {
                    const desc_st = if (is_sel) sel_st else Style{ .fg = t.muted };
                    x = desc_col;
                    if (cmd.hint.len != 0) {
                        for (cmd.hint) |ch| {
                            if (x >= w -| 2) break;
                            try frm.set(x, y, ch, desc_st);
                            x += 1;
                        }
                        if (x < w -| 2) {
                            try frm.set(x, y, 0x2014, desc_st); // —
                            x += 1;
                            try frm.set(x, y, ' ', desc_st);
                            x += 1;
                        }
                    }
                    for (cmd.desc) |ch| {
                        if (x >= w -| 2) break;
                        try frm.set(x, y, ch, desc_st);
                        x += 1;
                    }
                }
            }
        }

        // Scroll indicator: "  (sel+1/total)" (pi format)
        if (scroll_row) {
            const y = y_start + item_vis;
            const dim_st = Style{ .fg = t.muted };
            var buf: [24]u8 = undefined;
            const txt = std.fmt.bufPrint(&buf, "  ({d}/{d})", .{
                @as(usize, self.sel) + 1,
                @as(usize, self.n),
            }) catch return error.Overflow;
            var sx: usize = 0;
            for (txt) |ch| {
                if (sx >= w) break;
                try frm.set(sx, y, ch, dim_st);
                sx += 1;
            }
        }
    }

    /// pi's slash dropdown (`SelectList` with `SLASH_COMMAND_SELECT_LIST_LAYOUT`):
    /// bare names, a name column of the widest match plus a two-space gap
    /// clamped to 12..32, the description behind it, the selected row in the
    /// accent colour and pi's "  (sel/total)" counter under the rows.
    fn renderPiDown(self: *const Picker, frm: *Frame, y_start: usize, w: usize, h: usize) !void {
        const t = theme_mod.get();
        const avail = if (h > y_start) h - y_start else return;
        if (self.n == 0) {
            // pi's SelectList with an empty list: one muted line, no counter.
            if (w < 6) return;
            var x: usize = 0;
            while (x < w) : (x += 1) try frm.set(x, y_start, ' ', .{});
            x = 0;
            for (pi_no_match_text) |ch| {
                if (x >= w) break;
                try frm.set(x, y_start, ch, .{ .fg = t.muted });
                x += 1;
            }
            return;
        }
        const item_vis: usize = @min(@min(@as(usize, self.n) - self.scroll, self.max_visible), avail);
        const has_scroll = self.scroll > 0 or self.scroll + self.max_visible < self.n;
        const scroll_row = has_scroll and item_vis + 1 <= avail;
        if (item_vis == 0 or w < 6) return;

        const table_ = self.table();
        var widest: usize = 0;
        for (0..self.n) |i| {
            widest = @max(widest, table_[self.matches[i]].name.len + pi_primary_gap);
        }
        var primary = std.math.clamp(widest, pi_min_primary, pi_max_primary);
        // pi: min(primaryColumnWidth, width - prefixWidth - 4).
        primary = @min(primary, w - 4);
        const pi_desc = 2 + primary;
        // pi: a description needs width > 40 and more than `pi_min_desc`
        // columns left after the name column and pi's two-column safety margin.
        const show_desc = w > 40 and w > pi_desc + 2 + pi_min_desc;

        var i: usize = 0;
        while (i < item_vis) : (i += 1) {
            const idx = self.scroll + @as(u8, @intCast(i));
            const is_sel = idx == self.sel;
            const y = y_start + i;
            const cmd = table_[self.matches[idx]];

            var x: usize = 0;
            while (x < w) : (x += 1) try frm.set(x, y, ' ', .{});

            // pi's `selectedText` is the accent colour for the whole row; an
            // unselected row keeps the name in the text colour and its
            // padding plus description muted.
            const row_st = Style{ .fg = t.accent };
            const name_st: Style = if (is_sel) row_st else .{ .fg = t.text };
            const pad_st: Style = if (is_sel) row_st else .{ .fg = t.muted };

            if (is_sel) {
                try frm.set(0, y, 0x2192, row_st);
                try frm.set(1, y, ' ', row_st);
            }

            const label_room = if (show_desc) primary - pi_primary_gap else w -| 4;
            x = 2;
            for (cmd.name) |ch| {
                if (x - 2 >= label_room or x >= w) break;
                try frm.set(x, y, ch, name_st);
                x += 1;
            }
            if (!show_desc) continue;

            while (x < pi_desc and x < w) : (x += 1) try frm.set(x, y, ' ', pad_st);
            var buf: [320]u8 = undefined;
            const desc = describe(cmd, &buf);
            // Descriptions are UTF-8 (pi joins the hint with an em dash).
            var it = std.unicode.Utf8Iterator{ .bytes = desc, .i = 0 };
            while (it.nextCodepoint()) |cp| {
                const cw = wcwidth_mod.wcwidth(cp);
                if (cw == 0) continue;
                if (x + cw + 1 >= w) break;
                try frm.set(x, y, cp, pad_st);
                x += cw;
            }
        }

        // pi's scroll indicator: "  (sel+1/total)", muted, under the rows.
        if (scroll_row) {
            const y = y_start + item_vis;
            var buf: [24]u8 = undefined;
            const txt = std.fmt.bufPrint(&buf, "  ({d}/{d})", .{
                @as(usize, self.sel) + 1,
                @as(usize, self.n),
            }) catch return error.Overflow;
            var sx: usize = 0;
            for (txt) |ch| {
                if (sx >= w) break;
                try frm.set(sx, y, ch, .{ .fg = t.muted });
                sx += 1;
            }
        }
    }
};

/// pi's `getBestAutocompleteMatchIndex` (pi-tui editor.js:1860): the row whose
/// value is the query wins, else the first row that starts with it, else the
/// first (fuzzy) match. `matches` indexes `names` in the order the menu shows
/// them, and the answer is the index into that order.
pub fn piBestMatch(names: []const Cmd, matches: []const u32, prefix: []const u8) u8 {
    if (prefix.len == 0 or matches.len == 0) return 0;
    var first_prefix: ?u8 = null;
    for (matches, 0..) |idx, i| {
        if (idx >= names.len) break;
        const name = names[idx].name;
        if (std.mem.eql(u8, name, prefix)) return @intCast(i);
        if (first_prefix == null and std.mem.startsWith(u8, name, prefix)) first_prefix = @intCast(i);
    }
    return first_prefix orelse 0;
}

/// Write the displayed "provider/id" label into `buf`. Returns null when the
/// label does not fit, so an oversized entry is skipped rather than matched
/// against a truncated id. Rendering never goes through this (it writes the two
/// fields straight to the frame), so a long id still displays in full.
fn modelLabel(entry: ModelEntry, buf: *[max_label]u8) ?[]const u8 {
    const need = entry.provider.len + 1 + entry.id.len;
    if (need > buf.len) return null;
    @memcpy(buf[0..entry.provider.len], entry.provider);
    buf[entry.provider.len] = '/';
    @memcpy(buf[entry.provider.len + 1 ..][0..entry.id.len], entry.id);
    return buf[0..need];
}

/// Fuzzy score of `prefix` against the "provider/id" label.
fn modelScoreLabel(entry: ModelEntry, prefix: []const u8) ?i32 {
    var buf: [max_label]u8 = undefined;
    const label = modelLabel(entry, &buf) orelse return null;
    return fuzzy_mod.score(prefix, label);
}

/// Prefix match against the "provider/id" label, compared field-wise so it stays
/// exact for labels too long to materialise into a buffer.
fn modelPrefixMatch(entry: ModelEntry, prefix: []const u8) bool {
    if (prefix.len == 0) return true;
    if (prefix.len <= entry.provider.len) {
        // Prefix stops inside the provider part.
        return std.mem.startsWith(u8, entry.provider, prefix);
    }
    // Prefix runs past the provider: it must cross the '/' separator exactly.
    if (!std.mem.startsWith(u8, prefix, entry.provider)) return false;
    const rest = prefix[entry.provider.len..];
    if (rest[0] != '/') return false;
    return std.mem.startsWith(u8, entry.id, rest[1..]);
}

/// The last tier `modelMatchTier` answers.
const model_tier_last: u8 = 4;

/// UXJ-15: how a typed filter names one model ref, lower is better: 0 the id
/// itself, 1 the id's start, 2 the start of a `/`-separated segment of the id
/// (or the ref's own start, so a provider finds its models), 3 a match at a
/// word boundary of the id (`-`, `.`, `/`, `_`, or a lower-to-upper case
/// change), 4 a plain subsequence of the ref. Null: the filter names nothing
/// in this ref.
fn modelMatchTier(ref: []const u8, query: []const u8) ?u8 {
    if (query.len == 0) return 0;
    const slash = std.mem.indexOfScalar(u8, ref, '/');
    const id = if (slash) |at| ref[at + 1 ..] else ref;
    if (std.ascii.eqlIgnoreCase(id, query) or std.ascii.eqlIgnoreCase(ref, query)) return 0;
    if (std.ascii.startsWithIgnoreCase(id, query)) return 1;
    if (std.ascii.startsWithIgnoreCase(ref, query)) return 2;
    var segments = std.mem.splitScalar(u8, id, '/');
    while (segments.next()) |segment| {
        if (std.ascii.startsWithIgnoreCase(segment, query)) return 2;
    }
    // A match at a word boundary. A match at the id's first byte is its start,
    // which tier 1 already took.
    var i: usize = 1;
    while (i + query.len <= id.len) : (i += 1) {
        if (!std.ascii.eqlIgnoreCase(id[i .. i + query.len], query)) continue;
        const before = id[i - 1];
        if (before == '-' or before == '.' or before == '/' or before == '_') return 3;
        if (std.ascii.isLower(before) and std.ascii.isUpper(id[i])) return 3;
    }
    if (isSubsequenceIgnoreCase(query, ref)) return 4;
    return null;
}

/// True when every byte of `query` appears in `text` in order, case-insensitive.
fn isSubsequenceIgnoreCase(query: []const u8, text: []const u8) bool {
    var qi: usize = 0;
    for (text) |c| {
        if (qi >= query.len) break;
        if (std.ascii.toLower(c) == std.ascii.toLower(query[qi])) qi += 1;
    }
    return qi == query.len;
}

/// Display name of match row `i` in any picker mode (no leading slash), used by
/// the snapshot helper. `buf` backs the label for model mode.
fn rowName(cp: *const Picker, i: u8, buf: *[max_label]u8) ?[]const u8 {
    const idx = cp.matches[i];
    if (cp.model_src) |src| {
        if (idx >= src.len) return null;
        return modelLabel(src[idx], buf);
    }
    if (cp.arg_src) |src| {
        if (idx >= src.len) return null;
        return src[idx];
    }
    const table_ = cp.table();
    if (idx >= table_.len) return null;
    return table_[idx].name;
}

fn snapAlloc(alloc: std.mem.Allocator, cp: Picker) ![]u8 {
    var buf = std.ArrayList(u8).empty;
    defer buf.deinit(alloc);
    try buf.print(alloc, "n={} sel={} scroll={}", .{ cp.n, cp.sel, cp.scroll });
    var i: usize = 0;
    while (i < cp.n) : (i += 1) {
        var lbuf: [max_label]u8 = undefined;
        const name = rowName(&cp, @intCast(i), &lbuf) orelse "?";
        try buf.print(alloc, "\n[{d}] {s}", .{ i, name });
    }
    return buf.toOwnedSlice(alloc);
}

/// pi's model selector order (`ModelSelectorComponent.sortModels`): the
/// current model first, the default model second, then by provider name. The
/// order inside one provider stays the registry's.
pub fn orderModelList(list: []const []const u8, current: []const u8, default_model: []const u8) void {
    const items: [][]const u8 = @constCast(list);
    var i: usize = 1;
    while (i < items.len) : (i += 1) {
        const key = items[i];
        var j = i;
        while (j > 0 and modelBefore(key, items[j - 1], current, default_model)) : (j -= 1) {
            items[j] = items[j - 1];
        }
        items[j] = key;
    }
}

fn modelBefore(a: []const u8, b: []const u8, current: []const u8, default_model: []const u8) bool {
    const a_cur = modelRefIs(a, current);
    if (a_cur != modelRefIs(b, current)) return a_cur;
    const a_def = modelRefIs(a, default_model);
    if (a_def != modelRefIs(b, default_model)) return a_def;
    return locale_order.lessThan(modelProviderOf(a), modelProviderOf(b));
}

/// True when `item` is `want`, spelled as the bare id or as `provider/id`.
fn modelRefIs(item: []const u8, want: []const u8) bool {
    if (want.len == 0) return false;
    if (std.mem.eql(u8, item, want)) return true;
    return item.len > want.len and std.mem.endsWith(u8, item, want) and
        item[item.len - want.len - 1] == '/';
}

fn modelProviderOf(ref: []const u8) []const u8 {
    const slash = std.mem.indexOfScalar(u8, ref, '/') orelse return "";
    return ref[0..slash];
}

/// What one `/scoped-models` argument did to the session's Ctrl+P cycle set.
pub const ScopeEdit = union(enum) {
    /// No argument: the set is only reported.
    show,
    /// The model was in the set and has been taken out.
    removed: []const u8,
    /// The model was not in the set and has been appended.
    added: []const u8,
    /// `all`: the set is every model the `/model` picker lists.
    all,
    /// `clear`: the set is empty, so Ctrl+P has nothing to cycle.
    clear,
    /// The argument names no model the picker lists; the set is unchanged.
    unknown: []const u8,
};

/// Apply one `/scoped-models` argument to `scope`, the Ctrl+P cycle set.
/// `picker` is every model the `/model` picker lists, and only those can be
/// toggled in. Entries borrow from `picker`, so the set must not outlive it.
pub fn applyScopeArg(
    alloc: std.mem.Allocator,
    scope: *std.ArrayList([]const u8),
    picker: []const []const u8,
    arg: []const u8,
) !ScopeEdit {
    if (arg.len == 0) return .show;
    if (std.mem.eql(u8, arg, "all")) {
        scope.clearRetainingCapacity();
        try scope.appendSlice(alloc, picker);
        return .all;
    }
    if (std.mem.eql(u8, arg, "clear")) {
        scope.clearRetainingCapacity();
        return .clear;
    }
    const ref = for (picker) |m| {
        if (std.mem.eql(u8, m, arg)) break m;
    } else return .{ .unknown = arg };
    for (scope.items, 0..) |m, i| {
        if (std.mem.eql(u8, m, ref)) {
            _ = scope.orderedRemove(i);
            return .{ .removed = ref };
        }
    }
    try scope.append(alloc, ref);
    return .{ .added = ref };
}

// -- Tests --

test "the /model picker orders the current model first, then the default, then by provider" {
    // The session's model may be spelled as the bare id while the registry
    // holds `provider/id`.
    var items = [_][]const u8{ "zeta/z1", "beta/b1", "stub/stub-1", "alpha/a1" };
    orderModelList(&items, "stub-1", "");
    try std.testing.expectEqualStrings("stub/stub-1", items[0]);
    try std.testing.expectEqualStrings("alpha/a1", items[1]);
    try std.testing.expectEqualStrings("beta/b1", items[2]);
    try std.testing.expectEqualStrings("zeta/z1", items[3]);

    // The default model comes second, after the current one.
    var with_default = [_][]const u8{ "zeta/z1", "beta/b1", "alpha/a1" };
    orderModelList(&with_default, "zeta/z1", "beta/b1");
    try std.testing.expectEqualStrings("zeta/z1", with_default[0]);
    try std.testing.expectEqualStrings("beta/b1", with_default[1]);
    try std.testing.expectEqualStrings("alpha/a1", with_default[2]);

    // A list that names no current or default model is ordered by provider.
    var plain = [_][]const u8{ "zeta/z1", "alpha/a1", "beta/b1" };
    orderModelList(&plain, "not-here", "");
    try std.testing.expectEqualStrings("alpha/a1", plain[0]);
    try std.testing.expectEqualStrings("beta/b1", plain[1]);
    try std.testing.expectEqualStrings("zeta/z1", plain[2]);
}

test "slash picker lists scoped-models" {
    const cp = Picker.update("scoped").?;
    try std.testing.expectEqualStrings("scoped-models", cp.selected().name);
}

test "applyScopeArg toggles a picker model in and out of the cycle set" {
    const picker = [_][]const u8{ "claude-opus-4-6", "acme/acme-large" };
    var scope: std.ArrayList([]const u8) = .empty;
    defer scope.deinit(std.testing.allocator);

    const added = try applyScopeArg(std.testing.allocator, &scope, &picker, "acme/acme-large");
    try std.testing.expectEqual(std.meta.activeTag(ScopeEdit{ .added = "" }), std.meta.activeTag(added));
    try std.testing.expectEqualStrings("acme/acme-large", scope.items[0]);

    const removed = try applyScopeArg(std.testing.allocator, &scope, &picker, "acme/acme-large");
    try std.testing.expectEqual(std.meta.activeTag(ScopeEdit{ .removed = "" }), std.meta.activeTag(removed));
    try std.testing.expectEqual(@as(usize, 0), scope.items.len);
}

test "applyScopeArg rejects a model the picker does not list" {
    const picker = [_][]const u8{"claude-opus-4-6"};
    var scope: std.ArrayList([]const u8) = .empty;
    defer scope.deinit(std.testing.allocator);

    const edit = try applyScopeArg(std.testing.allocator, &scope, &picker, "ghost/model");
    try std.testing.expectEqual(std.meta.activeTag(ScopeEdit{ .unknown = "" }), std.meta.activeTag(edit));
    try std.testing.expectEqualStrings("ghost/model", edit.unknown);
    try std.testing.expectEqual(@as(usize, 0), scope.items.len);
}

test "applyScopeArg all fills the set, clear empties it, no argument only shows" {
    const picker = [_][]const u8{ "claude-opus-4-6", "acme/acme-large" };
    var scope: std.ArrayList([]const u8) = .empty;
    defer scope.deinit(std.testing.allocator);

    const shown = try applyScopeArg(std.testing.allocator, &scope, &picker, "");
    try std.testing.expect(std.meta.activeTag(shown) == .show);
    try std.testing.expectEqual(@as(usize, 0), scope.items.len);

    _ = try applyScopeArg(std.testing.allocator, &scope, &picker, "all");
    try std.testing.expectEqual(@as(usize, 2), scope.items.len);
    try std.testing.expectEqualStrings("acme/acme-large", scope.items[1]);

    _ = try applyScopeArg(std.testing.allocator, &scope, &picker, "clear");
    try std.testing.expectEqual(@as(usize, 0), scope.items.len);
}

test "update empty prefix returns all" {
    const OhSnap = @import("ohsnap");
    const oh = OhSnap{};
    const cp = Picker.update("").?;
    const Snap = struct {
        n: u8,
        sel: u8,
    };
    try oh.snap(@src(),
        \\modes.tui.cmdpicker.test.update empty prefix returns all.Snap
        \\  .n: u8 = 42
        \\  .sel: u8 = 0
    ).expectEqual(Snap{
        .n = cp.n,
        .sel = cp.sel,
    });
}

test "update filters by prefix" {
    const OhSnap = @import("ohsnap");
    const oh = OhSnap{};
    const cp = Picker.update("co").?;
    const snap = try snapAlloc(std.testing.allocator, cp);
    defer std.testing.allocator.free(snap);
    try oh.snap(@src(),
        \\[]u8
        \\  "n=3 sel=0 scroll=0
        \\[0] compact
        \\[1] copy
        \\[2] cost"
    ).expectEqual(snap);
}

test "update ex matches exit and export" {
    const OhSnap = @import("ohsnap");
    const oh = OhSnap{};
    const cp = Picker.update("ex").?;
    const snap = try snapAlloc(std.testing.allocator, cp);
    defer std.testing.allocator.free(snap);
    try oh.snap(@src(),
        \\[]u8
        \\  "n=2 sel=0 scroll=0
        \\[0] exit
        \\[1] export"
    ).expectEqual(snap);
}

test "update no match returns null" {
    try std.testing.expect(Picker.update("zzz") == null);
}

test "update fuzzy fallback" {
    // "mdl" doesn't prefix-match any cmd, but fuzzy matches "model"
    const cp = Picker.update("mdl").?;
    try std.testing.expect(cp.n > 0);
    // "model" should be in the results
    var found = false;
    for (cp.matches[0..cp.n]) |idx| {
        if (std.mem.eql(u8, cmds[idx].name, "model")) found = true;
    }
    try std.testing.expect(found);
}

test "update exact match" {
    const OhSnap = @import("ohsnap");
    const oh = OhSnap{};
    const cp = Picker.update("help").?;
    const snap = try snapAlloc(std.testing.allocator, cp);
    defer std.testing.allocator.free(snap);
    try oh.snap(@src(),
        \\[]u8
        \\  "n=1 sel=0 scroll=0
        \\[0] help"
    ).expectEqual(snap);
}

test "up wraps to bottom" {
    const OhSnap = @import("ohsnap");
    const oh = OhSnap{};
    var cp = Picker.update("").?;
    cp.up();
    const Snap = struct {
        sel: usize,
        scroll: u8,
    };
    try oh.snap(@src(),
        \\modes.tui.cmdpicker.test.up wraps to bottom.Snap
        \\  .sel: usize = 41
        \\  .scroll: u8 = 37
    ).expectEqual(Snap{
        .sel = cp.sel,
        .scroll = cp.scroll,
    });
}

test "down wraps to top" {
    const OhSnap = @import("ohsnap");
    const oh = OhSnap{};
    var cp = Picker.update("ex").?; // 2 items
    cp.down(); // sel=1
    cp.down(); // wrap to 0
    const Snap = struct {
        sel: u8,
        scroll: u8,
    };
    try oh.snap(@src(),
        \\modes.tui.cmdpicker.test.down wraps to top.Snap
        \\  .sel: u8 = 0
        \\  .scroll: u8 = 0
    ).expectEqual(Snap{
        .sel = cp.sel,
        .scroll = cp.scroll,
    });
}

test "UXR2-39 pi's autocompleteMaxVisible limits the dropdown rows" {
    // pi's editor shows `autocompleteMaxVisible` rows at most
    // (`pi-tui/dist/components/editor.js:228`, `:268-269` clamps 3..20), and
    // pi's default is 5 (`core/settings-defaults.js:48`), which is pz's own
    // `max_vis`. `Ui.updatePreview` copies the run's value onto the picker.
    var cp = Picker.update("").?; // pi's commands
    try std.testing.expect(cp.n > 10);
    try std.testing.expectEqual(max_vis, cp.max_visible);
    // Five rows and pi's scroll line.
    try std.testing.expectEqual(@as(usize, 6), cp.visRows());
    cp.max_visible = 10;
    // Ten rows and the scroll line.
    try std.testing.expectEqual(@as(usize, 11), cp.visRows());
    // The selection stays inside the wider window: the visible rows are
    // scroll .. scroll + max_visible.
    var i: u8 = 0;
    while (i < 11) : (i += 1) cp.down();
    try std.testing.expect(cp.sel >= cp.scroll and cp.sel < cp.scroll + cp.max_visible);
}

test "down scrolls window" {
    const OhSnap = @import("ohsnap");
    const oh = OhSnap{};
    var cp = Picker.update("").?; // 22 items, max_vis=5
    var i: u8 = 0;
    while (i < max_vis) : (i += 1) cp.down();
    const Snap = struct {
        sel: u8,
        scroll: u8,
    };
    try oh.snap(@src(),
        \\modes.tui.cmdpicker.test.down scrolls window.Snap
        \\  .sel: u8 = 5
        \\  .scroll: u8 = 3
    ).expectEqual(Snap{
        .sel = cp.sel,
        .scroll = cp.scroll,
    });
}

test "up scrolls back" {
    const OhSnap = @import("ohsnap");
    const oh = OhSnap{};
    var cp = Picker.update("").?;
    var i: u8 = 0;
    while (i < max_vis + 2) : (i += 1) cp.down();
    while (i > 0) : (i -= 1) cp.up();
    const Snap = struct {
        sel: u8,
        scroll: u8,
    };
    try oh.snap(@src(),
        \\modes.tui.cmdpicker.test.up scrolls back.Snap
        \\  .sel: u8 = 0
        \\  .scroll: u8 = 0
    ).expectEqual(Snap{
        .sel = cp.sel,
        .scroll = cp.scroll,
    });
}

test "selected returns correct cmd" {
    const OhSnap = @import("ohsnap");
    const oh = OhSnap{};
    var cp = Picker.update("ex").?;
    const snap0 = try std.fmt.allocPrint(
        std.testing.allocator,
        "sel={}|scroll={}|pick={s}",
        .{ cp.sel, cp.scroll, cp.selected().name },
    );
    defer std.testing.allocator.free(snap0);
    cp.down();
    const snap1 = try std.fmt.allocPrint(
        std.testing.allocator,
        "sel={}|scroll={}|pick={s}",
        .{ cp.sel, cp.scroll, cp.selected().name },
    );
    defer std.testing.allocator.free(snap1);
    const snap = try std.fmt.allocPrint(std.testing.allocator, "{s}\n--\n{s}", .{ snap0, snap1 });
    defer std.testing.allocator.free(snap);
    try oh.snap(@src(),
        \\[]u8
        \\  "sel=0|scroll=0|pick=exit
        \\--
        \\sel=1|scroll=0|pick=export"
    ).expectEqual(snap);
}

test "renderDown selected row has arrow and bold" {
    const OhSnap = @import("ohsnap");
    const oh = OhSnap{};
    var frm = try Frame.init(std.testing.allocator, 50, 10);
    defer frm.deinit(std.testing.allocator);

    const cp = Picker.update("co").?; // 3 items, sel=0
    try cp.renderDown(&frm, 2, 50, 10);

    // First row (sel=0) at y=2: "→ /compact"
    const arrow = try frm.cell(0, 2);
    try std.testing.expect(arrow.style.bold);

    const slash = try frm.cell(2, 2);
    try std.testing.expect(slash.style.bold);

    // Second row (unselected) at y=3: "  /copy"
    const sp = try frm.cell(0, 3);
    const c2 = try frm.cell(3, 3);
    try std.testing.expect(!c2.style.bold);
    const Snap = struct {
        arrow: u21,
        slash: u21,
        sp: u21,
        c2: u21,
    };
    try oh.snap(@src(),
        \\modes.tui.cmdpicker.test.renderDown selected row has arrow and bold.Snap
        \\  .arrow: u21 = '→'
        \\  .slash: u21 = '/'
        \\  .sp: u21 = ' '
        \\  .c2: u21 = 'c'
    ).expectEqual(Snap{
        .arrow = arrow.cp,
        .slash = slash.cp,
        .sp = sp.cp,
        .c2 = c2.cp,
    });
}

test "renderDown description at col 32 when wide" {
    const OhSnap = @import("ohsnap");
    const oh = OhSnap{};
    var frm = try Frame.init(std.testing.allocator, 60, 10);
    defer frm.deinit(std.testing.allocator);

    const cp = Picker.update("help").?; // 1 item
    try cp.renderDown(&frm, 3, 60, 10);

    // desc "Show commands" at col 32, y=3
    const c = try frm.cell(32, 3);
    const Snap = struct {
        c: u21,
    };
    try oh.snap(@src(),
        \\modes.tui.cmdpicker.test.renderDown description at col 32 when wide.Snap
        \\  .c: u21 = 'S'
    ).expectEqual(Snap{
        .c = c.cp,
    });
}

test "renderDown no description when narrow" {
    const OhSnap = @import("ohsnap");
    const oh = OhSnap{};
    var frm = try Frame.init(std.testing.allocator, 35, 10);
    defer frm.deinit(std.testing.allocator);

    const cp = Picker.update("help").?;
    try cp.renderDown(&frm, 3, 35, 10);

    // At col 32 should be space (no desc rendered when w <= 40)
    const c = try frm.cell(32, 3);
    const Snap = struct {
        c: u21,
    };
    try oh.snap(@src(),
        \\modes.tui.cmdpicker.test.renderDown no description when narrow.Snap
        \\  .c: u21 = ' '
    ).expectEqual(Snap{
        .c = c.cp,
    });
}

// P-08 (pi 1.4.0, F.4): the command table carries pi's argument hint, and the
// picker shows it the way pi does.
test "PI140-P08-picker-argument-hint" {
    var frm = try Frame.init(std.testing.allocator, 90, 10);
    defer frm.deinit(std.testing.allocator);

    const cp = Picker.update("bug").?;
    try cp.renderDown(&frm, 3, 90, 10);

    // The hint "<description>" starts at col 32; the em dash and the space
    // follow it, then the description (pi's row).
    try std.testing.expectEqual(@as(u21, '<'), (try frm.cell(32, 3)).cp);
    try std.testing.expectEqual(@as(u21, '>'), (try frm.cell(44, 3)).cp);
    try std.testing.expectEqual(@as(u21, 0x2014), (try frm.cell(45, 3)).cp);
    try std.testing.expectEqual(@as(u21, 'R'), (try frm.cell(47, 3)).cp);
}

/// How many times `needle` appears in one frame row. The picker writes a row
/// codepoint by codepoint, so anything outside ASCII (pi's em dash) is folded
/// to `?` and can never spell an ASCII needle.
fn rowNeedleCount(frm: *const Frame, y: usize, needle: []const u8) !usize {
    var buf: [512]u8 = undefined;
    var n: usize = 0;
    var x: usize = 0;
    while (x < frm.w and n < buf.len) : (x += 1) {
        const cp = (try frm.cell(x, y)).cp;
        buf[n] = if (cp < 0x80) @as(u8, @intCast(cp)) else '?';
        n += 1;
    }
    const row = buf[0..n];
    var count: usize = 0;
    var i: usize = 0;
    while (i + needle.len <= row.len) {
        if (std.mem.eql(u8, row[i..][0..needle.len], needle)) {
            count += 1;
            i += needle.len;
        } else i += 1;
    }
    return count;
}

// UX-09 (the Pi-profile picker) and P-08 (pi 1.4.0's `/bug`) both carried pi's
// argument hint, as `hint` and as `arg_hint`. There is one field now, and each
// picker row spells the hint once.
test "the argument hint renders once in the picker" {
    var native_frm = try Frame.init(std.testing.allocator, 90, 10);
    defer native_frm.deinit(std.testing.allocator);
    const native = Picker.update("bug") orelse return error.TestUnexpectedResult;
    try native.renderDown(&native_frm, 3, 90, 10);
    try std.testing.expectEqual(@as(usize, 1), try rowNeedleCount(&native_frm, 3, "<description>"));

    var pi_frm = try Frame.init(std.testing.allocator, 90, 10);
    defer pi_frm.deinit(std.testing.allocator);
    const pi = Picker.updatePi("bug") orelse return error.TestUnexpectedResult;
    try pi.renderDown(&pi_frm, 3, 90, 10);
    try std.testing.expectEqual(@as(usize, 1), try rowNeedleCount(&pi_frm, 3, "<description>"));
}

// P-08: `/bug` is one row more, so the picker counts and scrolls with it.
test "PI140-P08-picker-row-count" {
    var cp = Picker.update("").?;
    try std.testing.expectEqual(cmds.len, cp.n);
    cp.up(); // wraps to the bottom
    try std.testing.expectEqual(cmds.len - 1, cp.sel);
    try std.testing.expectEqual(cmds.len - cp.max_visible, cp.scroll);
}

test "renderDown with limited height" {
    const OhSnap = @import("ohsnap");
    const oh = OhSnap{};
    var frm = try Frame.init(std.testing.allocator, 50, 4);
    defer frm.deinit(std.testing.allocator);

    const cp = Picker.update("").?; // 22 items, only 2 rows available (h=4, start=2)
    try cp.renderDown(&frm, 2, 50, 4);

    // Should render 2 rows at y=2,3
    const c = try frm.cell(2, 2);
    const Snap = struct {
        c: u21,
    };
    try oh.snap(@src(),
        \\modes.tui.cmdpicker.test.renderDown with limited height.Snap
        \\  .c: u21 = '/'
    ).expectEqual(Snap{
        .c = c.cp,
    });
}

test "renderDown scroll indicator shown" {
    const OhSnap = @import("ohsnap");
    const oh = OhSnap{};
    var frm = try Frame.init(std.testing.allocator, 50, 10);
    defer frm.deinit(std.testing.allocator);

    const cp = Picker.update("").?; // 22 items > max_vis=5
    try cp.renderDown(&frm, 1, 50, 10);

    // 5 item rows at y=1..5, scroll indicator at y=6: "  (1/22)"
    const c0 = try frm.cell(2, 6);
    const Snap = struct {
        c0: u21,
    };
    try oh.snap(@src(),
        \\modes.tui.cmdpicker.test.renderDown scroll indicator shown.Snap
        \\  .c0: u21 = '('
    ).expectEqual(Snap{
        .c0 = c0.cp,
    });
}

test "visRows accounts for scroll indicator" {
    const OhSnap = @import("ohsnap");
    const oh = OhSnap{};
    const cp = Picker.update("").?; // 22 items
    const cp2 = Picker.update("ex").?;
    const Snap = struct {
        all: usize,
        ex: usize,
    };
    try oh.snap(@src(),
        \\modes.tui.cmdpicker.test.visRows accounts for scroll indicator.Snap
        \\  .all: usize = 6
        \\  .ex: usize = 2
    ).expectEqual(Snap{
        .all = cp.visRows(),
        .ex = cp2.visRows(),
    });
}

test "updateArgs filters by prefix" {
    const OhSnap = @import("ohsnap");
    const oh = OhSnap{};
    const items = [_][]const u8{ "anthropic", "openai", "google" };
    const cp = Picker.updateArgs(&items, "an").?;
    const snap = try snapAlloc(std.testing.allocator, cp);
    defer std.testing.allocator.free(snap);
    try oh.snap(@src(),
        \\[]u8
        \\  "n=1 sel=0 scroll=0
        \\[0] anthropic"
    ).expectEqual(snap);
}

test "updateArgs empty prefix returns all" {
    const OhSnap = @import("ohsnap");
    const oh = OhSnap{};
    const items = [_][]const u8{ "anthropic", "openai", "google" };
    const cp = Picker.updateArgs(&items, "").?;
    const Snap = struct {
        n: u8,
        sel: u8,
    };
    try oh.snap(@src(),
        \\modes.tui.cmdpicker.test.updateArgs empty prefix returns all.Snap
        \\  .n: u8 = 3
        \\  .sel: u8 = 0
    ).expectEqual(Snap{
        .n = cp.n,
        .sel = cp.sel,
    });
}

test "updateArgs no match returns null" {
    const items = [_][]const u8{ "anthropic", "openai", "google" };
    try std.testing.expect(Picker.updateArgs(&items, "zzz") == null);
}

test "updateArgs renders without slash" {
    const OhSnap = @import("ohsnap");
    const oh = OhSnap{};
    const items = [_][]const u8{ "all", "none", "read" };
    const cp = Picker.updateArgs(&items, "").?;

    var frm = try Frame.init(std.testing.allocator, 40, 10);
    defer frm.deinit(std.testing.allocator);
    try cp.renderDown(&frm, 1, 40, 10);

    // First row at y=1: "→ all" (no slash)
    const arrow = try frm.cell(0, 1);
    // 'a' at col 2 (no slash)
    const a = try frm.cell(2, 1);
    const Snap = struct {
        arrow: u21,
        a: u21,
    };
    try oh.snap(@src(),
        \\modes.tui.cmdpicker.test.updateArgs renders without slash.Snap
        \\  .arrow: u21 = '→'
        \\  .a: u21 = 'a'
    ).expectEqual(Snap{
        .arrow = arrow.cp,
        .a = a.cp,
    });
}

test "updateModels empty prefix lists every model" {
    const OhSnap = @import("ohsnap");
    const oh = OhSnap{};
    const models = [_]ModelEntry{
        .{ .provider = "anthropic", .id = "claude-opus-4-6" },
        .{ .provider = "openai", .id = "gpt-4o" },
        .{ .provider = "openai", .id = "gpt-4o-mini" },
    };
    const cp = Picker.updateModels(&models, "").?;
    const snap = try snapAlloc(std.testing.allocator, cp);
    defer std.testing.allocator.free(snap);
    try oh.snap(@src(),
        \\[]u8
        \\  "n=3 sel=0 scroll=0
        \\[0] anthropic/claude-opus-4-6
        \\[1] openai/gpt-4o
        \\[2] openai/gpt-4o-mini"
    ).expectEqual(snap);
}

test "updateModels filters on provider prefix" {
    const OhSnap = @import("ohsnap");
    const oh = OhSnap{};
    const models = [_]ModelEntry{
        .{ .provider = "anthropic", .id = "claude-opus-4-6" },
        .{ .provider = "openai", .id = "gpt-4o" },
        .{ .provider = "openai", .id = "gpt-4o-mini" },
    };
    const cp = Picker.updateModels(&models, "open").?;
    const snap = try snapAlloc(std.testing.allocator, cp);
    defer std.testing.allocator.free(snap);
    try oh.snap(@src(),
        \\[]u8
        \\  "n=2 sel=0 scroll=0
        \\[0] openai/gpt-4o
        \\[1] openai/gpt-4o-mini"
    ).expectEqual(snap);
}

test "updateModels filters on provider/id prefix" {
    const OhSnap = @import("ohsnap");
    const oh = OhSnap{};
    const models = [_]ModelEntry{
        .{ .provider = "anthropic", .id = "claude-opus-4-6" },
        .{ .provider = "anthropic", .id = "claude-haiku-4-5" },
        .{ .provider = "openai", .id = "gpt-4o" },
    };
    const cp = Picker.updateModels(&models, "anthropic/claude-h").?;
    const snap = try snapAlloc(std.testing.allocator, cp);
    defer std.testing.allocator.free(snap);
    try oh.snap(@src(),
        \\[]u8
        \\  "n=1 sel=0 scroll=0
        \\[0] anthropic/claude-haiku-4-5"
    ).expectEqual(snap);
}

test "updateModels no match returns null" {
    const models = [_]ModelEntry{
        .{ .provider = "anthropic", .id = "claude-opus-4-6" },
        .{ .provider = "openai", .id = "gpt-4o" },
    };
    try std.testing.expect(Picker.updateModels(&models, "zzz") == null);
}

test "modelPrefixMatch requires the provider/id separator" {
    const openai = ModelEntry{ .provider = "openai", .id = "gpt-4o" };
    const anthropic = ModelEntry{ .provider = "anthropic", .id = "claude-opus-4-6" };
    try std.testing.expect(modelPrefixMatch(openai, ""));
    try std.testing.expect(modelPrefixMatch(openai, "open"));
    try std.testing.expect(modelPrefixMatch(openai, "openai"));
    try std.testing.expect(modelPrefixMatch(openai, "openai/"));
    try std.testing.expect(modelPrefixMatch(openai, "openai/g"));
    try std.testing.expect(modelPrefixMatch(openai, "openai/gpt-4o"));
    // Running into the id without the separator is not a label prefix.
    try std.testing.expect(!modelPrefixMatch(openai, "openai-g"));
    try std.testing.expect(!modelPrefixMatch(openai, "openz"));
    try std.testing.expect(!modelPrefixMatch(anthropic, "open"));
    try std.testing.expect(modelPrefixMatch(anthropic, "anthropic/c"));
    try std.testing.expect(!modelPrefixMatch(anthropic, "anthropic-c"));
}

test "updateModels empty source returns null" {
    try std.testing.expect(Picker.updateModels(&.{}, "") == null);
}

// A models.json provider has to be listed exactly like a built-in one: the
// caller supplies the entries, the picker only knows "provider/id".
test "updateModels renders a custom provider entry" {
    const models = [_]ModelEntry{
        .{ .provider = "anthropic", .id = "claude-opus-4-6" },
        .{ .provider = "ollama", .id = "qwen3-coder:30b" },
    };
    const cp = Picker.updateModels(&models, "ollama").?;
    try std.testing.expectEqual(@as(u8, 1), cp.n);

    const picked = cp.selectedModel().?;
    try std.testing.expectEqualStrings("ollama", picked.provider);
    try std.testing.expectEqualStrings("qwen3-coder:30b", picked.id);

    var frm = try Frame.init(std.testing.allocator, 40, 6);
    defer frm.deinit(std.testing.allocator);
    try cp.renderDown(&frm, 1, 40, 6);

    // Row y=1 reads "→ ollama/qwen3-coder:30b": the arrow is at col 0, the
    // first provider byte at col 2, the provider/id separator at col 8, and
    // the last byte of the custom id lands at col 23, so the id is drawn out
    // in full and no leading command slash is inserted.
    try std.testing.expectEqual(@as(u21, 0x2192), (try frm.cell(0, 1)).cp);
    try std.testing.expectEqual(@as(u21, 'o'), (try frm.cell(2, 1)).cp);
    try std.testing.expectEqual(@as(u21, '/'), (try frm.cell(8, 1)).cp);
    try std.testing.expectEqual(@as(u21, 'q'), (try frm.cell(9, 1)).cp);
    try std.testing.expectEqual(@as(u21, 'b'), (try frm.cell(23, 1)).cp);
}

test "updateModels fuzzy fallback ranks by score" {
    const OhSnap = @import("ohsnap");
    const oh = OhSnap{};
    const models = [_]ModelEntry{
        .{ .provider = "anthropic", .id = "claude-opus-4-6" },
        .{ .provider = "openai", .id = "gpt-4o" },
    };
    // "4" prefixes neither label, so both come from the fuzzy fallback.
    // "gpt-4o" reaches the '4' earlier (-9) than "claude-opus-4-6" (-8), so it
    // ranks first even though it is listed second.
    const cp = Picker.updateModels(&models, "4").?;
    const snap = try snapAlloc(std.testing.allocator, cp);
    defer std.testing.allocator.free(snap);
    try oh.snap(@src(),
        \\[]u8
        \\  "n=2 sel=0 scroll=0
        \\[0] openai/gpt-4o
        \\[1] anthropic/claude-opus-4-6"
    ).expectEqual(snap);
}

test "updateModels navigation wraps like the command picker" {
    const models = [_]ModelEntry{
        .{ .provider = "anthropic", .id = "claude-opus-4-6" },
        .{ .provider = "openai", .id = "gpt-4o" },
        .{ .provider = "openai", .id = "gpt-4o-mini" },
    };
    var cp = Picker.updateModels(&models, "").?;
    try std.testing.expectEqual(@as(u8, 0), cp.sel);
    cp.up();
    try std.testing.expectEqual(@as(u8, 2), cp.sel);
    cp.down();
    try std.testing.expectEqual(@as(u8, 0), cp.sel);
    try std.testing.expectEqual(@as(usize, 3), cp.visRows());
}

test "selectedModel returns provider and id" {
    const OhSnap = @import("ohsnap");
    const oh = OhSnap{};
    const models = [_]ModelEntry{
        .{ .provider = "anthropic", .id = "claude-opus-4-6" },
        .{ .provider = "openai", .id = "gpt-4o" },
    };
    var cp = Picker.updateModels(&models, "").?;
    const first = cp.selectedModel().?;
    const snap0 = try std.fmt.allocPrint(
        std.testing.allocator,
        "{s}/{s}",
        .{ first.provider, first.id },
    );
    defer std.testing.allocator.free(snap0);
    cp.down();
    const second = cp.selectedModel().?;
    const snap1 = try std.fmt.allocPrint(
        std.testing.allocator,
        "{s}/{s}",
        .{ second.provider, second.id },
    );
    defer std.testing.allocator.free(snap1);
    const snap = try std.fmt.allocPrint(std.testing.allocator, "{s}\n--\n{s}", .{ snap0, snap1 });
    defer std.testing.allocator.free(snap);
    try oh.snap(@src(),
        \\[]u8
        \\  "anthropic/claude-opus-4-6
        \\--
        \\openai/gpt-4o"
    ).expectEqual(snap);
}

test "selectedModel is null outside model mode" {
    const cp = Picker.update("").?;
    try std.testing.expect(cp.selectedModel() == null);
    const items = [_][]const u8{ "read", "write" };
    const argp = Picker.updateArgs(&items, "").?;
    try std.testing.expect(argp.selectedModel() == null);
}

test "updateModels renders provider/id without a command slash" {
    const OhSnap = @import("ohsnap");
    const oh = OhSnap{};
    const models = [_]ModelEntry{
        .{ .provider = "anthropic", .id = "claude-opus-4-6" },
        .{ .provider = "openai", .id = "gpt-4o" },
    };
    const cp = Picker.updateModels(&models, "openai").?;
    var frm = try Frame.init(std.testing.allocator, 40, 10);
    defer frm.deinit(std.testing.allocator);
    try cp.renderDown(&frm, 1, 40, 10);

    // Row at y=1 reads "→ openai/gpt-4o": the '/' at col 8 is the provider/id
    // separator, so there is no leading '/' of a command name.
    const arrow = try frm.cell(0, 1);
    const first_ch = try frm.cell(2, 1);
    const sep = try frm.cell(8, 1);
    const after_sep = try frm.cell(9, 1);
    const Snap = struct {
        arrow: u21,
        first_ch: u21,
        sep: u21,
        after_sep: u21,
    };
    try oh.snap(@src(),
        \\modes.tui.cmdpicker.test.updateModels renders provider/id without a command slash.Snap
        \\  .arrow: u21 = '→'
        \\  .first_ch: u21 = 'o'
        \\  .sep: u21 = '/'
        \\  .after_sep: u21 = 'g'
    ).expectEqual(Snap{
        .arrow = arrow.cp,
        .first_ch = first_ch.cp,
        .sep = sep.cp,
        .after_sep = after_sep.cp,
    });
}

test "updateModels oversized label still matches by prefix but not fuzzy" {
    var long_id: [max_label]u8 = undefined;
    @memset(&long_id, 'z');
    const models = [_]ModelEntry{.{ .provider = "p", .id = &long_id }};
    // Prefix matching is field-wise, so it stays exact for a long id.
    try std.testing.expectEqual(@as(u8, 1), Picker.updateModels(&models, "p/z").?.n);
    // The fuzzy fallback needs a materialised label and skips oversized ones.
    try std.testing.expect(Picker.updateModels(&models, "zzz") == null);
}

// -- UX-09: the Pi-profile slash picker is pi's list --

test "UX09 pi-profile slash picker includes PZ keyboard settings after the Pi commands" {
    const cp = Picker.updatePi("") orelse return error.TestUnexpectedResult;
    // Voice follows the existing PZ commands.
    try std.testing.expectEqual(@as(u8, 32), cp.n);
    // Keep the order of Pi and all existing PZ commands stable.
    const want = [_][]const u8{
        "settings", "model",     "tree",    "thinking", "scoped-models", "export",
        "import",   "share",     "bug",     "copy",     "name",          "session",
        "changelog", "hotkeys",  "fork",    "clone",    "trust",         "login",
        "logout",   "new",       "compact", "resume",   "reload",        "quit",
        "llama",    "mcp",      "keys",      "image",       "startup", "goal", "private", "voice",
    };
    for (want, 0..) |name, i| {
        try std.testing.expectEqualStrings(name, pi_cmds[cp.matches[i]].name);
    }
    // Five visible rows plus pi's counter.
    try std.testing.expectEqual(@as(usize, 6), cp.visRows());
}

test "P27 the Pi picker lists the pi-worktree commands only when the profile has the package" {
    // A profile that does not install `pi-worktree` has no such command, in pi
    // or in pz: nothing matches, not even the prefix.
    const absent = Picker.updatePiWith("worktree", .{}) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u8, 0), absent.n);
    try std.testing.expectEqual(@as(usize, 1), absent.visRows()); // pi's "No matching commands" line
    for (pi_cmds) |cmd| {
        if (!cmd.worktree) continue;
        if (Picker.updatePi(cmd.name)) |other| {
            for (other.matches[0..other.n]) |m| {
                try std.testing.expect(!std.mem.eql(u8, pi_cmds[m].name, cmd.name));
            }
        }
    }

    // With the package the four commands are in pi's list, after pi's own.
    const installed = Picker.updatePiWith("worktree", .{ .worktree = true }) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u8, 4), installed.n);
    var found: [4]bool = @splat(false);
    const names = [_][]const u8{ "worktree", "worktree-create", "worktree-destroy", "worktree-list" };
    for (installed.matches[0..installed.n]) |m| {
        const row = pi_cmds[m];
        try std.testing.expect(row.worktree);
        for (names, 0..) |name, i| {
            if (std.mem.eql(u8, name, row.name)) found[i] = true;
        }
    }
    try std.testing.expectEqualSlices(bool, &.{ true, true, true, true }, &found);
    // An empty query lists pi's whole table including the extension's rows.
    const all = Picker.updatePiWith("", .{ .worktree = true }) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u8, 36), all.n);
    try std.testing.expectEqualStrings("worktree-list", pi_cmds[all.matches[all.n - 1]].name);

    // A native pz run has the four commands in its own picker.
    const native = Picker.update("worktree") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u8, 4), native.n);
}

// P20 part B: the nineteen `pi-subagents` commands are pi's picker rows only
// when the profile loads the package, the way an extension's commands exist
// only while its extension is loaded.
test "CMDPICKER P20B the pi picker lists the nineteen subagents commands only with the package" {
    // A profile that does not load `pi-subagents` has no such command.
    const absent = Picker.updatePiWith("subagents-doctor", .{});
    try std.testing.expect(absent == null or absent.?.n == 0);
    // With the package the row is there, with the package's description.
    const row = Picker.updatePiWith("subagents-doctor", .{ .subagents = true }) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u8, 1), row.n);
    try std.testing.expectEqualStrings("subagents-doctor", pi_cmds[row.matches[0]].name);
    try std.testing.expect(pi_cmds[row.matches[0]].subagents);
    try std.testing.expectEqualStrings("Show subagent diagnostics", pi_cmds[row.matches[0]].desc);
    // The package's nineteen rows and pz's `/workflows` sit after pi's own and
    // the worktree rows.
    const all = Picker.updatePiWith("", .{ .subagents = true }) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u8, 52), all.n);
    try std.testing.expectEqualStrings("subagents-watchdog", pi_cmds[all.matches[all.n - 1]].name);
    // The picker's rows are exactly the module's nineteen names.
    var seen: usize = 0;
    for (pi_cmds) |cmd| {
        if (!cmd.subagents) continue;
        seen += 1;
        var buf: [512]u8 = undefined;
        const described = describe(cmd, &buf);
        if (cmd.hint.len != 0) {
            try std.testing.expect(std.mem.indexOf(u8, described, " — ") != null);
        }
    }
    try std.testing.expectEqual(@as(usize, 20), seen);
    // The hint is the usage syntax the package's own handler prints.
    const steer = Picker.updatePiWith("subagents-steer", .{ .subagents = true }) orelse return error.TestUnexpectedResult;
    var buf: [512]u8 = undefined;
    try std.testing.expectEqualStrings(
        "<run-id> [--child <child-id>] <message> — Steer a live async subagent run with a message, or one child of it with --child <child-id>",
        describe(pi_cmds[steer.matches[0]], &buf),
    );
    // Both packages loaded: the whole table fits the picker.
    const both = Picker.updatePiWith("", .{ .subagents = true, .worktree = true, .plan = true, .undo = true }) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u8, 59), both.n);
}

test "UX09 pi-profile slash picker shows pi's descriptions and argument hints" {    const model = Picker.updatePi("model") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("model", pi_cmds[model.matches[0]].name);
    var buf: [256]u8 = undefined;
    try std.testing.expectEqualStrings(
        "<provider/model> — Select model (opens selector UI)",
        describe(pi_cmds[model.matches[0]], &buf),
    );
    var plain: [256]u8 = undefined;
    try std.testing.expectEqualStrings("[search] — Open settings", describe(pi_cmds[0], &plain));
}

test "UX09 pi-profile slash picker keeps pi's match order" {
    // Captured from pi 1.4.0: `/mo` -> model, scoped-models, import;
    // `/s` -> settings, scoped-models, share, session, resume (1/7).
    const mo = Picker.updatePi("mo") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u8, 3), mo.n);
    try std.testing.expectEqualStrings("model", pi_cmds[mo.matches[0]].name);
    try std.testing.expectEqualStrings("scoped-models", pi_cmds[mo.matches[1]].name);
    try std.testing.expectEqualStrings("import", pi_cmds[mo.matches[2]].name);

    const s = Picker.updatePi("s") orelse return error.TestUnexpectedResult;
    // pz's rows add `keys` and (batch 4) `startup`.
    try std.testing.expectEqual(@as(u8, 9), s.n);
    // pi's own rows keep pi's order; pz's `startup` (batch 4) ranks by the
    // same rule and lands before `resume`.
    const first = [_][]const u8{ "settings", "scoped-models", "share", "session", "startup", "resume" };
    for (first, 0..) |name, i| {
        try std.testing.expectEqualStrings(name, pi_cmds[s.matches[i]].name);
    }
}

test "UX09 pi-profile slash picker renders pi's columns and counter" {
    const t = theme_mod.get();
    var frm = try Frame.init(std.testing.allocator, 120, 12);
    defer frm.deinit(std.testing.allocator);
    const cp = Picker.updatePi("") orelse return error.TestUnexpectedResult;
    try cp.renderDown(&frm, 3, 120, 12);
    // "→ settings" and its description at col 17: the two-column prefix, the
    // widest label (scoped-models, 13) and pi's two-space gap.
    try std.testing.expectEqual(@as(u21, 0x2192), (try frm.cell(0, 3)).cp);
    try std.testing.expectEqual(@as(u21, 's'), (try frm.cell(2, 3)).cp);
    try std.testing.expectEqual(@as(u21, '['), (try frm.cell(17, 3)).cp);
    // The names carry no leading slash; the hint opens the second row.
    try std.testing.expectEqual(@as(u21, ' '), (try frm.cell(0, 4)).cp);
    try std.testing.expectEqual(@as(u21, 'm'), (try frm.cell(2, 4)).cp);
    try std.testing.expectEqual(@as(u21, '<'), (try frm.cell(17, 4)).cp);
    // The hint and the description are joined by one em dash cell at col 34,
    // and the description continues right after it (pi: "—"@34, "Select"@36).
    try std.testing.expectEqual(@as(u21, 0x2014), (try frm.cell(34, 4)).cp);
    try std.testing.expectEqual(@as(u21, 'S'), (try frm.cell(36, 4)).cp);
    // Five rows, then pi's counter at col 2.
    try std.testing.expectEqual(@as(u21, '('), (try frm.cell(2, 8)).cp);
    try std.testing.expectEqual(@as(u21, '1'), (try frm.cell(3, 8)).cp);
    try std.testing.expectEqual(@as(u21, '3'), (try frm.cell(5, 8)).cp);
    // 32 rows including the local dictation command.
    try std.testing.expectEqual(@as(u21, '2'), (try frm.cell(6, 8)).cp);
    // The selected row is pi's accent; the description is muted.
    try std.testing.expect(std.meta.eql(t.accent, (try frm.cell(2, 3)).style.fg));
    try std.testing.expect(std.meta.eql(t.accent, (try frm.cell(17, 3)).style.fg));
    try std.testing.expect(std.meta.eql(t.muted, (try frm.cell(17, 4)).style.fg));
}

test "UX09 pi-profile slash picker column follows the matches" {
    var frm = try Frame.init(std.testing.allocator, 120, 12);
    defer frm.deinit(std.testing.allocator);
    // /re matches resume, reload, tree, share, private: the widest label is 7,
    // plus the gap it is 9, clamped up to pi's 12-column minimum, so the
    // description starts at col 14 and all five rows fit without a counter.
    const cp = Picker.updatePi("re") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u8, 5), cp.n);
    try std.testing.expectEqual(@as(usize, 5), cp.visRows());
    try cp.renderDown(&frm, 3, 120, 12);
    try std.testing.expectEqual(@as(u21, 'R'), (try frm.cell(14, 3)).cp);
    try std.testing.expectEqual(@as(u21, ' '), (try frm.cell(2, 8)).cp);
}

// -- UX-10: the Pi-profile slash menu completes like pi's --

test "PZZ session report aliases complete in both layouts without changing the empty Pi list" {
    const menu = Picker.updatePiWith("", .{ .plan = true, .undo = true }).?;
    for (menu.matches[0..menu.n]) |idx| try std.testing.expect(idx < pi_alias_start);
    for (session_aliases) |cmd| {
        for ([_]usize{ 2, 3 }) |length| {
            const prefix = cmd.name[0..length];
            for ([_]?Picker{ Picker.updatePi(prefix), Picker.update(prefix) }) |maybe| {
                var found = false;
                if (maybe) |results| {
                    for (results.matches[0..results.n]) |idx| {
                        if (std.mem.eql(u8, results.table()[idx].name, cmd.name)) found = true;
                    }
                }
                try std.testing.expectEqual(length == 3, found);
            }
        }
        for ([_][]const u8{ cmd.name[0..4], cmd.name }) |prefix| {
            const pi = Picker.updatePiWith(prefix, .{ .plan = true }).?;
            try std.testing.expect(pi.n > 0);
            try std.testing.expectEqualStrings(cmd.name, pi.selected().name);
            const native = Picker.update(prefix).?;
            try std.testing.expectEqualStrings(cmd.name, native.selected().name);
        }
    }
}

test "UX10 pi-profile slash menu highlights the exact match, then the first prefix match" {
    // pi's `getBestAutocompleteMatchIndex` (pi-tui editor.js:1860): the row
    // whose value is the query wins, else the first row that starts with it,
    // else the first (fuzzy) match.
    const exact = Picker.updatePi("model") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("model", pi_cmds[exact.matches[exact.sel]].name);
    // "login" is the first row that starts with "logi"; "logout" does not
    // match the query at all.
    const prefix = Picker.updatePi("logi") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("login", pi_cmds[prefix.matches[prefix.sel]].name);
    // No row starts with "mdl": the first fuzzy match wins.
    const fuzzy = Picker.updatePi("mdl") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("model", pi_cmds[fuzzy.matches[fuzzy.sel]].name);
}

test "UX10 pi-profile slash menu shows pi's empty line when nothing matches" {
    const t = theme_mod.get();
    var frm = try Frame.init(std.testing.allocator, 120, 12);
    defer frm.deinit(std.testing.allocator);
    const cp = Picker.updatePi("zzz") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u8, 0), cp.n);
    // pi's SelectList draws one line for an empty list: "  No matching
    // commands", in the muted colour, and no counter under it.
    try std.testing.expectEqual(@as(usize, 1), cp.visRows());
    try cp.renderDown(&frm, 3, 120, 12);
    try std.testing.expectEqual(@as(u21, ' '), (try frm.cell(0, 3)).cp);
    try std.testing.expectEqual(@as(u21, ' '), (try frm.cell(1, 3)).cp);
    try std.testing.expectEqual(@as(u21, 'N'), (try frm.cell(2, 3)).cp);
    try std.testing.expectEqual(@as(u21, 's'), (try frm.cell(21, 3)).cp);
    try std.testing.expect(std.meta.eql(t.muted, (try frm.cell(2, 3)).style.fg));
    // No counter row under the empty line.
    try std.testing.expectEqual(@as(u21, ' '), (try frm.cell(2, 4)).cp);
}

// -- CMD-PICKER: the plugin commands a Pi-profile run answers by typing --

test "CMDPICK the Pi picker lists plan, plan:status and undo only while their plugin is active" {
    // Pi's own list: no plugin is active, so no plugin command is offered.
    const none = Picker.updatePi("") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u8, 32), none.n);
    for (0..none.n) |i| {
        const name = pi_all_cmds[none.matches[i]].name;
        try std.testing.expect(!std.mem.eql(u8, name, "plan"));
        try std.testing.expect(!std.mem.eql(u8, name, "plan:status"));
        try std.testing.expect(!std.mem.eql(u8, name, "undo"));
    }
    // A typed line still works in every Pi-profile run; the picker only has to
    // discover it when the plugin that registers it is loaded (P24, P26). A
    // query with no match is pi's empty list, not a closed menu.
    const no_plan = Picker.updatePi("plan") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u8, 0), no_plan.n);
    const no_undo = Picker.updatePi("undo") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u8, 0), no_undo.n);
}

test "CMDPICK both plugins append pi's plugin commands to pi's own list" {
    const both = Picker.updatePiWith("", .{ .plan = true, .undo = true }) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u8, 35), both.n);
    const want = [_][]const u8{
        "settings", "model",     "tree",    "thinking", "scoped-models", "export",
        "import",   "share",     "bug",     "copy",     "name",          "session",
        "changelog", "hotkeys",  "fork",    "clone",    "trust",         "login",
        "logout",   "new",       "compact", "resume",   "reload",        "quit",
        "llama",    "mcp",      "keys",      "image",       "startup", "goal", "private", "voice", "plan",    "plan:status", "undo",
    };
    for (want, 0..) |name, i| try std.testing.expectEqualStrings(name, pi_all_cmds[both.matches[i]].name);
    // Only the loaded plugin's commands appear.
    const plan_only = Picker.updatePiWith("", .{ .plan = true }) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u8, 34), plan_only.n);
    try std.testing.expectEqualStrings("plan", pi_all_cmds[plan_only.matches[32]].name);
    try std.testing.expectEqualStrings("plan:status", pi_all_cmds[plan_only.matches[33]].name);
    const no_undo = Picker.updatePiWith("undo", .{ .plan = true }) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u8, 0), no_undo.n);
    const undo_only = Picker.updatePiWith("undo", .{ .undo = true }) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u8, 1), undo_only.n);
    try std.testing.expectEqualStrings("undo", pi_all_cmds[undo_only.matches[0]].name);
}

test "CMDPICK the plugin commands carry pi's descriptions" {
    var buf: [256]u8 = undefined;
    const plan = Picker.updatePiWith("plan", .{ .plan = true }) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("plan", pi_all_cmds[plan.matches[0]].name);
    try std.testing.expectEqualStrings("plan:status", pi_all_cmds[plan.matches[1]].name);
    // An exact name wins the selection, as for pi's own commands.
    try std.testing.expectEqual(@as(u8, 0), plan.sel);
    // `pi-plan@0.1.1` `extensions/plan/index.ts:135` and `:140`, verbatim.
    try std.testing.expectEqualStrings("Toggle plan mode (read-only exploration)", describe(pi_all_cmds[plan.matches[0]], &buf));
    try std.testing.expectEqualStrings("Show current plan and progress", describe(pi_all_cmds[plan.matches[1]], &buf));
    const undo = Picker.updatePiWith("undo", .{ .undo = true }) orelse return error.TestUnexpectedResult;
    // `pi-undo@0.1.0` `index.ts:40`, verbatim.
    try std.testing.expectEqualStrings("Undo the last user turn (usage: /undo [n])", describe(pi_all_cmds[undo.matches[0]], &buf));
}

test "CMDPICK the pi-worktree rows carry the package's descriptions and hints" {
    var buf: [512]u8 = undefined;
    // `pi-worktree@1.3.3` `extensions/worktree.ts:436`, `:466`, `:471`, `:476`.
    const cases = [_]struct { prefix: []const u8, name: []const u8, hint: []const u8, desc: []const u8, shown: []const u8 }{
        .{ .prefix = "worktree", .name = "worktree", .hint = "[name]", .desc = worktree_desc, .shown = "[name] \u{2014} Git worktree management. Usage: /worktree [name], /worktree create [name], /worktree destroy <name>, /worktree list" },
        .{ .prefix = "worktree-c", .name = "worktree-create", .hint = "[name]", .desc = worktree_create_desc, .shown = "[name] \u{2014} Create a new git worktree (shortcut for /worktree create)" },
        .{ .prefix = "worktree-d", .name = "worktree-destroy", .hint = "<name>", .desc = worktree_destroy_desc, .shown = "<name> \u{2014} Destroy a git worktree (shortcut for /worktree destroy)" },
        .{ .prefix = "worktree-l", .name = "worktree-list", .hint = "", .desc = worktree_list_desc, .shown = "List all git worktrees (shortcut for /worktree list)" },
    };
    for (cases) |case| {
        const hit = Picker.updatePiWith(case.prefix, .{ .worktree = true }) orelse return error.TestUnexpectedResult;
        var found = false;
        for (hit.matches[0..hit.n]) |index| {
            if (!std.mem.eql(u8, pi_all_cmds[index].name, case.name)) continue;
            found = true;
            try std.testing.expectEqualStrings(case.hint, pi_all_cmds[index].hint);
            try std.testing.expectEqualStrings(case.desc, pi_all_cmds[index].desc);
            try std.testing.expectEqualStrings(case.shown, describe(pi_all_cmds[index], &buf));
        }
        try std.testing.expect(found);
    }
}

test "P17 the Pi picker lists the four blackhole commands only with the package" {
    const names = [_][]const u8{ "blackhole", "blackhole-memory", "blackhole-recall", "blackhole-export" };
    // Without the package, none of the four exists: the picker's only match for
    // `blackhole` is pi's own description column staying empty.
    for (names) |name| {
        const absent = Picker.updatePiWith(name, .{});
        if (absent) |rows| {
            for (rows.matches[0..rows.n]) |index| {
                try std.testing.expect(!std.mem.eql(u8, pi_all_cmds[index].name, name));
            }
        }
    }
    // With the package, each row is in pi's list with the package's own
    // description (`src/commands/pi-vcc.ts:29-32`, `memory.ts:116-118`,
    // `vcc-recall.ts:51-52`, `blackhole-export.ts:19-20`).
    for (names) |name| {
        const rows = Picker.updatePiWith(name, .{ .blackhole = true }) orelse return error.TestUnexpectedResult;
        var found = false;
        for (rows.matches[0..rows.n]) |index| {
            if (!std.mem.eql(u8, pi_all_cmds[index].name, name)) continue;
            found = true;
            try std.testing.expect(pi_all_cmds[index].blackhole);
        }
        try std.testing.expect(found);
    }
    const status = Picker.updatePiWith("blackhole-memory", .{ .blackhole = true }) orelse return error.TestUnexpectedResult;
    const row = pi_all_cmds[status.matches[0]];
    try std.testing.expectEqualStrings("blackhole-memory", row.name);
    try std.testing.expectEqualStrings(blackhole_cmd.memory_description, row.desc);
    try std.testing.expectEqualStrings("[status|view|full]", row.hint);
    var buf: [256]u8 = undefined;
    try std.testing.expectEqualStrings(
        "[status|view|full] — Show memory pipeline status & token counters. /blackhole-memory [view] visible observations & reflections, [full] complete recorded memory (copies to clipboard).",
        describe(row, &buf),
    );
}

test "P25 the Pi picker lists /simplify only when the profile has the package" {
    // A profile that does not install `pi-simplify` has no such command, in pi
    // or in pz: nothing matches, not even the name.
    const absent = Picker.updatePiWith("simplify", .{}) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u8, 0), absent.n);
    try std.testing.expectEqual(@as(usize, 1), absent.visRows()); // pi's "No matching commands" line
    for (pi_cmds) |cmd| {
        if (!cmd.simplify) continue;
        try std.testing.expectEqualStrings("simplify", cmd.name);
        if (Picker.updatePi(cmd.name)) |other| {
            for (other.matches[0..other.n]) |m| {
                try std.testing.expect(!std.mem.eql(u8, pi_cmds[m].name, cmd.name));
            }
        }
    }

    // With the package the row is in pi's list, after pi's own commands, with
    // the package's description and no hint (it registers none).
    const installed = Picker.updatePiWith("simplify", .{ .simplify = true }) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u8, 1), installed.n);
    const row = pi_cmds[installed.matches[0]];
    try std.testing.expectEqualStrings("simplify", row.name);
    try std.testing.expectEqualStrings(simplify_desc, row.desc);
    try std.testing.expectEqual(@as(usize, 0), row.hint.len);
    var buf: [256]u8 = undefined;
    try std.testing.expectEqualStrings(
        "Review recently changed code for clarity, consistency, and maintainability improvements",
        describe(row, &buf),
    );
    // An empty query lists pi's whole table including the extension's row.
    const all = Picker.updatePiWith("", .{ .simplify = true }) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u8, 33), all.n);
    try std.testing.expectEqualStrings("simplify", pi_cmds[all.matches[all.n - 1]].name);

    // A native pz run has no `/simplify`.
    try std.testing.expect(Picker.update("simplify") == null);
}

test "P19 the Pi-profile picker lists /readfiles only while pi-files-widget-overlay loads" {
    // Without the package the row is not a candidate
    // (`src/index.ts:119-121`).
    const absent = Picker.updatePiWith("readfiles", .{}) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u8, 0), absent.n);

    const row = Picker.updatePiWith("readfiles", .{ .files = true }) orelse return error.TestUnexpectedResult;
    try std.testing.expect(row.n >= 1);
    try std.testing.expectEqualStrings("readfiles", pi_cmds[row.matches[0]].name);
    try std.testing.expect(pi_cmds[row.matches[0]].files);
    var buf: [512]u8 = undefined;
    try std.testing.expectEqualStrings(readfiles_desc, describe(pi_cmds[row.matches[0]], &buf));

    // The whole table includes the row exactly when the package loads.
    const all = Picker.updatePiWith("", .{ .files = true }) orelse return error.TestUnexpectedResult;
    var seen = false;
    for (all.matches[0..all.n]) |index| {
        if (std.mem.eql(u8, pi_cmds[index].name, "readfiles")) seen = true;
    }
    try std.testing.expect(seen);
    // A native pz run has no `/readfiles`.
    try std.testing.expect(Picker.update("readfiles") == null);
}

test "P18 CMDPICK the Pi picker lists the preset command only when the profile has the package" {
    // A profile that does not install `pi-spark` has no such command: the
    // package registers it at `session_start` and only when `spark.json`
    // defines a preset (`src/features/presets/index.ts:16-24`).
    const absent = Picker.updatePiWith("preset", .{}) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u8, 0), absent.n);
    try std.testing.expectEqual(@as(usize, 1), absent.visRows()); // pi's "No matching commands" line

    // With the package the row is in pi's list, with the package's own
    // description and no hint (it registers none).
    const installed = Picker.updatePiWith("preset", .{ .spark = true }) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u8, 1), installed.n);
    const row = pi_cmds[installed.matches[0]];
    try std.testing.expectEqualStrings("preset", row.name);
    try std.testing.expectEqualStrings(spark_preset_desc, row.desc);
    try std.testing.expectEqual(@as(usize, 0), row.hint.len);
    var buf: [256]u8 = undefined;
    try std.testing.expectEqualStrings("Switch model preset", describe(row, &buf));

    // An empty query lists pi's whole table including the package's row.
    const all = Picker.updatePiWith("", .{ .spark = true }) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u8, 33), all.n);
    try std.testing.expectEqualStrings("preset", pi_cmds[all.matches[all.n - 1]].name);

    // A native pz run has no such command.
    try std.testing.expect(Picker.update("preset") == null);
}

test "PI-ORDER the model selector orders providers the way localeCompare does" {
    // `ModelSelectorComponent.sortModels`: `a.provider.localeCompare(b.provider)`.
    try std.testing.expect(modelBefore("my_lab/m", "my-lab/m", "", ""));
    try std.testing.expect(!modelBefore("my-lab/m", "my_lab/m", "", ""));
    try std.testing.expect(modelBefore("anthropic/m", "Groq/m", "", ""));
}

test "R38 /model argument completion over more than 256 models keeps every match index" {
    // The owner's Hub catalog has 2711 models. `/model mini` matched ids
    // past index 255 and the u8 match index panicked with "integer does not fit
    // in destination type" (cmdpicker updateArgs, 11-08).
    var bufs: [300][8]u8 = undefined;
    var ids: [300][]const u8 = undefined;
    for (&ids, &bufs, 0..) |*id, *buf, i| id.* = try std.fmt.bufPrint(buf, "m{d}", .{i});
    ids[299] = "MiniMax-M3.1-Flash";
    const prefix_hit = Picker.updateArgs(&ids, "MiniMax").?;
    try std.testing.expectEqual(@as(usize, 1), @as(usize, prefix_hit.n));
    try std.testing.expectEqualStrings("MiniMax-M3.1-Flash", ids[prefix_hit.matches[0]]);
    // The fuzzy fallback, which `/model mini` reached, indexes past 255 as well.
    const fuzzy_hit = Picker.updateArgs(&ids, "mnflash").?;
    try std.testing.expectEqual(@as(usize, 1), @as(usize, fuzzy_hit.n));
    try std.testing.expectEqualStrings("MiniMax-M3.1-Flash", ids[fuzzy_hit.matches[0]]);
}

test "UXJ-15 the typed /model filter ranks exact, prefix, segment, boundary and subsequence" {
    // The owner's catalog is 2711 models, so every match index must survive a
    // list longer than 256 (`Picker.matches` holds u32). A typed filter orders
    // the models by how it names them — the id exactly, the id's start, the
    // start of a `/`-separated segment of the id, a match at a word boundary
    // (`-`, `.`, `/`, `_`, a case change), then a plain subsequence — and ties
    // keep Pi's order (the order of the list).
    var bufs: [300][32]u8 = undefined;
    var refs: [300][]const u8 = undefined;
    for (&refs, &bufs, 0..) |*ref, *buf, i| ref.* = try std.fmt.bufPrint(buf, "z/m{d}", .{i});
    refs[250] = "acme/flash"; // the id itself
    refs[251] = "acme/flash-2"; // the id's start
    refs[252] = "acme/meta/flash-3"; // a segment of the id starts with it
    refs[253] = "acme/gpt-flash"; // a word boundary (`-`)
    refs[257] = "acme/xxflash"; // a plain subsequence
    refs[299] = "hub/MiniMax-M3.1-Flash"; // past index 255, and a case change
    refs[254] = "acme/mini";
    refs[255] = "acme/mini-2";
    refs[256] = "acme/gpt-mini";

    const flash = Picker.updateModelArgs(&refs, "flash") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u8, 6), flash.n);
    const want_flash = [_]u32{ 250, 251, 252, 253, 299, 257 };
    for (want_flash, 0..) |want, i| {
        try std.testing.expectEqual(want, flash.matches[i]);
    }
    // The selected completion is the best-ranked model, and a match past 255
    // keeps its index.
    try std.testing.expectEqualStrings("acme/flash", flash.selectedArg().?);
    try std.testing.expectEqualStrings("hub/MiniMax-M3.1-Flash", refs[flash.matches[4]]);

    const mini = Picker.updateModelArgs(&refs, "mini") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u8, 4), mini.n);
    const want_mini = [_]u32{ 254, 255, 299, 256 };
    for (want_mini, 0..) |want, i| {
        try std.testing.expectEqual(want, mini.matches[i]);
    }
    try std.testing.expectEqualStrings("acme/mini", mini.selectedArg().?);

    // A provider the user types is still found: the whole ref is a prefix of
    // the models of that provider.
    const acme = Picker.updateModelArgs(&refs, "acme/gpt") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u8, 2), acme.n);
    try std.testing.expectEqualStrings("acme/gpt-flash", acme.selectedArg().?);

    // An empty filter lists the whole catalog, and a filter nothing matches
    // has no completion.
    try std.testing.expectEqual(@as(u8, max_match), Picker.updateModelArgs(&refs, "").?.n);
    try std.testing.expect(Picker.updateModelArgs(&refs, "qqqq") == null);
}
