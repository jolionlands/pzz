//! Row P20, part B (`P20-CMDS`): the nineteen slash commands of the owner's
//! `pi-subagents` 0.73.1 package, native.
//!
//! Part A (`core/subagents.zig`) carries the package's two tools and the run
//! model behind them. This file carries the commands the package's extension
//! registers on top of them. Eighteen of the nineteen are registered in
//! `src/slash/slash-commands.js`; `prompt-workflow` is registered in
//! `src/slash/prompt-workflows.js` and `subagents-watchdog` in
//! `src/watchdog/register-main.js`.
//!
//! Every command keeps the package's name and description, verbatim: Pi shows
//! a command's `description` in its slash menu. Pi's extension commands have
//! no `argumentHint` (`pi-coding-agent/dist/modes/interactive/interactive-mode.js:515-522`
//! builds an extension row out of `name`, `description` and
//! `getArgumentCompletions` only), so the hint is the usage syntax the
//! package's own handler prints.
//!
//! The texts are the package's, pinned with `file:line`. Where pz has no
//! counterpart for one part of a command, the reply says so in the package's
//! own words for that part and the rest of the command still works.
//!
//! Every path these commands print or open is built with `std.fs.path.join`
//! out of its components, the way the package builds one with Node's
//! `path.join` / `path.resolve`: a run on Windows prints one native separator
//! throughout, a run on Linux one `/`. No path here is concatenated with a
//! literal `/`.
const std = @import("std");
const iog = @import("iog");
const subagents = @import("../core/subagents.zig");
const flows = @import("../core/workflow.zig");
const agent_defs = @import("../core/subagent_agents.zig");
const session_path = @import("../core/session/path.zig");
const cost = @import("subagent_cost.zig");
pub const paths = @import("subagent_paths.zig");
const config_mod = @import("subagent_config.zig");
const doctor = @import("subagent_doctor.zig");
const Duration = @import("../modes/tui/subagents_ui.zig").Duration;
pub const prof = @import("subagent_profiles.zig");
pub const wd = @import("subagent_watchdog.zig");
const wd_settings = @import("subagent_watchdog_settings.zig");
const refine_mod = @import("subagents_refine.zig");

const Allocator = std.mem.Allocator;

/// The nineteen command names, exactly as the package spells them, and pz's own
/// `workflows`.
pub const names = [_][]const u8{
    "subagents",
    "run",
    "subagent-cost",
    "subagents-doctor",
    "subagents-inspect-rpc",
    "subagents-guide",
    "subagents-refine",
    "subagents-fleet",
    "subagents-detach",
    "subagents-stop",
    "subagents-steer",
    "prompt-workflow",
    "workflows",
    "subagents-models",
    "subagents-profiles",
    "subagents-load-profile",
    "subagents-refresh-provider-models",
    "subagents-generate-profiles",
    "subagents-check-profile",
    "subagents-watchdog",
};

/// One command of the package.
pub const Command = enum {
    subagents,
    run,
    subagent_cost,
    subagents_doctor,
    subagents_inspect_rpc,
    subagents_guide,
    subagents_refine,
    subagents_fleet,
    subagents_detach,
    subagents_stop,
    subagents_steer,
    prompt_workflow,
    /// pz's own: the scripts of the `workflow` tool.
    workflows,
    subagents_models,
    subagents_profiles,
    subagents_load_profile,
    subagents_refresh_provider_models,
    subagents_generate_profiles,
    subagents_check_profile,
    subagents_watchdog,
};

const command_map = std.StaticStringMap(Command).initComptime(.{
    .{ "subagents", .subagents },
    .{ "run", .run },
    .{ "subagent-cost", .subagent_cost },
    .{ "subagents-doctor", .subagents_doctor },
    .{ "subagents-inspect-rpc", .subagents_inspect_rpc },
    .{ "subagents-guide", .subagents_guide },
    .{ "subagents-refine", .subagents_refine },
    .{ "subagents-fleet", .subagents_fleet },
    .{ "subagents-detach", .subagents_detach },
    .{ "subagents-stop", .subagents_stop },
    .{ "subagents-steer", .subagents_steer },
    .{ "prompt-workflow", .prompt_workflow },
    .{ "workflows", .workflows },
    .{ "subagents-models", .subagents_models },
    .{ "subagents-profiles", .subagents_profiles },
    .{ "subagents-load-profile", .subagents_load_profile },
    .{ "subagents-refresh-provider-models", .subagents_refresh_provider_models },
    .{ "subagents-generate-profiles", .subagents_generate_profiles },
    .{ "subagents-check-profile", .subagents_check_profile },
    .{ "subagents-watchdog", .subagents_watchdog },
});

/// The command a slash line names, or null when the line names none of the
/// package's commands.
pub fn commandNamed(name: []const u8) ?Command {
    return command_map.get(name);
}

/// The command's name, as the package registers it.
pub fn commandName(kind: Command) []const u8 {
    return switch (kind) {
        .subagents => "subagents",
        .run => "run",
        .subagent_cost => "subagent-cost",
        .subagents_doctor => "subagents-doctor",
        .subagents_inspect_rpc => "subagents-inspect-rpc",
        .subagents_guide => "subagents-guide",
        .subagents_refine => "subagents-refine",
        .subagents_fleet => "subagents-fleet",
        .subagents_detach => "subagents-detach",
        .subagents_stop => "subagents-stop",
        .subagents_steer => "subagents-steer",
        .prompt_workflow => "prompt-workflow",
        .workflows => "workflows",
        .subagents_models => "subagents-models",
        .subagents_profiles => "subagents-profiles",
        .subagents_load_profile => "subagents-load-profile",
        .subagents_refresh_provider_models => "subagents-refresh-provider-models",
        .subagents_generate_profiles => "subagents-generate-profiles",
        .subagents_check_profile => "subagents-check-profile",
        .subagents_watchdog => "subagents-watchdog",
    };
}

// ---------------------------------------------------------------------------
// What the package registers: description and usage hint
// ---------------------------------------------------------------------------

/// The `description` the package passes to `pi.registerCommand`, verbatim.
pub fn description(kind: Command) []const u8 {
    return switch (kind) {
        // slash-commands.js:593
        .subagents => "Administer subagents: inspect metadata and update models, thinking, or prompts",
        // slash-commands.js:599
        .run => "Run one subagent. Set a deadline with /run agent[timeoutMs=60000] task",
        // slash-commands.js:646
        .subagent_cost => "Show parent and subagent child usage cost for this session",
        // slash-commands.js:652
        .subagents_doctor => "Show subagent diagnostics",
        // slash-commands.js:658
        .subagents_inspect_rpc => "Host integration bridge: answer an async child inspection request with a correlated widget payload (no model turn)",
        // slash-commands.js:675
        .subagents_guide => "Show a packaged subagents guide topic",
        // slash-commands.js:689
        .subagents_refine => "Generate a bounded project-local refinement overlay for one subagent",
        // slash-commands.js:701
        .subagents_fleet => "Open the live subagent fleet inspector",
        // slash-commands.js:729
        .subagents_detach => "Detach the active foreground single-subagent run without terminating it",
        // slash-commands.js:739
        .subagents_stop => "Stop a current-session async subagent run, or one child of it with /subagents-stop <run-id> <child-id>",
        // slash-commands.js:778
        .subagents_steer => "Steer a live async subagent run with a message, or one child of it with --child <child-id>",
        // prompt-workflows.js:236
        .prompt_workflow => "Run a prompt template through native pi-subagents: /prompt-workflow <name> [args]",
        .workflows => "List saved workflows and the ones of this session, or run a saved one",
        // slash-commands.js:850
        .subagents_models => "Show model mappings for discovered subagents",
        // slash-commands.js:867
        .subagents_profiles => "List saved subagent profiles",
        // slash-commands.js:878
        .subagents_load_profile => "Load a subagent profile into ~/.pi/agent/settings.json",
        // slash-commands.js:931
        .subagents_refresh_provider_models => "Refresh the cached model catalog for one provider",
        // slash-commands.js:965
        .subagents_generate_profiles => "Generate <provider>.quota and <provider>.quality subagent profiles",
        // slash-commands.js:1004
        .subagents_check_profile => "Check whether a saved profile still points to usable models",
        // register-main.js:381
        .subagents_watchdog => "Show or toggle the default-off subagent watchdog",
    };
}

/// The usage syntax the package's own handler prints for the command, which is
/// the only argument hint an extension command has in Pi.
pub fn argumentHint(kind: Command) []const u8 {
    return switch (kind) {
        // slash-commands.js:605
        .run => "<agent>[timeoutMs=ms] [task] [--bg] [--fork]",
        // subagents-admin.js:383-419 (a name, then one of the panel's actions)
        .subagents => "[agent] [model|thinking|prompt|details]",
        // slash-commands.js:682
        .subagents_guide => "[topic]",
        // slash-commands.js:694
        .subagents_refine => "<agent>",
        // slash-commands.js:743
        .subagents_stop => "[run-id] [child-id]",
        // slash-commands.js:781
        .subagents_steer => "<run-id> [--child <child-id>] <message>",
        // prompt-workflows.js:236
        .prompt_workflow => "<name> [args]",
        .workflows => "[name] [args]",
        // slash-commands.js:860
        .subagents_models => "[agent-name]",
        // slash-commands.js:887
        .subagents_load_profile => "<name>",
        // slash-commands.js:937
        .subagents_refresh_provider_models => "<provider> [--force]",
        // slash-commands.js:968
        .subagents_generate_profiles => "<provider>",
        // slash-commands.js:1013
        .subagents_check_profile => "<name>",
        // register-main.js:363
        .subagents_watchdog => "[status|on|off|session on|session off|recommend-model|model <model>|thinking <level>|check|test]",
        else => "",
    };
}

// ---------------------------------------------------------------------------
// Whether a run has the commands
// ---------------------------------------------------------------------------

/// Whether a run has the package's commands. A Pi-profile run has them when
/// the profile loads `pi-subagents` (`plugin_enable.zig` `subagents`); a run
/// outside Pi has none, exactly as Pi has no extension command without the
/// extension that registers it.
pub const Availability = enum { absent, native };

var g_availability: Availability = .absent;
var g_agent_dir: ?[]const u8 = null;
var g_run: ?*subagents.Run = null;
var g_cwd: ?[]const u8 = null;
var g_has_ui: bool = false;
var g_models: []const []const u8 = &.{};
var g_registry: []const prof.RegistryModel = &.{};
var g_thinking: ?[]const u8 = null;
var g_watchdog: ?*wd.Runtime = null;
var g_review_signal: wd.ReviewSignal = .{};
var g_watchdog_sink: ?*const fn (text: []const u8) void = null;
var g_watchdog_text_mu: std.Io.Mutex = .init;

/// The native loop owns the delivery queue and copies content before returning.
/// Replacing the sink waits for an in-flight callback, so nested embedded runs
/// can restore the prior owner before its stack storage goes away.
pub const WatchdogDeliverySink = struct {
    context: ?*anyopaque = null,
    send_fn: *const fn (?*anyopaque, []const u8, wd.Delivery) anyerror!void,
};
var g_watchdog_delivery_mu: std.Io.Mutex = .init;
var g_watchdog_delivery_sink: ?WatchdogDeliverySink = null;
var g_watchdog_delivery_error: ?anyerror = null;

var g_model_infos: []const ModelInfo = &.{};
var g_current_model: ?[]const u8 = null;
var g_session_dir: ?[]const u8 = null;
var g_session_id: ?*const []u8 = null;

pub fn setAvailability(state: Availability) void {
    g_availability = state;
}

pub fn availability() Availability {
    return g_availability;
}

/// True when this run publishes the package's commands.
pub fn published() bool {
    return g_availability == .native;
}

/// Why a run would not have the package: the test the tools use. The commands
/// and the tools come from one extension, so a run without the package has
/// neither.
pub fn availabilityFor(pi_run: bool, package_enabled: bool) Availability {
    return if (pi_run and package_enabled) .native else .absent;
}

/// The context a run hands the commands: its cwd, the selected profile's agent
/// directory and the run's child registry. The slices stay borrowed; the
/// caller restores what it found when the run ends.
pub fn configure(cwd: ?[]const u8, agent_dir: ?[]const u8, run: ?*subagents.Run, has_ui: bool) void {
    g_cwd = cwd;
    g_agent_dir = agent_dir;
    g_run = run;
    g_has_ui = has_ui;
    if (run) |registry| {
        applyLimits(registry, agent_dir);
        // §6 R-07: the package registers a watchdog on every child it launches
        // (`register-child.js:41-123`), so a run configured here builds one per
        // child. A run without a profile has no settings to read.
        if (agent_dir) |dir| if (cwd) |c| installChildWatchdog(registry.alloc, c, dir, registry);
    }
}

/// The session's spawn limit and active async capacity, from the package's
/// settings and the environment (`resolveMaxSubagentSpawnsPerSession`,
/// `resolveMaxActiveAsyncRunsPerSession`).
pub fn applyLimits(run: *subagents.Run, agent_dir: ?[]const u8) void {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const config = config_mod.load(a, agent_dir) catch return;
    run.max_spawns = config_mod.spawnLimitPerSession(a, .{}, config) catch null;
    run.max_active_async = config_mod.activeAsyncLimit(config);
}

/// The models the run's registry offers, for the commands that name one.
pub fn setModels(models: []const []const u8, current: ?[]const u8) void {
    g_models = models;
    g_current_model = current;
}

/// The registry the profile commands build their catalog from.
pub fn setRegistry(registry: []const prof.RegistryModel) void {
    g_registry = registry;
}

/// Attach the native run's existing cancellation owners while its command
/// configuration guard is active. Restore the returned signal before those
/// owners are destroyed. Reviews are synchronous and do not retain this loan.
pub fn swapWatchdogReviewSignal(signal: wd.ReviewSignal) wd.ReviewSignal {
    const previous = g_review_signal;
    g_review_signal = signal;
    return previous;
}

/// Puts a watchdog runtime in place of the lazily created one (a test's, with
/// seams of its own).
pub fn installWatchdog(rt: ?*wd.Runtime) void {
    if (g_watchdog) |old| old.deinit();
    g_watchdog = rt;
}

/// The thinking level the session runs on.
pub fn setThinking(level: ?[]const u8) void {
    g_thinking = level;
}

/// The model the session runs on (`provider/id`), for the watchdog.
pub fn setCurrentModel(current: ?[]const u8) void {
    g_current_model = current;
}

/// Where the watchdog's messages go while a run is going (a warning it raises
/// between commands). Null drops them.
pub fn setWatchdogSink(sink: ?*const fn (text: []const u8) void) void {
    _ = swapWatchdogSink(sink);
}

/// Waits for in-flight text callbacks before replacing their owner.
pub fn swapWatchdogSink(sink: ?*const fn (text: []const u8) void) ?*const fn (text: []const u8) void {
    g_watchdog_text_mu.lockUncancelable(iog.get());
    defer g_watchdog_text_mu.unlock(iog.get());
    const previous = g_watchdog_sink;
    g_watchdog_sink = sink;
    return previous;
}

pub fn setWatchdogDeliverySink(sink: ?WatchdogDeliverySink) ?WatchdogDeliverySink {
    g_watchdog_delivery_mu.lockUncancelable(iog.get());
    defer g_watchdog_delivery_mu.unlock(iog.get());
    const previous = g_watchdog_delivery_sink;
    g_watchdog_delivery_sink = sink;
    return previous;
}

/// A session swaps the sink and its error latch together, so nested runs
/// cannot consume a suspended owner's pending failure.
pub const WatchdogDeliveryState = struct {
    sink: ?WatchdogDeliverySink = null,
    failure: ?anyerror = null,
};

pub fn swapWatchdogDeliveryState(next: WatchdogDeliveryState) WatchdogDeliveryState {
    g_watchdog_delivery_mu.lockUncancelable(iog.get());
    defer g_watchdog_delivery_mu.unlock(iog.get());
    const previous: WatchdogDeliveryState = .{ .sink = g_watchdog_delivery_sink, .failure = g_watchdog_delivery_error };
    g_watchdog_delivery_sink = next.sink;
    g_watchdog_delivery_error = next.failure;
    return previous;
}

/// Delivery hooks cannot return errors to the watchdog. The loop checks this
/// at the next boundary and fails the run, preserving the first callback error.
pub fn takeWatchdogDeliveryError() ?anyerror {
    g_watchdog_delivery_mu.lockUncancelable(iog.get());
    defer g_watchdog_delivery_mu.unlock(iog.get());
    const failure = g_watchdog_delivery_error;
    g_watchdog_delivery_error = null;
    return failure;
}

fn watchdogDeliveryError(err: anyerror) void {
    g_watchdog_delivery_mu.lockUncancelable(iog.get());
    defer g_watchdog_delivery_mu.unlock(iog.get());
    if (g_watchdog_delivery_error == null) g_watchdog_delivery_error = err;
}

fn watchdogDeliver(content: []const u8, how: wd.Delivery) void {
    g_watchdog_delivery_mu.lockUncancelable(iog.get());
    defer g_watchdog_delivery_mu.unlock(iog.get());
    if (g_watchdog_delivery_sink) |sink| sink.send_fn(sink.context, content, how) catch |err| {
        if (g_watchdog_delivery_error == null) g_watchdog_delivery_error = err;
    };
}

/// One model of the run's registry, for the pickers of `/subagents`
/// (`toModelInfo`, `src/shared/model-info.js:3-17`).
pub const ModelInfo = struct {
    /// Empty for a built-in model, which the registry spells with a bare id.
    provider: []const u8 = "",
    id: []const u8,
    /// `reasoning`; null when the registry does not say.
    reasoning: ?bool = null,
    /// The levels `thinkingLevelMap` keeps, in `thinking_levels` order; null
    /// when the model has no map.
    levels: ?[thinking_levels.len]bool = null,
};

/// `THINKING_LEVELS` (`model-info.js:1`).
pub const thinking_levels = [_][]const u8{ "off", "minimal", "low", "medium", "high", "xhigh", "max" };

/// The models the run's registry holds, for the `/subagents` pickers. The
/// slice and its strings stay borrowed.
pub fn setModelInfos(infos: []const ModelInfo) void {
    g_model_infos = infos;
}

/// The session this run writes: its directory and its id. `/run --fork` and
/// `/prompt-workflow --fork` fork the session file these two name, the way the
/// package's `context: "fork"` starts a child from the parent's session file.
pub fn setSession(dir: ?[]const u8, id: *const []u8) void {
    g_session_dir = dir;
    g_session_id = id;
}

test "fork commands resolve the current session after the owner switches" {
    const saved = snapshot();
    defer restore(saved);
    var first = "source".*;
    var fork = "branch".*;
    var active: []u8 = &first;
    setSession("sessions", &active);
    try std.testing.expectEqualStrings("source", Ctx.fromGlobals(std.testing.allocator).session_id.?);
    active = &fork;
    try std.testing.expectEqualStrings("branch", Ctx.fromGlobals(std.testing.allocator).session_id.?);
}

pub fn clear() void {
    if (g_watchdog) |rt| {
        rt.deinit();
        g_watchdog = null;
    }
    g_thinking = null;
    g_availability = .absent;
    g_agent_dir = null;
    g_run = null;
    g_cwd = null;
    g_has_ui = false;
    g_models = &.{};
    g_registry = &.{};
    g_model_infos = &.{};
    g_current_model = null;
    g_session_dir = null;
    g_session_id = null;
    g_review_signal = .{};
}

/// What a run found in the process-global settings, so it can put them back.
pub const Snapshot = struct {
    availability: Availability,
    agent_dir: ?[]const u8,
    run: ?*subagents.Run,
    cwd: ?[]const u8,
    has_ui: bool,
    models: []const []const u8,
    registry: []const prof.RegistryModel,
    model_infos: []const ModelInfo,
    current_model: ?[]const u8,
    session_dir: ?[]const u8,
    session_id: ?*const []u8,
    review_signal: wd.ReviewSignal = .{},
};

pub fn snapshot() Snapshot {
    return .{
        .availability = g_availability,
        .agent_dir = g_agent_dir,
        .run = g_run,
        .cwd = g_cwd,
        .has_ui = g_has_ui,
        .models = g_models,
        .registry = g_registry,
        .model_infos = g_model_infos,
        .current_model = g_current_model,
        .session_dir = g_session_dir,
        .session_id = g_session_id,
        .review_signal = g_review_signal,
    };
}

pub fn restore(state: Snapshot) void {
    g_availability = state.availability;
    g_agent_dir = state.agent_dir;
    g_run = state.run;
    g_cwd = state.cwd;
    g_has_ui = state.has_ui;
    g_models = state.models;
    g_registry = state.registry;
    g_model_infos = state.model_infos;
    g_current_model = state.current_model;
    g_session_dir = state.session_dir;
    g_session_id = state.session_id;
    g_review_signal = state.review_signal;
}

// ---------------------------------------------------------------------------
// The context and the reply
// ---------------------------------------------------------------------------

pub const Error = Allocator.Error;
pub const ExecError = Error || error{LockFailed};

/// What a command needs from the run.
pub const FleetControls = struct {
    steer: bool = true,
    stop: bool = true,
};

pub const Ctx = struct {
    alloc: Allocator,
    /// The working directory of the run.
    cwd: []const u8,
    /// The selected profile's agent directory (Pi's `getAgentDir`,
    /// `~/.pi/agent`). Null when the run has no profile.
    agent_dir: ?[]const u8 = null,
    /// The run's child agents; null when the run has no `subagent` tool.
    run: ?*subagents.Run = null,
    foreground: ?*Foreground = null,
    /// A turn runs or messages wait: work in the foreground has to wait too.
    busy: bool = false,
    fleet_controls: FleetControls = .{},
    /// True when a TUI is attached, which decides the branches the package
    /// answers with a picker.
    has_ui: bool = false,
    /// The model the session runs on (`provider/id`), when there is one.
    current_model: ?[]const u8 = null,
    /// The models the run's registry offers (`provider/id`).
    models: []const []const u8 = &.{},
    /// The same models with what the thinking picker needs.
    model_infos: []const ModelInfo = &.{},
    /// The file this run's session is written to. `/run --fork` and
    /// `/prompt-workflow --fork` fork from it, the way the package's
    /// `context: "fork"` forks the parent's session file
    /// (`execution.js:1642-1644`).
    session_dir: ?[]const u8 = null,
    /// The id of this run's session, which names its file in `session_dir`.
    session_id: ?[]const u8 = null,
    /// The thinking level the session runs on (`ctx.thinkingLevel`), for the
    /// watchdog's status and its review.
    thinking_level: ?[]const u8 = null,
    /// The models the run's registry offers, with the facts the catalog
    /// classifies them by (Pi's `ctx.modelRegistry.getAvailable()`).
    registry: []const prof.RegistryModel = &.{},
    /// How the live probe runs (`pi.exec`): the executable and its environment.
    probe: prof.ProbeSpec = .{},
    /// The environment variables the package's commands read
    /// (`PI_SUBAGENTS_TEMP_ROOT`, `PI_SUBAGENT_MAX_SPAWNS_PER_SESSION`, ...).
    /// The overlay wins over the process's own environment.
    env: paths.Env = .{},
    /// Borrowed from the current native run, restored by its configuration guard.
    review_signal: wd.ReviewSignal = .{},

    /// The context a run built with `configure`/`setModels` describes.
    pub fn fromGlobals(alloc: Allocator) Ctx {
        return .{
            .alloc = alloc,
            .cwd = g_cwd orelse "",
            .agent_dir = g_agent_dir,
            .run = g_run,
            .has_ui = g_has_ui,
            .current_model = g_current_model,
            .models = g_models,
            .registry = g_registry,
            .thinking_level = g_thinking,
            .model_infos = g_model_infos,
            .session_dir = g_session_dir,
            .session_id = if (g_session_id) |id| id.* else null,
            .review_signal = g_review_signal,
        };
    }
};

/// What a command answers with.
pub const Reply = struct {
    /// Owned by the caller's allocator.
    text: []u8,
    /// The package sends these through `ctx.ui.notify(…, "error")`; the caller
    /// decides how a run shows one.
    is_error: bool = false,
};

/// Runs one command. Every failure a command can meet is answered in its text,
/// the way the package's handlers do; allocation and canceled job-list locks
/// propagate to the caller.
///
/// The work of one command — the discovery, the joins, the report's lines —
/// lives in an arena that goes when the command returns; only the text the
/// caller gets is allocated from the caller's allocator.
pub fn execute(ctx: Ctx, kind: Command, arg: []const u8) ExecError!Reply {
    var arena = std.heap.ArenaAllocator.init(ctx.alloc);
    defer arena.deinit();
    var scoped = ctx;
    scoped.alloc = arena.allocator();
    const reply = try executeIn(scoped, kind, arg);
    return .{ .text = try ctx.alloc.dupe(u8, reply.text), .is_error = reply.is_error };
}

fn executeIn(ctx: Ctx, kind: Command, arg: []const u8) ExecError!Reply {
    return switch (kind) {
        .subagents => try subagentsAdmin(ctx, arg),
        .run => try runCommand(ctx, arg),
        .subagent_cost => try costReport(ctx),
        .subagents_doctor => try doctorReport(ctx),
        .subagents_inspect_rpc => inspectRpc(ctx),
        .subagents_guide => try guideReport(ctx, arg),
        .subagents_refine => try refineCommand(ctx, arg),
        .subagents_fleet => try fleetReport(ctx),
        .subagents_detach => try detachCommand(ctx, arg),
        .subagents_stop => try stopCommand(ctx, arg),
        .subagents_steer => try steerCommand(ctx, arg),
        .prompt_workflow => try promptWorkflow(ctx, arg),
        .workflows => try workflowsCommand(ctx, arg),
        .subagents_models => try modelsReport(ctx, arg),
        .subagents_profiles => try profilesReport(ctx),
        .subagents_load_profile => try loadProfile(ctx, arg),
        .subagents_refresh_provider_models => try refreshProviderModels(ctx, arg),
        .subagents_generate_profiles => try generateProfiles(ctx, arg),
        .subagents_check_profile => try checkProfile(ctx, arg),
        .subagents_watchdog => try watchdogCommand(ctx, arg),
    };
}

// ---------------------------------------------------------------------------
// Small helpers
// ---------------------------------------------------------------------------

fn text(a: Allocator, value: []const u8, is_error: bool) Error!Reply {
    return .{ .text = try a.dupe(u8, value), .is_error = is_error };
}

/// `/subagents-stop`'s usage line (`slash-commands.js:743`).
const stop_usage = "Usage: /subagents-stop [run-id] [child-id]";
/// `/subagents-steer`'s usage line (`slash-commands.js:781`).
pub const steer_too_large = "Message too large for the 1 MiB channel. Shorten it and try again.";
pub const steer_finishing = "This worker is finishing and can no longer accept messages.";
pub const steer_queue_full = "Steer queue full. Wait for the worker to read earlier messages.";
const steer_usage = "Usage: /subagents-steer <run-id> [--child <child-id>] <message>";
/// `/subagents-guide`'s usage line (`slash-commands.js:682`).
const guide_usage = "Usage: /subagents-guide [topic]";
/// `/subagents-refine`'s usage line (`slash-commands.js:694`).
const refine_usage = "Usage: /subagents-refine <agent>";
/// `/subagents-models`'s usage line (`slash-commands.js:860`).
const models_usage = "Usage: /subagents-models [agent-name]";
/// `/run`'s usage line (`slash-commands.js:605`).
const run_usage = "Usage: /run <agent>[timeoutMs=ms] [task] [--bg] [--fork]";
/// The tool text pz answers an unsupported management action with
/// (`core/subagents.zig`, `executeSubagent`).
const no_action_text = "This run has no agents.";
/// `/subagents-watchdog`'s usage line (`register-main.js:362-363`).
fn isSpace(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\r' or c == '\n';
}

const trimmed = agent_defs.trimmed;
const pathJoin = agent_defs.pathJoin;

fn exists(path: []const u8) bool {
    return iog.pathExistsAbsolute(path);
}

/// The words of an argument line: the package splits on `/\s+/` and drops the
/// empties (`slash-commands.js:740`).
const Words = struct {
    items: [32][]const u8 = @splat(""),
    len: usize = 0,

    fn slice(self: *const Words) []const []const u8 {
        return self.items[0..self.len];
    }
};

fn words(raw: []const u8) Words {
    var out = Words{};
    var it = std.mem.tokenizeAny(u8, raw, " \t\r\n");
    while (it.next()) |word| {
        if (out.len == out.items.len) break;
        out.items[out.len] = word;
        out.len += 1;
    }
    return out;
}

/// The first word of an argument line, or "" when it has none.
fn firstWord(raw: []const u8) []const u8 {
    const w = words(raw);
    return if (w.len == 0) "" else w.items[0];
}

const Single = union(enum) { ok: []const u8, usage: []const u8 };

/// `parseSingleRequiredArg` (`slash-commands.js:341-348`): exactly one word,
/// else the command's usage line.
fn singleRequired(raw: []const u8, usage: []const u8) Single {
    const w = words(raw);
    if (w.len != 1) return .{ .usage = usage };
    return .{ .ok = w.items[0] };
}

const readFileAlloc = agent_defs.readFileAlloc;
const Entry = agent_defs.Entry;
const listDir = agent_defs.listDir;

// ---------------------------------------------------------------------------
// The frontmatter of a definition file (`core/subagent_agents.zig`)
// ---------------------------------------------------------------------------

const Frontmatter = agent_defs.Frontmatter;
const parseFrontmatter = agent_defs.parseFrontmatter;
const boolField = agent_defs.boolField;
const firstLine = agent_defs.firstLine;

// ---------------------------------------------------------------------------
// The agents the package discovers: one resolver, `core/subagent_agents.zig`,
// shared with the `subagent` tool
// ---------------------------------------------------------------------------

pub const Source = agent_defs.Source;
pub const Agent = agent_defs.Agent;
pub const Directory = agent_defs.Directory;
pub const Discovery = agent_defs.Discovery;

pub fn discover(ctx: Ctx) Error!Discovery {
    return agent_defs.discover(ctx.alloc, ctx.cwd, ctx.agent_dir);
}

/// The agents whose name is `want` (`subagents-admin.js:64-67` matches the
/// canonical name and the frontmatter name, which here are one).
fn matchingAgents(a: Allocator, agents: []const Agent, want: []const u8) Error![]const Agent {
    var out: std.ArrayListUnmanaged(Agent) = .empty;
    errdefer out.deinit(a);
    for (agents) |agent| {
        if (std.mem.eql(u8, agent.name, want)) try out.append(a, agent);
    }
    return try out.toOwnedSlice(a);
}

const appendAgentLines = agent_defs.appendAgentLines;

// ---------------------------------------------------------------------------
// `/subagents` — the admin listing (`slash-commands.js:592-597`,
// `src/slash/subagents-admin.js`)
// ---------------------------------------------------------------------------

/// `openSubagentsAdmin`: without an interactive panel this is the branch the
/// package itself takes (`subagents-admin.js:391-397`, `:172-196`).
fn subagentsAdmin(ctx: Ctx, arg: []const u8) Error!Reply {
    const a = ctx.alloc;
    const found = try discover(ctx);
    const requested = firstWord(arg);
    if (found.agents.len == 0) {
        if (requested.len == 0) return text(a, "Available subagents:\n- (none)", false);
        // `subagents-admin.js:393-395`
        return .{ .text = try std.fmt.allocPrint(a, "Subagent '{s}' not found.\n\nAvailable subagents:\n- (none)", .{requested}) };
    }
    if (requested.len > 0) {
        const matches = try matchingAgents(a, found.agents, requested);
        if (matches.len == 1) return metadata(ctx, matches[0]);
        if (matches.len > 1) {
            // `subagents-admin.js:386-388`
            var out: std.ArrayListUnmanaged(u8) = .empty;
            errdefer out.deinit(a);
            try out.print(a, "Subagent '{s}' is ambiguous. Choose a scope in interactive mode:", .{requested});
            for (matches) |agent| try out.print(a, "\n- {s}: {s}", .{ agent.source.label(), agent.file_path });
            return .{ .text = try out.toOwnedSlice(a) };
        }
        var out: std.ArrayListUnmanaged(u8) = .empty;
        errdefer out.deinit(a);
        try out.print(a, "Subagent '{s}' not found.\n\nAvailable subagents:", .{requested});
        try appendAgentLines(a, &out, found.agents);
        return .{ .text = try out.toOwnedSlice(a) };
    }
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(a);
    try out.appendSlice(a, "Available subagents:");
    try appendAgentLines(a, &out, found.agents);
    return .{ .text = try out.toOwnedSlice(a) };
}

/// `metadataFor` (`subagents-admin.js:172-196`): the full record the package
/// posts when it has no panel to open.
pub fn metadata(ctx: Ctx, agent: Agent) Error!Reply {
    const a = ctx.alloc;
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(a);
    try out.print(a, "Agent: {s} ({s})\nPath: {s}\nDescription: {s}", .{
        agent.name, agent.source.label(), agent.file_path, agent.description,
    });
    try out.print(a, "\nModel: {s}", .{agent.modelOrInherit()});
    if (agent.thinking_off) {
        try out.appendSlice(a, "\nThinking: off");
    } else if (agent.thinking) |thinking| {
        try out.print(a, "\nThinking: {s}", .{thinking});
    }
    if (agent.tools) |tools| try out.print(a, "\nTools: {s}", .{tools});
    if (agent.exclude_tools) |tools| try out.print(a, "\nExcluded tools: {s}", .{tools});
    if (agent.skills) |skills| try out.print(a, "\nSkills: {s}", .{skills});
    try out.print(a, "\nSystem prompt mode: {s}", .{agent.promptMode()});
    try out.print(a, "\nInherit project context: {s}", .{if (agent.inheritProject()) "true" else "false"});
    try out.print(a, "\nInherit global context: {s}", .{if (agent.inheritGlobal()) "true" else "false"});
    try out.print(a, "\nInherit skills: {s}", .{if (agent.inheritSkills()) "true" else "false"});
    if (agent.body.len != 0) try out.print(a, "\n\nSystem Prompt:\n{s}", .{agent.body});
    return .{ .text = try out.toOwnedSlice(a) };
}

// ---------------------------------------------------------------------------
// `/run` — launch one child (`slash-commands.js:598-644`)
// ---------------------------------------------------------------------------

/// `parseInlineConfig` (`slash-commands.js:24-60`):
/// `name[model=…,reads=…,output=…,outputMode=…,skill=…]`.
///
/// The package's keys and its value rules, one for one: `output` is a path,
/// or `false` for "no file" (`single-output.js:88-95`); `outputMode` is
/// accepted only as `inline` or `file-only` (`slash-commands.js:35-37`);
/// `skill` is `false`, or a `+`-separated list of names (`slash-commands.js:42-46`).
const InlineOutput = union(enum) { off, path: []const u8 };

/// `config.skill`: `false` (`disabled`) or the names the caller listed.
const SkillChoice = union(enum) { disabled, names: []const []const u8 };

const InlineConfig = struct {
    timeout_ms: ?[]const u8 = null,
    model: ?[]const u8 = null,
    reads: ?[]const u8 = null,
    output: ?InlineOutput = null,
    output_mode: ?subagents.OutputMode = null,
    skills: ?SkillChoice = null,
};

fn splitPlusList(a: Allocator, value: []const u8) Error![]const []const u8 {
    var out: std.ArrayListUnmanaged([]const u8) = .empty;
    errdefer out.deinit(a);
    var it = std.mem.splitScalar(u8, value, '+');
    while (it.next()) |part| {
        const item = trimmed(part);
        if (item.len == 0) continue;
        try out.append(a, item);
    }
    return out.toOwnedSlice(a);
}

fn parseInlineConfig(a: Allocator, inner: []const u8) Error!InlineConfig {
    var config = InlineConfig{};
    var it = std.mem.splitScalar(u8, inner, ',');
    while (it.next()) |part| {
        const item = trimmed(part);
        if (item.len == 0) continue;
        const eq = std.mem.indexOfScalar(u8, item, '=') orelse {
            if (std.mem.eql(u8, item, "timeoutMs")) config.timeout_ms = "";
            continue;
        };
        const key = trimmed(item[0..eq]);
        const value = trimmed(item[eq + 1 ..]);
        if (std.mem.eql(u8, key, "model")) {
            config.model = if (value.len != 0) value else null;
        } else if (std.mem.eql(u8, key, "timeoutMs")) {
            config.timeout_ms = if (config.timeout_ms == null) value else "";
        } else if (std.mem.eql(u8, key, "reads")) {
            config.reads = if (std.mem.eql(u8, value, "false")) null else value;
        } else if (std.mem.eql(u8, key, "output")) {
            // `config.output = val === "false" ? false : val`
            // (`slash-commands.js:31-33`), and `normalizeSingleOutputOverride`
            // turns it into the run's file (`single-output.js:88-95`): `false`
            // is no file, `true` is the agent's own output — pz's agent
            // definitions have none — and an empty string is no override.
            config.output = if (std.mem.eql(u8, value, "false"))
                .off
            else if (value.len == 0 or std.mem.eql(u8, value, "true"))
                null
            else
                .{ .path = value };
        } else if (std.mem.eql(u8, key, "outputMode")) {
            if (std.mem.eql(u8, value, "inline")) config.output_mode = .inline_answer;
            if (std.mem.eql(u8, value, "file-only")) config.output_mode = .file_only;
        } else if (std.mem.eql(u8, key, "skill") or std.mem.eql(u8, key, "skills")) {
            config.skills = if (std.mem.eql(u8, value, "false"))
                .disabled
            else
                .{ .names = try splitPlusList(a, value) };
        }
    }
    return config;
}

fn parseAgentToken(a: Allocator, token: []const u8) Error!struct { name: []const u8, config: InlineConfig } {
    const bracket = std.mem.indexOfScalar(u8, token, '[') orelse return .{ .name = token, .config = .{} };
    const end = std.mem.lastIndexOfScalar(u8, token, ']') orelse token.len;
    const inner = if (bracket + 1 < end) token[bracket + 1 .. end] else "";
    return .{ .name = token[0..bracket], .config = try parseInlineConfig(a, inner) };
}

// ---------------------------------------------------------------------------
// The `output`, `outputMode` and `skill` options, applied
// ---------------------------------------------------------------------------

/// `resolveSingleOutputPath` (`single-output.js:97-111`): an absolute path is
/// the path, and a relative one resolves against the run's cwd.
fn resolveOutputPath(a: Allocator, cwd: []const u8, output: []const u8) Error![]u8 {
    if (std.fs.path.isAbsolute(output)) return a.dupe(u8, output);
    return std.fs.path.resolve(a, &.{ cwd, output }) catch return error.OutOfMemory;
}

/// `validateFileOnlyOutputMode` (`single-output.js:244-249`): `file-only`
/// names no file is the package's error, in its own words.
fn fileOnlyError(a: Allocator, agent: []const u8) Error![]u8 {
    return std.fmt.allocPrint(a, "Single run ({s}) sets outputMode: \"file-only\" but does not configure an output file. Set output to a path or use outputMode: \"inline\".", .{agent});
}

/// The tools `single-output.js:5-8` counts as unable to write the output
/// file.
const read_only_output_tools = [_][]const u8{
    "read",               "grep",         "find",     "ls",                 "web_search",        "fetch_content",
    "get_search_content", "source_check", "intercom", "contact_supervisor", "structured_output", "watchdog_diff",
};

/// `hasOutputWriteCapability` (`single-output.js:9-14`): a definition that
/// names no tools may write; one whose tools are all read-only may not.
fn hasOutputWriteCapability(tools: ?[]const u8) bool {
    const list = tools orelse return true;
    var any = false;
    var it = std.mem.splitScalar(u8, list, ',');
    while (it.next()) |part| {
        const name = trimmed(part);
        if (name.len == 0) continue;
        any = true;
        var read_only = false;
        for (read_only_output_tools) |known| {
            if (std.mem.eql(u8, known, name)) read_only = true;
        }
        if (!read_only) return true;
    }
    return !any;
}

/// `formatOutputPathInstruction` (`single-output.js:113-136`), the package's
/// words for where the run's artifact goes.
fn outputInstruction(a: Allocator, path: []const u8, can_write: bool) Error![]u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(a);
    if (can_write) {
        try out.print(a, "Write your findings to exactly this path: {s}", .{path});
    } else {
        try out.appendSlice(a, "Return the complete artifact in your final response.\n");
        try out.print(a, "The runtime will persist it to exactly this path: {s}\n", .{path});
        try out.appendSlice(a, "Do not call contact_supervisor merely because no write-capable tool is available.");
    }
    try out.appendSlice(a, "\nThis path is authoritative for this run.\n");
    try out.appendSlice(a, "Ignore any other output filename or output path mentioned elsewhere, including output destinations in the base agent prompt, system prompt, or task instructions.");
    return out.toOwnedSlice(a);
}

/// `injectSingleOutputInstruction` (`single-output.js:169-173`): the output
/// section of the task. The package puts this text in the child's system
/// prompt; the child pz starts gets its system prompt from the agent definition and
/// takes its task over the RPC, so the task is the channel the section rides.
fn injectOutputInstruction(a: Allocator, task: []const u8, path: []const u8, can_write: bool) Error![]u8 {
    const instruction = try outputInstruction(a, path, can_write);
    defer a.free(instruction);
    return std.fmt.allocPrint(a, "{s}\n\n---\n**Output:**\n{s}", .{ task, instruction });
}

/// The skill the package's `resolveSkillPath` finds for a name: the
/// `<name>/SKILL.md` of the profile's skill directory, then the project's.
const Skill = struct {
    /// The `name` frontmatter, or the directory's name.
    name: []const u8,
    description: []const u8,
    /// The absolute path of the file, as the package prints `<location>`.
    file_path: []const u8,
    /// `disable-model-invocation: true`: `buildSkillInjection` leaves it out
    /// of the prompt (`skills.js:646-651`).
    hidden: bool = false,
};

/// The directories the package's skill discovery reads for a run
/// (`skills.js`, Pi's `getAgentDir()` plus the project's two).
fn skillRoots(a: Allocator, ctx: Ctx) Error![]const []const u8 {
    var roots: std.ArrayListUnmanaged([]const u8) = .empty;
    errdefer roots.deinit(a);
    if (ctx.agent_dir) |dir| try roots.append(a, try pathJoin(a, &.{ dir, "skills" }));
    try roots.append(a, try pathJoin(a, &.{ ctx.cwd, ".pi", "skills" }));
    try roots.append(a, try pathJoin(a, &.{ ctx.cwd, ".agents", "skills" }));
    return roots.toOwnedSlice(a);
}

/// `resolveSkillPath` (`skills.js:557-563`) for one name: the first
/// `<root>/<name>/SKILL.md` that exists.
fn findSkill(a: Allocator, roots: []const []const u8, name: []const u8) Error!?Skill {
    if (name.len == 0) return null;
    if (std.mem.indexOfAny(u8, name, "/\\") != null) return null;
    for (roots) |root| {
        const path = try pathJoin(a, &.{ root, name, "SKILL.md" });
        const bytes = readFileAlloc(a, path, 4 * 1024 * 1024) orelse continue;
        const parsed = parseFrontmatter(bytes);
        return .{
            .name = if (parsed.get("name")) |value| try a.dupe(u8, trimmed(value)) else try a.dupe(u8, name),
            .description = if (parsed.get("description")) |value| try a.dupe(u8, trimmed(value)) else "",
            .file_path = path,
            .hidden = if (parsed.get("disable-model-invocation")) |value| (boolField(value) orelse false) else false,
        };
    }
    return null;
}

fn appendEscapedXml(out: *std.ArrayListUnmanaged(u8), a: Allocator, value: []const u8) Error!void {
    for (value) |c| {
        switch (c) {
            '&' => try out.appendSlice(a, "&amp;"),
            '<' => try out.appendSlice(a, "&lt;"),
            '>' => try out.appendSlice(a, "&gt;"),
            else => try out.append(a, c),
        }
    }
}

/// `buildSkillInjection` (`skills.js:645-669`): the `<available_skills>`
/// section of the package's child system prompt. The child pz starts takes its
/// task and its system prompt over the RPC, so the section
/// is the head of the task, in the package's words and order.
fn skillInjection(a: Allocator, skills: []const Skill) Error!?[]u8 {
    var visible: usize = 0;
    for (skills) |skill| {
        if (!skill.hidden) visible += 1;
    }
    if (visible == 0) return null;
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(a);
    try out.appendSlice(a, "The following configured skills are available to this subagent.\n");
    try out.appendSlice(a, "Use the read tool to load a skill's file when the task matches its description.\n");
    try out.appendSlice(a, "When a skill file references a relative path, resolve it against the skill directory (parent of SKILL.md / dirname of the path) and use that absolute path in tool commands.\n");
    try out.appendSlice(a, "\n<available_skills>");
    for (skills) |skill| {
        if (skill.hidden) continue;
        try out.appendSlice(a, "\n  <skill>\n    <name>");
        try appendEscapedXml(&out, a, skill.name);
        try out.appendSlice(a, "</name>\n    <description>");
        try appendEscapedXml(&out, a, skill.description);
        try out.appendSlice(a, "</description>\n    <location>");
        try appendEscapedXml(&out, a, skill.file_path);
        try out.appendSlice(a, "</location>\n  </skill>");
    }
    try out.appendSlice(a, "\n</available_skills>");
    return try out.toOwnedSlice(a);
}

/// The skills a `skill=` option names, resolved the way the package's
/// preflight resolves them (`preflight.js:177-190`): the names it cannot find
/// are the package's `Missing skills: …` refusal, and `pi-subagents` itself is
/// never child-injectable.
const ResolvedSkills = union(enum) {
    none,
    block: []u8,
    refusal: []u8,
};

fn resolveSkills(a: Allocator, ctx: Ctx, choice: ?SkillChoice) Error!ResolvedSkills {
    const wanted_names = switch (choice orelse return .none) {
        .disabled => return .none,
        .names => |list| list,
    };
    if (wanted_names.len == 0) return .none;
    const roots = try skillRoots(a, ctx);
    var resolved: std.ArrayListUnmanaged(Skill) = .empty;
    defer resolved.deinit(a);
    var missing: std.ArrayListUnmanaged([]const u8) = .empty;
    defer missing.deinit(a);
    var orchestration_missing = false;
    for (wanted_names) |name| {
        const wanted = trimmed(name);
        if (wanted.len == 0) continue;
        if (std.mem.eql(u8, wanted, "pi-subagents")) {
            orchestration_missing = true;
            continue;
        }
        const skill = (try findSkill(a, roots, wanted)) orelse {
            try missing.append(a, wanted);
            continue;
        };
        try resolved.append(a, skill);
    }
    if (orchestration_missing) return .{ .refusal = try a.dupe(u8, "The pi-subagents orchestration skill is not child-injectable.") };
    if (missing.items.len != 0) {
        var out: std.ArrayListUnmanaged(u8) = .empty;
        errdefer out.deinit(a);
        try out.appendSlice(a, "Missing skills: ");
        for (missing.items, 0..) |name, index| {
            if (index != 0) try out.appendSlice(a, ", ");
            try out.appendSlice(a, name);
        }
        return .{ .refusal = try out.toOwnedSlice(a) };
    }
    const block = (try skillInjection(a, resolved.items)) orelse return .none;
    return .{ .block = block };
}

/// The file this run's session is written to: `<session dir>/<session id>.jsonl`
/// or the Pi-layout name the `session/path.zig` helpers find. Null when the run
/// has no session file yet.
fn sessionFile(a: Allocator, ctx: Ctx) Error!?[]u8 {
    const dir_path = ctx.session_dir orelse return null;
    const sid = ctx.session_id orelse return null;
    if (dir_path.len == 0 or sid.len == 0) return null;
    var dir = iog.cwd().openDir(iog.get(), dir_path, .{ .iterate = true }) catch return null;
    defer dir.close(iog.get());
    const name = (session_path.findSessionFileAlloc(a, dir, sid) catch return null) orelse return null;
    defer a.free(name);
    return std.fs.path.join(a, &.{ dir_path, name }) catch return error.OutOfMemory;
}

/// The parent's conversation, for `--fork`: the package's `context: "fork"`
/// starts the child from the parent's session file (`execution.js:1642-1646`,
/// `subagent-executor.js:2417-2420`). pz's child takes its conversation over
/// the RPC as its task, so the fork is the parent session's own messages, in
/// the order they were written.
fn forkContext(a: Allocator, ctx: Ctx) Error!?[]u8 {
    const path = (try sessionFile(a, ctx)) orelse return null;
    const bytes = readFileAlloc(a, path, 64 * 1024 * 1024) orelse return null;
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(a);
    var lines = std.mem.splitScalar(u8, bytes, '\n');
    while (lines.next()) |line| {
        const body = trimmed(line);
        if (body.len == 0) continue;
        const parsed = std.json.parseFromSlice(std.json.Value, a, body, .{}) catch continue;
        defer parsed.deinit();
        const root = switch (parsed.value) {
            .object => |object| object,
            else => continue,
        };
        const kind = switch (root.get("type") orelse continue) {
            .string => |value| value,
            else => continue,
        };
        if (!std.mem.eql(u8, kind, "message")) continue;
        const message = switch (root.get("message") orelse continue) {
            .object => |object| object,
            else => continue,
        };
        const role = switch (message.get("role") orelse continue) {
            .string => |value| value,
            else => continue,
        };
        if (!std.mem.eql(u8, role, "user") and !std.mem.eql(u8, role, "assistant")) continue;
        const said = try messageText(a, message.get("content") orelse continue);
        defer a.free(said);
        if (trimmed(said).len == 0) continue;
        try out.print(a, "\n\n{s}: {s}", .{ role, said });
    }
    if (out.items.len == 0) return null;
    const head = "## Parent conversation (forked)\n\nThe child continues the conversation this session had:";
    const body = try out.toOwnedSlice(a);
    defer a.free(body);
    return try std.fmt.allocPrint(a, "{s}{s}", .{ head, body });
}

/// The text of a message's `content`: a string, or the `text` parts of the
/// array Pi writes.
fn messageText(a: Allocator, content: std.json.Value) Error![]u8 {
    switch (content) {
        .string => |value| return a.dupe(u8, value),
        .array => |parts| {
            var out: std.ArrayListUnmanaged(u8) = .empty;
            errdefer out.deinit(a);
            for (parts.items) |part| {
                const object = switch (part) {
                    .object => |value| value,
                    else => continue,
                };
                const kind = switch (object.get("type") orelse continue) {
                    .string => |value| value,
                    else => continue,
                };
                if (!std.mem.eql(u8, kind, "text")) continue;
                const part_text = switch (object.get("text") orelse continue) {
                    .string => |value| value,
                    else => continue,
                };
                if (out.items.len != 0) try out.appendSlice(a, "\n");
                try out.appendSlice(a, part_text);
            }
            return out.toOwnedSlice(a);
        },
        else => return a.dupe(u8, ""),
    }
}

/// The task a child gets: the parent's conversation for a forked child
/// (`{previous}` for a chain step is already inside `task`), then the skills it
/// was given, then the task itself, then the output section.
fn childTask(
    a: Allocator,
    ctx: Ctx,
    base_task: []const u8,
    fork: bool,
    skills: ResolvedSkills,
    output_path: ?[]const u8,
    can_write: bool,
) Error![]u8 {
    var task: []const u8 = base_task;
    if (fork) {
        if (try forkContext(a, ctx)) |context| task = try std.fmt.allocPrint(a, "{s}\n\n{s}", .{ context, task });
    }
    switch (skills) {
        .block => |block| task = try std.fmt.allocPrint(a, "{s}\n\n{s}", .{ block, task }),
        else => {},
    }
    if (output_path) |path| task = try injectOutputInstruction(a, task, path, can_write);
    return a.dupe(u8, task);
}

/// `extractExecutionFlags` (`slash-commands.js:68-87`): trailing `--bg` and
/// `--fork`.
const ExecFlags = struct { args: []const u8, bg: bool = false, fork: bool = false };

fn extractExecutionFlags(raw: []const u8) ExecFlags {
    var out = ExecFlags{ .args = trimmed(raw) };
    while (true) {
        if (std.mem.eql(u8, out.args, "--bg")) {
            out.bg = true;
            out.args = "";
            continue;
        }
        if (std.mem.endsWith(u8, out.args, " --bg")) {
            out.bg = true;
            out.args = trimmed(out.args[0 .. out.args.len - " --bg".len]);
            continue;
        }
        if (std.mem.eql(u8, out.args, "--fork")) {
            out.fork = true;
            out.args = "";
            continue;
        }
        if (std.mem.endsWith(u8, out.args, " --fork")) {
            out.fork = true;
            out.args = trimmed(out.args[0 .. out.args.len - " --fork".len]);
            continue;
        }
        break;
    }
    return out;
}

fn runCommand(ctx: Ctx, arg: []const u8) Error!Reply {
    const a = ctx.alloc;
    const flags = extractExecutionFlags(arg);
    const input = flags.args;
    if (input.len == 0) return text(a, run_usage, true);
    const space = std.mem.indexOfScalar(u8, input, ' ');
    const token = if (space) |i| input[0..i] else input;
    const task = if (space) |i| trimmed(input[i + 1 ..]) else "";
    const parsed = try parseAgentToken(a, token);
    const timeout = if (parsed.config.timeout_ms) |ms| std.fmt.parseInt(i64, ms, 10) catch 0 else subagents.default_run_timeout_ms;
    if (timeout < 1 or timeout > subagents.max_run_timeout_ms) return .{
        .text = try std.fmt.allocPrint(a, "Use timeoutMs between 1 and {d} milliseconds.", .{subagents.max_run_timeout_ms}),
        .is_error = true,
    };
    const found = try discover(ctx);
    const matches = try matchingAgents(a, found.agents, parsed.name);
    if (matches.len == 0) return .{ .text = try unknownAgentText(a, ctx, parsed.name, found), .is_error = true };
    if (matches.len > 1) {
        var out: std.ArrayListUnmanaged(u8) = .empty;
        errdefer out.deinit(a);
        try out.print(a, "Subagent '{s}' is ambiguous. Choose a scope in interactive mode:", .{parsed.name});
        for (matches) |agent| try out.print(a, "\n- {s}: {s}", .{ agent.source.label(), agent.file_path });
        return .{ .text = try out.toOwnedSlice(a), .is_error = true };
    }
    if (try agent_defs.validate(a, matches[0])) |why| return .{ .text = why, .is_error = true };
    const run = ctx.run orelse return text(a, no_action_text, true);
    // `[reads=…]` prefixes the task with the paths that exist
    // (`slash-commands.js:625-629`).
    var final_task: []const u8 = task;
    if (parsed.config.reads) |reads| {
        var existing: std.ArrayListUnmanaged(u8) = .empty;
        defer existing.deinit(a);
        var it = std.mem.splitScalar(u8, reads, '+');
        while (it.next()) |read| {
            if (read.len == 0) continue;
            const full = if (std.fs.path.isAbsolute(read)) read else try pathJoin(a, &.{ ctx.cwd, read });
            if (!exists(full)) continue;
            if (existing.items.len > 0) try existing.appendSlice(a, ", ");
            try existing.appendSlice(a, read);
        }
        if (existing.items.len > 0) {
            final_task = try std.fmt.allocPrint(a, "[Read from: {s}]\n\n{s}", .{ existing.items, task });
        }
    }
    // `output` and `outputMode` (`slash-commands.js:631-637`): the path the run
    // resolves and the mode it validates before the child starts
    // (`execution.js:1613-1626`).
    const mode = parsed.config.output_mode orelse .inline_answer;
    var output_path: ?[]const u8 = null;
    if (parsed.config.output) |output| switch (output) {
        .off => {},
        .path => |path| output_path = try resolveOutputPath(a, ctx.cwd, path),
    };
    if (mode == .file_only and output_path == null) {
        return .{ .text = try fileOnlyError(a, matches[0].name), .is_error = true };
    }
    // `skill` (`slash-commands.js:638-639`) resolves before the child starts;
    // a name the run cannot find is the package's preflight refusal.
    const skills = try resolveSkills(a, ctx, parsed.config.skills);
    switch (skills) {
        .refusal => |message| return .{ .text = message, .is_error = true },
        else => {},
    }
    const child_task = try childTask(a, ctx, final_task, flags.fork, skills, output_path, hasOutputWriteCapability(matches[0].tools));
    var args = subagents.SubagentArgs{
        .agent = matches[0].name,
        .task = child_task,
        .title = task,
        .model = parsed.config.model,
        .timeout_ms = timeout,
        .background = flags.bg,
        .output_path = output_path,
        .output_mode = mode,
    };
    // The child gets the definition the command found: its prompt, its model
    // when the line names none, its thinking level.
    try subagents.applyDefinition(a, &args, matches[0]);
    return launch(ctx, run, args);
}

/// The `formatUnknownAgentError` text (`agents.js:75-95`) of a name no
/// definition file declares.
fn unknownAgentText(a: Allocator, ctx: Ctx, name: []const u8, found: Discovery) Error![]u8 {
    return agent_defs.unknownText(a, ctx.cwd, name, found);
}

/// What a launched child answered with, and what the command shows for it.
const Launch = struct {
    reply: Reply,
    /// The child's own output, owned by the caller's allocator: the package's
    /// `step.output`, which a chain hands to its next step as `{previous}`
    /// (`prompt-workflows.js:196-215`). Null for a background job, which has
    /// no answer yet.
    output: ?[]u8 = null,
};

/// Starts the child the way the package's `launchCommand` does
/// (`slash-commands.js:567-572`).
fn launch(ctx: Ctx, run: *subagents.Run, args: subagents.SubagentArgs) Error!Reply {
    const a = ctx.alloc;
    const launched = try launchDetached(ctx, run, args);
    if (launched.output) |output| a.free(output);
    return launched.reply;
}

/// `anchored, case-sensitive` glob (`watchdogGlobMatch`, `rules.js:11-14`):
/// `*` is any run of characters, `?` one character.
fn globMatch(pattern: []const u8, value: []const u8) bool {
    var p: usize = 0;
    var v: usize = 0;
    var star: ?usize = null;
    var mark: usize = 0;
    while (v < value.len) {
        if (p < pattern.len and pattern[p] == '*') {
            star = p;
            mark = v;
            p += 1;
        } else if (p < pattern.len and (pattern[p] == '?' or pattern[p] == value[v])) {
            p += 1;
            v += 1;
        } else if (star) |s| {
            p = s + 1;
            mark += 1;
            v = mark;
        } else return false;
    }
    while (p < pattern.len and pattern[p] == '*') p += 1;
    return p == pattern.len;
}

/// `modelMatches` (`rules.js:16-19`): the pattern may match the model as
/// given or its base without a thinking suffix.
fn modelMatches(patterns: []const []const u8, model: []const u8) ?[]const u8 {
    const base = prof.splitThinkingSuffix(model).base;
    for (patterns) |pattern| {
        if (globMatch(pattern, model) or globMatch(pattern, base)) return pattern;
    }
    return null;
}

const LaunchViolation = struct {
    summary: []const u8,
    evidence: []const u8,
    recommended_action: []const u8,
};

/// Deny wins over allow; an unknown model cannot be judged (rules.js:21-44).
fn launchViolation(a: Allocator, rules: wd_settings.Rules, agent: []const u8, model: ?[]const u8) Error!?LaunchViolation {
    const m = model orelse return null;
    for (rules.role_models) |rule| {
        if (!std.mem.eql(u8, rule.agent, agent)) continue;
        const note: []const u8 = if (rule.note) |n| if (n.len != 0) n else "" else "";
        const sep: []const u8 = if (note.len != 0) " " else "";
        if (modelMatches(rule.deny, m)) |denied| {
            const action = if (rule.allow.len != 0)
                try std.fmt.allocPrint(a, "Use one of: {s}.", .{try std.mem.join(a, ", ", rule.allow)})
            else
                try a.dupe(u8, "Choose a different model for this role.");
            return .{
                .summary = try std.fmt.allocPrint(a, "Agent '{s}' was launched with denied model '{s}'.", .{ agent, m }),
                .evidence = try std.fmt.allocPrint(a, "subagents.watchdog.rules.roleModels.{s}.deny matches '{s}'.{s}{s}", .{ agent, denied, sep, note }),
                .recommended_action = action,
            };
        }
        if (rule.allow.len == 0 or modelMatches(rule.allow, m) != null) return null;
        const allowed = try std.mem.join(a, ", ", rule.allow);
        return .{
            .summary = try std.fmt.allocPrint(a, "Agent '{s}' was launched with model '{s}', which is not in its allowed list.", .{ agent, m }),
            .evidence = try std.fmt.allocPrint(a, "subagents.watchdog.rules.roleModels.{s}.allow is [{s}].{s}{s}", .{ agent, allowed, sep, note }),
            .recommended_action = try std.fmt.allocPrint(a, "Use one of: {s}.", .{allowed}),
        };
    }
    return null;
}

/// The launch rules in force for this run. A run without a selected profile
/// has no agent directory, so no settings are read at all: resolving against
/// some other directory would apply a real profile's rules to it.
fn launchRules(ctx: Ctx) Error!?wd_settings.Rules {
    const agent_dir = ctx.agent_dir orelse return null;
    const resolved = try wd_settings.resolve(ctx.alloc, agent_dir, ctx.cwd, null);
    if (!resolved.ok) return null;
    return resolved.config.rules;
}

/// The package's text for one rule verdict (`rules.js:52-64`): the block's line
/// `Launch blocked by subagents.watchdog.rules: <summary>` (`:60`), or the
/// warning a `warn` action shows (`:62`, `ruleViolationWarning`: the summary,
/// the rule's evidence and its recommended action).
fn ruleText(a: Allocator, rules: wd_settings.Rules, violation: LaunchViolation) Error!subagents.RuleVerdict {
    if (rules.block) return .{
        .blocked = true,
        .text = try std.fmt.allocPrint(a, "Launch blocked by subagents.watchdog.rules: {s}", .{violation.summary}),
    };
    return .{
        .blocked = false,
        .text = try std.fmt.allocPrint(a, "Watchdog warning: {s}\nEvidence: {s}\nRecommended action: {s}", .{
            violation.summary,
            violation.evidence,
            violation.recommended_action,
        }),
    };
}

/// The rules a run carries, resolved once when the run is built. The settings
/// read allocates paths and strings, so the seam owns an arena for them and
/// releases it with itself.
const RuleSeam = struct {
    arena: std.heap.ArenaAllocator,
    rules: wd_settings.Rules,

    fn check(context: ?*anyopaque, alloc: Allocator, agent: []const u8, model: ?[]const u8) anyerror!?subagents.RuleVerdict {
        const self: *const RuleSeam = @ptrCast(@alignCast(context orelse return null));
        const violation = (try launchViolation(alloc, self.rules, agent, model)) orelse return null;
        return try ruleText(alloc, self.rules, violation);
    }

    fn release(alloc: Allocator, context: ?*anyopaque) void {
        const self: *RuleSeam = @ptrCast(@alignCast(context orelse return));
        var arena = self.arena;
        alloc.destroy(self);
        arena.deinit();
    }
};

/// §6 R-15: puts the package's launch rules on a run, so every launch through
/// `Run` checks them — the `subagent` tool path as well as `/run`'s
/// (`rules.js:55-64`, `subagent-executor.js:3057`, `execution.js`). A run
/// without a selected profile has no agent directory and so no rules.
pub fn installLaunchRules(alloc: Allocator, cwd: []const u8, agent_dir: ?[]const u8, run: *subagents.Run) void {
    const seam = alloc.create(RuleSeam) catch return;
    seam.* = .{ .arena = std.heap.ArenaAllocator.init(alloc), .rules = .{} };
    const resolved = launchRules(.{ .alloc = seam.arena.allocator(), .cwd = cwd, .agent_dir = agent_dir }) catch {
        RuleSeam.release(alloc, seam);
        return;
    };
    const rules = resolved orelse {
        RuleSeam.release(alloc, seam);
        return;
    };
    seam.rules = rules;
    run.rules = .{ .context = seam, .check_fn = RuleSeam.check, .deinit_fn = RuleSeam.release };
}

// ---------------------------------------------------------------------------
// §6 R-07: one child watchdog per launched child (`register-child.js`)
// ---------------------------------------------------------------------------

/// The hooks a test's child watchdog uses in place of the run's own review.
/// Null (the default) is the real review, through the run's model settings.
var g_child_watchdog_hooks: ?wd.Hooks = null;

/// Puts a test's hooks on the child watchdogs created from now on; null
/// restores the real review. The lifecycle, the findings and the delivery stay
/// the run's.
pub fn setChildWatchdogHooks(hooks: ?wd.Hooks) ?wd.Hooks {
    const previous = g_child_watchdog_hooks;
    g_child_watchdog_hooks = hooks;
    return previous;
}

const review_api = @import("../core/providers/api.zig");

/// Only an opted-in review with actual changes needs a timer. The job and
/// abort slot both outlive the monitor. The caller joins it before returning.
const ChildReview = struct {
    job: *subagents.Job,
    deadline: i64,
    cancel_src: review_api.CancelSrc = .{ .vt = &review_api.CancelSrc.Bind(@This(), canceled).vt },
    abort_slot: review_api.AbortSlot = .{},
    finished: std.atomic.Value(bool) = .init(false),
    wait_failed: std.atomic.Value(bool) = .init(false),

    fn init(job: *subagents.Job, timeout_ms: u64) ChildReview {
        const review_ms: i64 = @intCast(@min(timeout_ms, std.math.maxInt(i32)));
        return .{ .job = job, .deadline = @min(job.started_ms +| job.timeout_ms, iog.unixMilli() +| review_ms) };
    }

    fn canceled(self: *ChildReview) bool {
        return self.wait_failed.load(.acquire) or iog.unixMilli() >= self.deadline or self.job.cancellationRequested();
    }

    fn monitor(self: *ChildReview) void {
        while (!self.finished.load(.acquire)) {
            if (self.canceled()) {
                self.abort_slot.abort();
                return;
            }
            const left: u64 = @intCast(@max(1, self.deadline -| iog.unixMilli()));
            iog.sleepNs(@as(u64, @min(25, left)) * std.time.ns_per_ms) catch {
                self.wait_failed.store(true, .release);
                self.abort_slot.abort();
                return;
            };
        }
    }

    fn check(self: *ChildReview, env: wd.ReviewEnv, rt: *wd.Runtime, req: wd.ReviewRequest) wd.ReviewResult {
        if (self.job.cancellationRequested()) return .{ .done = .{ .stop_reason = "aborted" } };
        if (iog.unixMilli() >= self.deadline) return .timeout;
        var scoped = env;
        scoped.cancel = &self.cancel_src;
        scoped.abort_slot = &self.abort_slot;
        const timer = std.Thread.spawn(.{}, monitor, .{self}) catch return .{ .failed = "The child review timer could not start." };
        const result = wd.childReview(scoped, rt, req);
        self.finished.store(true, .release);
        timer.join();
        if (self.wait_failed.load(.acquire)) return .{ .failed = "The child review timer failed." };
        if (self.job.cancellationRequested()) return .{ .done = .{ .stop_reason = "aborted" } };
        if (iog.unixMilli() >= self.deadline) return .timeout;
        return result;
    }
};

/// One launched child's watchdog as `src/app` owns it: the per-child runtime
/// (`ChildRuntime`, `child-status.js`) and the runtime that reviews the child's
/// boundary (`registerChildWatchdog`, `register-child.js:41-123`).
const ChildSeam = struct {
    job: *subagents.Job,
    gpa: Allocator,
    cwd: []const u8,
    agent_dir: []const u8,
    /// A test's hooks: the review, the display and the change signature of a
    /// child's runtime. Null is the run's own.
    override: ?wd.Hooks = null,
    child: ?*wd.ChildWatchdog = null,
    review_env: wd.ReviewEnv,
    /// The child's clarification reached the parent once
    /// (`register-child.js:104-114`).
    clarified: bool = false,

    fn create(gpa: Allocator, cwd: []const u8, agent_dir: []const u8, override: ?wd.Hooks, job: *subagents.Job) Error!*ChildSeam {
        const self = try gpa.create(ChildSeam);
        errdefer gpa.destroy(self);
        const owned_cwd = try gpa.dupe(u8, cwd);
        errdefer gpa.free(owned_cwd);
        self.* = .{
            .gpa = gpa,
            .job = job,
            .cwd = owned_cwd,
            .agent_dir = try gpa.dupe(u8, agent_dir),
            .override = override,
            // A child may outlive the turn which created it. Borrow only
            // run-lifetime metadata, never a turn's cancel or abort slot.
            .review_env = reviewEnvFor(.{
                .alloc = gpa,
                .cwd = owned_cwd,
                .registry = g_registry,
                .current_model = g_current_model,
                .thinking_level = g_thinking,
            }),
        };
        return self;
    }

    fn destroy(self: *ChildSeam) void {
        const gpa = self.gpa;
        if (self.child) |child| child.deinit();
        gpa.free(self.cwd);
        gpa.free(self.agent_dir);
        gpa.destroy(self);
    }

    fn hooks(self: *ChildSeam) wd.Hooks {
        return .{
            .context = self,
            .review = review,
            .review_description = if (self.override) |o| o.review_description else "child model review",
            .display_warning = displayWarning,
            .display_user_warning = displayUserWarning,
            .display_clarification = displayClarification,
            .change_signature = signature,
        };
    }

    /// `createMainWatchdogReview` for a child (`register-child.js:52-55`): the
    /// same review run, over the child's own settings.
    fn review(context: ?*anyopaque, rt: *wd.Runtime, req: wd.ReviewRequest) wd.ReviewResult {
        const self: *ChildSeam = @ptrCast(@alignCast(context.?));
        if (self.override) |o| return o.review(o.context, rt, req);
        var guard = ChildReview.init(self.job, req.timeout_ms);
        return guard.check(self.review_env, rt, req);
    }

    /// `displayWarning` (`register-child.js:59-70`): the child's finding joins
    /// its own list (`child-status.js` `CHILD_WATCHDOG_WARNING_LIMIT`) and
    /// reaches the parent's transcript as a child-origin message.
    fn displayWarning(context: ?*anyopaque, w: wd_settings.Warning, how: wd.Delivery) void {
        const self: *ChildSeam = @ptrCast(@alignCast(context.?));
        self.record(w);
        if (self.override) |o| if (o.display_warning) |hook| hook(o.context, w, how);
        const content = wd_settings.warningContent(std.heap.page_allocator, w) catch |err| {
            watchdogDeliveryError(err);
            return;
        };
        defer std.heap.page_allocator.free(content);
        watchdogDeliver(content, .{ .kind = .warning, .deliver_as = how.deliver_as, .trigger_turn = how.trigger_turn, .origin = .child });
    }

    /// `displayUserWarning` (`register-child.js:71-84`): the package appends an
    /// entry; pz shows it in the transcript and keeps the finding.
    fn displayUserWarning(context: ?*anyopaque, w: wd_settings.Warning) void {
        const self: *ChildSeam = @ptrCast(@alignCast(context.?));
        self.record(w);
        if (self.override) |o| if (o.display_user_warning) |hook| hook(o.context, w);
        const rendered = wd_settings.warningRenderText(std.heap.page_allocator, w) catch |err| {
            watchdogDeliveryError(err);
            return;
        };
        defer std.heap.page_allocator.free(rendered);
        watchdogEmit(rendered);
    }

    fn displayClarification(context: ?*anyopaque, message: []const u8) void {
        const self: *ChildSeam = @ptrCast(@alignCast(context.?));
        if (self.clarified) return;
        self.clarified = true;
        if (self.override) |o| if (o.display_clarification) |hook| hook(o.context, message);
        watchdogEmit(message);
        watchdogDeliver(message, .{ .kind = .clarification, .deliver_as = .steer, .trigger_turn = true, .origin = .child });
    }

    fn signature(context: ?*anyopaque, a: Allocator, cwd: []const u8) ?wd.ChangeSignature {
        const self: *ChildSeam = @ptrCast(@alignCast(context.?));
        if (self.override) |o| if (o.change_signature) |hook| return hook(o.context, a, cwd);
        return wd.gitChangeSignature(a, cwd) catch null;
    }

    /// The child's own finding list (`child-status.js:2`,
    /// `CHILD_WATCHDOG_WARNING_LIMIT`): the category, and what the review
    /// cited as evidence.
    fn record(self: *ChildSeam, w: wd_settings.Warning) void {
        const child = if (self.child) |c| &c.child else return;
        child.recordFinding(.{ .category = w.category, .evidence = w.evidence }) catch {};
    }

    /// `childResolvedConfig` (`register-child.js:10-30`): the child's runtime
    /// runs on the watchdog's own switches, the children's model and thinking,
    /// and the agent's override on top of both. False when the settings give
    /// this child no watchdog (`resolveChildWatchdogConfig`,
    /// `child-status.js:6-30`).
    fn enableForChild(self: *ChildSeam, agent: []const u8) Error!bool {
        const child = self.child.?;
        try child.rt.refreshConfig(child.cwd);
        const resolved = child.rt.config;
        if (!resolved.ok or !resolved.config.enabled) return false;
        if (!resolved.config.children.enabled) return false;
        var enabled = true;
        var model = resolved.config.children.model;
        var thinking = resolved.config.children.thinking;
        for (resolved.config.children.overrides) |override| {
            if (!std.mem.eql(u8, override.agent, agent)) continue;
            if (override.enabled) |value| enabled = value;
            if (override.model) |value| model = value;
            if (override.thinking != .unset) thinking = override.thinking;
        }
        if (!enabled) return false;
        _ = try child.rt.setSessionEnabled(true, child.cwd);
        if (model != null or thinking != .unset) {
            _ = try child.rt.setSessionModel(
                if (model) |value| wd_settings.Change{ .set = value } else .keep,
                switch (thinking) {
                    .unset => .keep,
                    .off => .set_off,
                    .level => |level| .{ .set = level },
                },
                child.cwd,
            );
        }
        // `session_start` (`register-child.js:74-82`): the baseline is the repo
        // as the child found it, and the diff baseline is captured with it.
        try child.rt.bindSession(child.cwd);
        return true;
    }
};

/// The seam's callbacks, over the run's own allocator.
const ChildSeamBinding = struct {
    fn start(context: ?*anyopaque, alloc: Allocator, job: *subagents.Job) anyerror!?*anyopaque {
        const factory: *ChildWatchdogFactory = @ptrCast(@alignCast(context.?));
        const seam = try ChildSeam.create(alloc, factory.cwd, factory.agent_dir, factory.override, job);
        errdefer seam.destroy();
        const hooks = seam.hooks();
        const child = try wd.ChildWatchdog.init(alloc, factory.agent_dir, factory.cwd, .{ .run_id = job.id, .agent = job.agent_id }, hooks);
        seam.child = child;
        if (!(try seam.enableForChild(job.agent_id))) {
            seam.destroy();
            return null;
        }
        return @ptrCast(seam);
    }

    fn boundary(_: ?*anyopaque, handle: *anyopaque, feed: []const u8) void {
        const seam: *ChildSeam = @ptrCast(@alignCast(handle));
        const child = seam.child orelse return;
        child.startForChild(feed) catch |err| {
            std.log.debug("child watchdog review failed: {s}", .{@errorName(err)});
        };
    }

    fn stop(_: ?*anyopaque, handle: *anyopaque) void {
        const seam: *ChildSeam = @ptrCast(@alignCast(handle));
        if (seam.child) |child| child.child.stop() catch {};
    }

    fn destroy(_: ?*anyopaque, _: Allocator, handle: *anyopaque) void {
        const seam: *ChildSeam = @ptrCast(@alignCast(handle));
        seam.destroy();
    }

    fn release(context: ?*anyopaque) void {
        const factory: *ChildWatchdogFactory = @ptrCast(@alignCast(context.?));
        const gpa = factory.gpa;
        gpa.free(factory.cwd);
        gpa.free(factory.agent_dir);
        gpa.destroy(factory);
    }
};

/// One run's child-watchdog factory: what every one of its children's runtimes
/// is built from. Owned by the run; freed by `release`.
const ChildWatchdogFactory = struct {
    gpa: Allocator,
    cwd: []const u8,
    agent_dir: []const u8,
    override: ?wd.Hooks = null,

    fn seam(self: *ChildWatchdogFactory) subagents.ChildWatchdog {
        return .{
            .context = self,
            .start_fn = ChildSeamBinding.start,
            .boundary_fn = ChildSeamBinding.boundary,
            .stop_fn = ChildSeamBinding.stop,
            .destroy_fn = ChildSeamBinding.destroy,
            .deinit_fn = ChildSeamBinding.release,
        };
    }
};

/// §6 R-07: puts the package's per-child watchdog on a run, so both launch
/// points (`runForeground`, `spawnBackground`) build one runtime per child, the
/// way `registerChildWatchdog` does for every child the package launches
/// (`register-child.js:41-123`). A run that already carries one keeps it.
pub fn installChildWatchdog(gpa: Allocator, cwd: []const u8, agent_dir: []const u8, run: *subagents.Run) void {
    if (run.child_watchdog != null) return;
    const factory = gpa.create(ChildWatchdogFactory) catch return;
    factory.* = .{
        .gpa = gpa,
        .cwd = gpa.dupe(u8, cwd) catch {
            gpa.destroy(factory);
            return;
        },
        .agent_dir = gpa.dupe(u8, agent_dir) catch {
            gpa.free(factory.cwd);
            gpa.destroy(factory);
            return;
        },
        .override = g_child_watchdog_hooks,
    };
    run.child_watchdog = factory.seam();
}

/// The child watchdog of one job, for the status report and the tests. Null for
/// a job the settings left unwatched.
pub fn childWatchdogOf(job: *subagents.Job) ?*wd.ChildWatchdog {
    job.fg_mu.lockUncancelable(iog.get());
    defer job.fg_mu.unlock(iog.get());
    const raw = job.child_watchdog orelse return null;
    const seam: *ChildSeam = @ptrCast(@alignCast(raw));
    return seam.child;
}

/// What the rules say about the model the agent starts on. A rule judges a
/// model and not the tag that stands for it, and one that blocks is left out
/// when another model has the tag.
fn firstViolation(a: Allocator, run: *subagents.Run, rules: wd_settings.Rules, args: subagents.SubagentArgs) Error!?LaunchViolation {
    var scratch = std.heap.ArenaAllocator.init(a);
    defer scratch.deinit();
    // A refusal comes from the launch itself, with its reason.
    const models = switch (try run.modelsFor(scratch.allocator(), args.model)) {
        .models => |list| list,
        .refused => return null,
    };
    var first: ?LaunchViolation = null;
    for (models) |name| {
        const violation = (try launchViolation(a, rules, args.agent, name)) orelse return null;
        if (!(try ruleText(scratch.allocator(), rules, violation)).blocked) return violation;
        if (first == null) first = violation;
    }
    return first;
}

/// Why an agent did not start: the reason a person can act on, where there is
/// one.
fn startFailure(a: Allocator, run: *subagents.Run, err: anyerror, comptime what: []const u8) Error!Launch {
    if (err == error.LaunchRuleBlocked) if (run.takeRuleVerdict()) |verdict| {
        defer run.alloc.free(verdict.text);
        return .{ .reply = .{ .text = try a.dupe(u8, verdict.text), .is_error = true } };
    };
    return .{ .reply = .{ .text = try std.fmt.allocPrint(a, what ++ " ({s}).", .{@errorName(err)}), .is_error = true } };
}

fn launchDetached(ctx: Ctx, run: *subagents.Run, args: subagents.SubagentArgs) Error!Launch {
    const a = ctx.alloc;
    var candidate = args;
    // Workflow steps may omit their model; rules judge the same agent default
    // that the child will use, rather than treating a known model as unknown.
    if (candidate.model == null) {
        const found = try discover(ctx);
        const matches = try matchingAgents(a, found.agents, candidate.agent);
        if (matches.len == 1 and matches[0].hasModel()) candidate.model = matches[0].model;
    }
    // Rules apply to every launch without a model call (rules.js:55-64).
    if (try launchRules(ctx)) |rules| {
        if (try firstViolation(a, run, rules, candidate)) |violation| {
            const verdict = try ruleText(a, rules, violation);
            defer a.free(verdict.text);
            if (verdict.blocked) return .{ .reply = .{
                .text = try a.dupe(u8, verdict.text),
                .is_error = true,
            } };
            var inner = try launchRun(ctx, run, candidate);
            const warning = try std.fmt.allocPrint(a, "{s}\n{s}", .{ verdict.text, inner.reply.text });
            a.free(inner.reply.text);
            inner.reply.text = warning;
            return inner;
        }
    }
    return launchRun(ctx, run, candidate);
}

/// The child an interactive run waits for while its screen stays alive: the one
/// of a `/run`, or the current step of a `/prompt-workflow`. The tool API still
/// returns its result to its caller synchronously.
pub const Foreground = struct {
    job: ?*subagents.Job = null,
    /// The prompt workflow whose step `job` is.
    chain: ?*Chain = null,
    /// The workflow script of `/workflows <name>`. The run owns it.
    flow: ?*flows.Flow = null,

    /// Whether a slash command still works. A new turn has to wait for it.
    pub fn busy(self: *const Foreground) bool {
        return self.job != null or self.flow != null;
    }

    /// The person stopped it and it has not ended yet.
    pub fn stopping(self: *const Foreground) bool {
        if (self.chain) |chain| if (chain.stopped) return true;
        if (self.flow) |flow| if (flow.stop_requested.load(.acquire)) return true;
        return if (self.job) |job| job.stop_requested.load(.acquire) else false;
    }

    pub fn deinit(self: *Foreground) void {
        if (self.chain) |chain| chain.destroy();
        self.chain = null;
    }

    pub fn poll(self: *Foreground, a: Allocator) Error!?Reply {
        if (self.flow) |flow| {
            const state = flow.getState();
            if (state.live()) return null;
            self.flow = null;
            return .{ .text = try a.dupe(u8, flow.result), .is_error = state != .done };
        }
        const job = self.job orelse return null;
        const state = job.getState();
        if (job.isBackground()) {
            self.job = null;
            const chain = self.chain orelse return null;
            defer self.deinit();
            const left = chain.plan.steps.len - chain.at - 1;
            if (left == 0) return null;
            return .{ .text = try std.fmt.allocPrint(a, "Step {d} of {d} was detached, so the workflow ends here. Not started: {d} step{s}.", .{
                chain.at + 1, chain.plan.steps.len, left, if (left == 1) "" else "s",
            }) };
        }
        if (!state.terminal()) return null;
        job.joinForeground();
        self.job = null;
        // Terminal fields are immutable and belong to the run. Render the
        // answer directly without copying all of the child's output twice.
        const reply = try foregroundReply(a, job.output_path, .{
            .text = job.result orelse "",
            .output = job.output.items,
            .state = state,
            .err_msg = job.err_msg,
            .saved_output_path = job.saved_output_path,
            .output_reference = job.output_reference,
            .output_error = job.output_error,
            .output_mode = job.output_mode,
            .job_id = job.id,
        });
        const chain = self.chain orelse return reply;
        const total = chain.plan.steps.len;
        if (state == .done and chain.at + 1 == total) {
            self.deinit();
            return reply;
        }
        defer a.free(reply.text);
        // The child may have answered while the stop was on its way. The person
        // stopped the workflow, not the answer.
        if (state != .done or chain.stopped or job.stop_requested.load(.acquire)) {
            defer self.deinit();
            if (total == 1) return .{ .text = try a.dupe(u8, reply.text), .is_error = true };
            return .{
                .text = try std.fmt.allocPrint(a, "The workflow stopped at step {d} of {d} ({s}).\n{s}", .{ chain.at + 1, total, chain.plan.steps[chain.at].name, reply.text }),
                .is_error = true,
            };
        }
        return try chain.next(a, self, job);
    }

    /// Stops the child, and with it the workflow it is a step of.
    pub fn stop(self: *Foreground) void {
        if (self.chain) |chain| chain.stopped = true;
        if (self.flow) |flow| flow.stop_requested.store(true, .release);
        if (self.job) |job| {
            if (job.isLiveForeground()) job.stop_requested.store(true, .release);
        }
    }
};

/// What the steps of one prompt workflow share.
const Plan = struct {
    steps: []const Workflow,
    words: []const []const u8,
    /// `--subagent`: the agent every step plays.
    agent: ?[]const u8,
    fork: bool,
    fresh: bool,

    /// The call of one step. `previous` is what the step before it answered.
    fn call(self: Plan, a: Allocator, ctx: Ctx, index: usize, previous: []const u8) Error!subagents.SubagentArgs {
        const step = self.steps[index];
        const task = try substituteArgs(a, step.body, self.words);
        defer a.free(task);
        const replaced = try std.mem.replaceOwned(u8, a, task, "{previous}", previous);
        defer a.free(replaced);
        // `workflowParams` (`prompt-workflows.js:209-222`): the runtime's
        // `--fork` wins over `--fresh`, which wins over the workflow's own
        // frontmatter; the agent is the override or the step's own.
        const context = if (self.fork) WorkflowContext.fork else if (self.fresh) WorkflowContext.fresh else step.context;
        const about = if (step.description.len == 0) step.name else try std.fmt.allocPrint(a, "{s}: {s}", .{ step.name, step.description });
        return .{
            .agent = self.agent orelse step.agent,
            .task = try childTask(a, ctx, trimmed(replaced), context == .fork, .none, null, true),
            .title = if (self.steps.len == 1) about else try std.fmt.allocPrint(a, "{d}/{d} {s}", .{ index + 1, self.steps.len, about }),
            .model = step.model,
        };
    }
};

/// A prompt workflow an interactive run works through, one child at a time.
/// It owns everything its later steps read: the command that started it is long
/// over by then.
const Chain = struct {
    arena: std.heap.ArenaAllocator,
    ctx: Ctx,
    plan: Plan,
    at: usize = 0,
    /// The person pressed stop: no further step starts.
    stopped: bool = false,

    fn create(gpa: Allocator, ctx: Ctx, plan: Plan) Error!*Chain {
        const chain = try gpa.create(Chain);
        errdefer gpa.destroy(chain);
        chain.* = .{ .arena = std.heap.ArenaAllocator.init(gpa), .ctx = ctx, .plan = plan };
        errdefer chain.arena.deinit();
        const a = chain.arena.allocator();
        const steps = try a.alloc(Workflow, plan.steps.len);
        for (steps, plan.steps) |*copy, step| copy.* = .{
            .name = try a.dupe(u8, step.name),
            .description = try a.dupe(u8, step.description),
            .body = try a.dupe(u8, step.body),
            .file_path = try a.dupe(u8, step.file_path),
            .agent = try a.dupe(u8, step.agent),
            .model = if (step.model) |model| try a.dupe(u8, model) else null,
            .context = step.context,
        };
        const said = try a.alloc([]const u8, plan.words.len);
        for (said, plan.words) |*copy, word| copy.* = try a.dupe(u8, word);
        chain.plan.steps = steps;
        chain.plan.words = said;
        if (plan.agent) |name| chain.plan.agent = try a.dupe(u8, name);
        chain.ctx = .{
            .alloc = a,
            .cwd = try a.dupe(u8, ctx.cwd),
            .agent_dir = if (ctx.agent_dir) |dir| try a.dupe(u8, dir) else null,
            .run = ctx.run,
            .foreground = ctx.foreground,
            .has_ui = ctx.has_ui,
            .session_dir = if (ctx.session_dir) |dir| try a.dupe(u8, dir) else null,
            .session_id = if (ctx.session_id) |id| try a.dupe(u8, id) else null,
        };
        return chain;
    }

    fn destroy(self: *Chain) void {
        const gpa = self.arena.child_allocator;
        self.arena.deinit();
        gpa.destroy(self);
    }

    fn launchStep(self: *Chain, previous: []const u8) Error!Launch {
        const a = self.arena.allocator();
        return launchDetached(self.ctx, self.ctx.run.?, try self.plan.call(a, self.ctx, self.at, previous));
    }

    /// Reports the step that ended and starts the one after it.
    fn next(self: *Chain, a: Allocator, slot: *Foreground, job: *subagents.Job) Error!Reply {
        const step = self.plan.steps[self.at];
        const total = self.plan.steps.len;
        const seconds: u64 = @intCast(@divFloor(@max(0, (job.ended_ms orelse job.started_ms) - job.started_ms), 1000));
        const done = self.at + 1;
        self.at += 1;
        // `previous = step${index}.output` (`prompt-workflows.js:214`): the next
        // step gets the child's own answer, not the line shown for it.
        const launched = try self.launchStep(job.result orelse "");
        const text_out = try std.fmt.allocPrint(a, "\u{2713} Step {d} of {d} done: {s} ({f}){s}{s}", .{
            done, total, step.name, Duration{ .seconds = seconds }, if (launched.reply.text.len == 0) "" else "\n", launched.reply.text,
        });
        if (launched.reply.is_error) slot.deinit();
        return .{ .text = text_out, .is_error = launched.reply.is_error };
    }
};

fn launchRun(ctx: Ctx, run: *subagents.Run, args: subagents.SubagentArgs) Error!Launch {
    const a = ctx.alloc;
    // The run's own rules already answered on this path: `launchDetached` built
    // the reply from the same violation, so a verdict the launch left behind is
    // dropped rather than reported twice.
    defer if (run.takeRuleVerdict()) |verdict| run.alloc.free(verdict.text);
    if (args.background) {
        const job_id = run.spawnBackground(args) catch |err| return startFailure(a, run, err, "subagent: the child agent did not start");
        const notice = if (ctx.foreground != null)
            try std.fmt.allocPrint(a, "Async: {s} [{s}]\nRunning in the background.", .{ args.agent, job_id })
        else
            try subagents.asyncStartedText(a, args.agent, job_id);
        return .{ .reply = .{ .text = notice } };
    }
    if (ctx.foreground) |slot| {
        if (slot.job != null) return .{ .reply = try text(a, "A foreground child is already running.", true) };
        slot.job = run.startForeground(args, null) catch |err| return startFailure(a, run, err, "Subagent did not start");
        return .{ .reply = try text(a, "", false) };
    }
    const outcome = run.runForeground(args, null) catch |err| return startFailure(a, run, err, "subagent: the child agent did not run");
    defer run.alloc.free(outcome.text);
    defer run.alloc.free(outcome.output);
    defer if (outcome.err_msg) |message| run.alloc.free(message);
    defer if (outcome.saved_output_path) |path| run.alloc.free(path);
    defer if (outcome.output_reference) |message| run.alloc.free(message);
    defer if (outcome.output_error) |message| run.alloc.free(message);
    const reply = try foregroundReply(a, args.output_path, outcome);
    errdefer a.free(reply.text);
    return .{ .reply = reply, .output = if (outcome.state == .done) try a.dupe(u8, outcome.text) else null };
}

fn foregroundReply(a: Allocator, output_path: ?[]const u8, outcome: subagents.ForegroundResult) Error!Reply {
    return switch (outcome.state) {
        .done => blk: {
            const answer = try subagents.answerText(a, outcome.text);
            defer a.free(answer);
            // `finalizeSingleOutput` (`single-output.js:397-419`): the saved
            // file's reference follows the answer, a `file-only` run shows the
            // reference alone, and a failed save names the file.
            const shown = try subagents.finalizeOutput(
                a,
                answer,
                output_path,
                outcome.output_mode,
                outcome.saved_output_path,
                outcome.output_reference,
                outcome.output_error,
            );
            break :blk .{ .text = shown };
        },
        .canceled => try text(a, "subagent: the child agent was stopped before it answered.", true),
        else => .{
            .text = try subagents.failedRunText(a, outcome.err_msg orelse "the child agent failed", outcome.output),
            .is_error = true,
        },
    };
}

// ---------------------------------------------------------------------------
// `/subagent-cost` (`slash-commands.js:645-650`, `src/slash/subagent-cost.js`)
// ---------------------------------------------------------------------------

fn costReport(ctx: Ctx) Error!Reply {
    const a = ctx.alloc;
    // `collectSubagentCost(ctx, state)` (`slash-commands.js:648`): the session
    // branch and the run artifacts, then the package's text. §6 R-06: a pz
    // child runs with `--no-session`, so its usage is collected from the run's
    // jobs rather than from a session entry.
    const report = try cost.collect(a, .{
        .cwd = ctx.cwd,
        .session_file = try sessionFile(a, ctx),
        .artifact_dir = (try config_mod.load(a, ctx.agent_dir)).artifact_dir,
        .dirs = try paths.dirs(a, ctx.env),
        .run_children = if (ctx.run) |run| try runChildren(a, run) else &.{},
    });
    return .{ .text = try cost.format(a, report) };
}

/// The run's jobs as the report's children (§6 R-06), in the order the package
/// numbers them: the package reads its children from the session, where a
/// result is recorded when the child completes, so a job's `ended_ms` is its
/// place. A job still running sorts after every finished one, and two jobs
/// that ended in the same millisecond keep their launch order.
fn runChildren(a: Allocator, run: *subagents.Run) Error![]const cost.RunChild {
    const jobs = try run.snapshotJobs(a);
    defer a.free(jobs);
    const Order = struct {
        index: usize,
        /// `ended_ms`, or the largest value for a job still running.
        ended: i64,
    };
    const order = try a.alloc(Order, jobs.len);
    defer a.free(order);
    for (order, 0..) |*slot, index| {
        const job = jobs[index];
        const ended = if (job.getState().terminal()) job.ended_ms else null;
        slot.* = .{ .index = index, .ended = ended orelse std.math.maxInt(i64) };
    }
    std.mem.sort(Order, order, {}, struct {
        fn lessThan(_: void, left: Order, right: Order) bool {
            if (left.ended != right.ended) return left.ended < right.ended;
            return left.index < right.index;
        }
    }.lessThan);
    const children = try a.alloc(cost.RunChild, jobs.len);
    for (order, 0..) |slot, index| {
        const job = jobs[slot.index];
        const usage = job.usageReport();
        children[index] = .{
            .run_id = job.id,
            .agent = job.agent_id,
            .usage = .{
                .input = @floatFromInt(usage.input),
                .output = @floatFromInt(usage.output),
                .cache_read = @floatFromInt(usage.cache_read),
                .cache_write = @floatFromInt(usage.cache_write),
                .cost = @as(f64, @floatFromInt(usage.cost_micro_usd)) / 1_000_000.0,
                .turns = @floatFromInt(usage.turns),
            },
        };
    }
    return children;
}

// ---------------------------------------------------------------------------
// `/subagents-doctor` (`slash-commands.js:651-656`, `src/extension/doctor.js`)
// ---------------------------------------------------------------------------

fn doctorReport(ctx: Ctx) Error!Reply {
    const a = ctx.alloc;
    const found = try discover(ctx);
    const config = try config_mod.load(a, ctx.agent_dir);
    const session_file = try sessionFile(a, ctx);
    const report = try doctor.build(a, .{
        .cwd = ctx.cwd,
        .async_available = ctx.run != null,
        .config = config,
        .env = ctx.env,
        .dirs = try paths.dirs(a, ctx.env),
        .session_file = session_file,
        .session_id = if (session_file != null) session_path.sessionIdOf(ctx.session_id.?) else null,
        .session_name = if (session_file) |file| sessionName(a, file) else null,
        .home = try homeDir(a, ctx.env),
        .agents_user = countSource(found.agents, .user),
        .agents_project = countSource(found.agents, .project),
        .skills = try countSkills(a, ctx),
        .spawn_count = if (ctx.run) |run| run.spawnCount() else 0,
        .active_async = if (ctx.run) |run| run.activeAsync() else 0,
    });
    return .{ .text = report };
}

/// The user's home directory, as Node's `os.homedir()` reads it.
fn homeDir(a: Allocator, env: paths.Env) Error!?[]const u8 {
    for ([_][]const u8{ "USERPROFILE", "HOME" }) |name| {
        if (try env.getTrimmed(a, name)) |value| return value;
    }
    return null;
}

/// The session's name: the last `session_info` entry's `name`
/// (`SessionManager.getSessionName`), set by `/name`.
fn sessionName(a: Allocator, file: []const u8) ?[]const u8 {
    const bytes = readFileAlloc(a, file, 256 * 1024 * 1024) orelse return null;
    var found: ?[]const u8 = null;
    var lines = std.mem.splitScalar(u8, bytes, '\n');
    while (lines.next()) |raw| {
        const body = trimmed(raw);
        if (body.len == 0) continue;
        if (std.mem.indexOf(u8, body, "\"session_info\"") == null) continue;
        const parsed = std.json.parseFromSlice(std.json.Value, a, body, .{}) catch continue;
        if (parsed.value != .object) continue;
        const kind = parsed.value.object.get("type") orelse continue;
        if (kind != .string or !std.mem.eql(u8, kind.string, "session_info")) continue;
        const name = parsed.value.object.get("name") orelse {
            found = null;
            continue;
        };
        found = if (name == .string and trimmed(name.string).len != 0) trimmed(name.string) else null;
    }
    return found;
}

/// The skills the run finds (`discoverAvailableSkills`, `skills.js:702-713`)
/// by the package's source names: the project's `.pi/skills` and
/// `.agents/skills`, and the profile's `skills`. A name the project and the
/// profile both carry counts once, for the project.
fn countSkills(a: Allocator, ctx: Ctx) Error!doctor.SkillCounts {
    var project: std.StringHashMapUnmanaged(void) = .empty;
    var user: std.StringHashMapUnmanaged(void) = .empty;
    const roots = try skillRoots(a, ctx);
    for (roots, 0..) |root, index| {
        // `skillRoots` lists the profile's directory first when there is one.
        const is_user = ctx.agent_dir != null and index == 0;
        const entries = (try listDir(a, root)) orelse continue;
        for (entries) |entry| {
            if (!entry.is_dir) continue;
            const file = try pathJoin(a, &.{ root, entry.name, "SKILL.md" });
            const bytes = readFileAlloc(a, file, 4 * 1024 * 1024) orelse continue;
            const parsed = parseFrontmatter(bytes);
            const name = if (parsed.get("name")) |value| trimmed(value) else entry.name;
            const set = if (is_user) &user else &project;
            try set.put(a, try a.dupe(u8, name), {});
        }
    }
    var only_user: usize = 0;
    var it = user.keyIterator();
    while (it.next()) |name| {
        if (!project.contains(name.*)) only_user += 1;
    }
    return .{ .project = project.count(), .user = only_user };
}

fn countSource(agents: []const Agent, source: Source) usize {
    var n: usize = 0;
    for (agents) |agent| {
        if (agent.source == source) n += 1;
    }
    return n;
}

// ---------------------------------------------------------------------------
// `/subagents-inspect-rpc` (`slash-commands.js:657-673`)
// ---------------------------------------------------------------------------

fn inspectRpc(ctx: Ctx) Error!Reply {
    // The package's message for a TUI surface (`slash-commands.js:660-663`): an
    // inspection reply exists only on an RPC host.
    if (ctx.has_ui) return text(ctx.alloc, "Inspection replies are available over RPC. Use /subagents-fleet to see the current session.", false);
    // Without a UI the package answers nothing at all (`slash-commands.js:665`).
    return text(ctx.alloc, "", false);
}

// ---------------------------------------------------------------------------
// `/subagents-guide` (`slash-commands.js:674-687`, `src/extension/subagent-guide.js`)
// ---------------------------------------------------------------------------

/// `SUBAGENT_GUIDE_TOPICS` (`subagent-guide.js:4-16`).
pub const guide_topics = [_][]const u8{
    "overview",
    "workflows",
    "agents",
    "missions",
    "observability",
    "tool-reference",
    "configuration",
    "models",
    "watchdog",
    "extension-api",
    "council",
};

fn isGuideTopic(topic: []const u8) bool {
    for (guide_topics) |known| {
        if (std.mem.eql(u8, known, topic)) return true;
    }
    return false;
}

/// `SUBAGENT_GUIDE_TOPICS.join(", ")`.
const guide_topic_list = blk: {
    var out: []const u8 = "";
    for (guide_topics, 0..) |topic, index| {
        out = out ++ (if (index == 0) "" else ", ") ++ topic;
    }
    break :blk out;
};

/// The package's shipped markdown, byte for byte. `subagent-guide.js:33-35`
/// reads `README.md` for `overview`, `docs/<topic>.md` for a docs topic and the
/// three `COUNCIL_FILES` for `council`; these are those files, vendored from
/// `7613250:.pi-ref/packages/pi-subagents@0.73.1/` with the provenance note in
/// `src/app/subagents_guide/PROVENANCE.md`.
const guide_readme = @embedFile("subagents_guide/README.md");
const guide_workflows = @embedFile("subagents_guide/docs/workflows.md");
const guide_agents = @embedFile("subagents_guide/docs/agents.md");
const guide_missions = @embedFile("subagents_guide/docs/missions.md");
const guide_observability = @embedFile("subagents_guide/docs/observability.md");
const guide_tool_reference = @embedFile("subagents_guide/docs/tool-reference.md");
const guide_configuration = @embedFile("subagents_guide/docs/configuration.md");
const guide_models = @embedFile("subagents_guide/docs/models.md");
const guide_watchdog = @embedFile("subagents_guide/docs/watchdog.md");
const guide_extension_api = @embedFile("subagents_guide/docs/extension-api.md");

/// The package's `COUNCIL_FILES` (`subagent-guide.js:18-22`): the file the
/// `council` topic serves and the two references it tells the model to read.
/// The marker in front of each body is the package's own string from that
/// list, which is written with `/` on every platform, and the bodies are
/// joined with a blank line (`subagent-guide.js:36-38`).
const council_files = [_]struct { marker: []const u8, body: []const u8 }{
    .{ .marker = "skills/council-mode/SKILL.md", .body = @embedFile("subagents_guide/council/SKILL.md") },
    .{ .marker = "skills/council-mode/references/pass-contracts.md", .body = @embedFile("subagents_guide/council/pass-contracts.md") },
    .{ .marker = "skills/pi-subagents/references/execution-controls.md", .body = @embedFile("subagents_guide/council/execution-controls.md") },
};

/// The package's own file for a docs topic, or null for a topic that reads
/// more than one file (`council`).
fn guideDoc(topic: []const u8) ?[]const u8 {
    if (std.mem.eql(u8, topic, "overview")) return guide_readme;
    if (std.mem.eql(u8, topic, "workflows")) return guide_workflows;
    if (std.mem.eql(u8, topic, "agents")) return guide_agents;
    if (std.mem.eql(u8, topic, "missions")) return guide_missions;
    if (std.mem.eql(u8, topic, "observability")) return guide_observability;
    if (std.mem.eql(u8, topic, "tool-reference")) return guide_tool_reference;
    if (std.mem.eql(u8, topic, "configuration")) return guide_configuration;
    if (std.mem.eql(u8, topic, "models")) return guide_models;
    if (std.mem.eql(u8, topic, "watchdog")) return guide_watchdog;
    if (std.mem.eql(u8, topic, "extension-api")) return guide_extension_api;
    return null;
}

/// What `readSubagentGuide` answers for a topic (`subagent-guide.js:23-45`):
/// the topic's markdown as the package ships it. Null when the topic names no
/// file, which no topic of `guide_topics` does.
fn guideBody(a: Allocator, topic: []const u8) Error!?[]u8 {
    if (std.mem.eql(u8, topic, "council")) {
        var out: std.ArrayListUnmanaged(u8) = .empty;
        errdefer out.deinit(a);
        for (council_files, 0..) |file, index| {
            if (index != 0) try out.appendSlice(a, "\n\n");
            try out.print(a, "<!-- {s} -->\n\n{s}", .{ file.marker, file.body });
        }
        return try out.toOwnedSlice(a);
    }
    const doc = guideDoc(topic) orelse return null;
    return try a.dupe(u8, doc);
}

/// `readSubagentGuide`'s unknown-topic answer (`subagent-guide.js:29-31`).
fn unknownTopicText(a: Allocator, topic: []const u8) Error![]u8 {
    return std.fmt.allocPrint(a, "Unknown subagents guide topic '{s}'. Valid topics: {s}. No files were changed.", .{ topic, guide_topic_list });
}

fn guideReport(ctx: Ctx, arg: []const u8) Error!Reply {
    const a = ctx.alloc;
    const topic = trimmed(arg);
    if (std.mem.indexOfAny(u8, topic, " \t") != null) return text(a, guide_usage, true);
    const wanted = if (topic.len == 0) "overview" else topic;
    if (!isGuideTopic(wanted)) return .{ .text = try unknownTopicText(a, wanted) };
    const body = (try guideBody(a, wanted)) orelse return .{ .text = try unknownTopicText(a, wanted) };
    return .{ .text = body };
}

// ---------------------------------------------------------------------------
// `/subagents-refine` (`slash-commands.js:688-699`)
// ---------------------------------------------------------------------------

/// The proposal child of `/subagents-refine`: a foreground run of the
/// package's `reviewer` agent (`subagent-executor.js:6168-6176`).
const ProposalChild = struct {
    run: ?*subagents.Run,
    cwd: []const u8,
    agent_dir: ?[]const u8,

    fn call(context: ?*anyopaque, a: Allocator, task: []const u8) refine_mod.Proposed {
        const raw: *anyopaque = context.?;
        const self: *ProposalChild = @ptrCast(@alignCast(raw));
        const run = self.run orelse return .{ .failed = "the run has no child agents" };
        // The proposal agent resolves like any other: its definition is the
        // child's role, and a project without one gets a refusal, not a child
        // that plays no role.
        var scratch = std.heap.ArenaAllocator.init(a);
        defer scratch.deinit();
        var args = subagents.SubagentArgs{ .agent = refine_mod.proposal_agent, .task = task };
        const dirs = subagents.AgentDirs{ .cwd = self.cwd, .agent_dir = self.agent_dir };
        if (subagents.resolveArgs(scratch.allocator(), dirs, &args) catch return .{ .failed = "out of memory" }) |refusal| {
            return .{ .failed = a.dupe(u8, refusal) catch "the proposal agent could not be resolved" };
        }
        const outcome = run.runForeground(args, null) catch |err| {
            return .{ .failed = @errorName(err) };
        };
        defer run.alloc.free(outcome.text);
        defer run.alloc.free(outcome.output);
        defer if (outcome.err_msg) |message| run.alloc.free(message);
        defer if (outcome.saved_output_path) |path| run.alloc.free(path);
        defer if (outcome.output_reference) |message| run.alloc.free(message);
        defer if (outcome.output_error) |message| run.alloc.free(message);
        if (outcome.state != .done) {
            const why = outcome.err_msg orelse "the child agent was stopped before it answered";
            return .{ .failed = a.dupe(u8, why) catch "the child agent failed" };
        }
        return .{ .text = a.dupe(u8, outcome.text) catch return .{ .failed = "out of memory" } };
    }
};

/// `/subagents-refine <agent>` (`slash-commands.js:688-699`) runs the
/// package's `refine` action (`agent-refinements.js:464-568`).
fn refineCommand(ctx: Ctx, arg: []const u8) ExecError!Reply {
    const a = ctx.alloc;
    const w = words(arg);
    if (w.len != 1) return text(a, refine_usage, true);
    const found = try discover(ctx);
    // `resolveAgentName`: the canonical name, the project's definition ahead
    // of the user's (`discover` sorts by the package's source rank).
    var agent: ?Agent = null;
    for (found.agents) |candidate| {
        if (std.mem.eql(u8, candidate.name, w.items[0])) {
            agent = candidate;
            break;
        }
    }
    const chosen = agent orelse return .{ .text = try unknownAgentText(a, ctx, w.items[0], found), .is_error = true };
    var jobs: []const *subagents.Job = &.{};
    if (ctx.run) |run| jobs = try run.snapshotJobs(a);
    var child = ProposalChild{ .run = ctx.run, .cwd = ctx.cwd, .agent_dir = ctx.agent_dir };
    const outcome = try refine_mod.refine(
        a,
        ctx.cwd,
        .{ .name = chosen.name, .source = chosen.source.label(), .file_path = chosen.file_path, .system_prompt = chosen.body },
        jobs,
        .{ .context = &child, .call = ProposalChild.call },
        iog.unixMilli(),
    );
    return .{ .text = outcome.text, .is_error = outcome.is_error };
}

// ---------------------------------------------------------------------------
// `/subagents-fleet` (`slash-commands.js:700-703`, `:575-591`)
// ---------------------------------------------------------------------------

pub fn fleetState(job: *const subagents.Job, state: subagents.JobState) []const u8 {
    return switch (state) {
        .running => if (job.stop_requested.load(.acquire)) "stopping" else if (job.steer_closed.load(.acquire)) "finishing" else if (job.replying.load(.acquire)) "replying" else "running",
        .done => "complete",
        .err => if (job.timed_out) "timed out" else "failed",
        .canceled => "stopped",
    };
}

fn fleetReport(ctx: Ctx) Error!Reply {
    const a = ctx.alloc;
    const run = ctx.run orelse return text(a, no_action_text, true);
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(a);
    try out.appendSlice(a, "Subagent fleet");
    const jobs = try run.snapshotJobs(a);
    defer a.free(jobs);
    if (jobs.len == 0) {
        try out.appendSlice(a, "\n\nNo subagent runs in this session.");
        return .{ .text = try out.toOwnedSlice(a) };
    }
    for (jobs) |job| {
        const state = job.getState();
        try out.print(a, "\n\n{s} · {s} · {s}", .{ job.id, job.agent_id, fleetState(job, state) });
        if (state.terminal()) {
            if (job.ended_ms) |ended| {
                if (job.started_ms != 0) try out.print(a, " · {d}ms", .{ended - job.started_ms});
            }
        } else {
            try out.print(a, " · stop: /subagents-stop {s}", .{job.id});
        }
    }
    return .{ .text = try out.toOwnedSlice(a) };
}

// ---------------------------------------------------------------------------
// `/subagents-detach` (`slash-commands.js:704-736`)
// ---------------------------------------------------------------------------

/// The foreground run `/subagents-detach` addresses: `selectForegroundDetachControl`
/// (`slash-commands.js:192-205`). A requested id (or prefix) picks among the
/// runs that still work in the foreground; no id picks the latest one.
const DetachChoice = union(enum) { none, ambiguous: []u8, job: *subagents.Job };

fn selectDetachJob(a: Allocator, run: *subagents.Run, requested: []const u8) ExecError!DetachChoice {
    const jobs = try run.snapshotJobs(a);
    var matches: std.ArrayListUnmanaged(*subagents.Job) = .empty;
    for (jobs) |job| {
        if (!job.isLiveForeground()) continue;
        if (requested.len != 0 and !std.mem.startsWith(u8, job.id, requested)) continue;
        try matches.append(a, job);
    }
    if (matches.items.len == 0) return .none;
    if (requested.len == 0) {
        // `singleControls.sort(updatedAt desc)[0]`: the newest run; of two
        // started in the same millisecond, the later one.
        var newest = matches.items[0];
        for (matches.items[1..]) |job| {
            if (job.started_ms >= newest.started_ms) newest = job;
        }
        return .{ .job = newest };
    }
    // pz's ids are sequential, so `subagent-1` is also the prefix of
    // `subagent-10`: a full id picks its own run. The package's ids are
    // random, where an exact id is never a prefix of another.
    for (matches.items) |job| {
        if (std.mem.eql(u8, job.id, requested)) return .{ .job = job };
    }
    if (matches.items.len == 1) return .{ .job = matches.items[0] };
    var ids: std.ArrayListUnmanaged(u8) = .empty;
    for (matches.items, 0..) |job, index| {
        if (index != 0) try ids.appendSlice(a, ", ");
        try ids.appendSlice(a, job.id);
    }
    return .{ .ambiguous = try std.fmt.allocPrint(a, "Ambiguous foreground run id prefix '{s}' matched: {s}. Provide a longer id.", .{ requested, ids.items }) };
}

/// `/subagents-detach` (`slash-commands.js:704-736`): hands the foreground
/// run to the background without terminating its child.
fn detachCommand(ctx: Ctx, arg: []const u8) ExecError!Reply {
    const a = ctx.alloc;
    const id = trimmed(arg);
    const choice: DetachChoice = if (ctx.run) |run| try selectDetachJob(a, run, id) else .none;
    switch (choice) {
        .ambiguous => |message| return .{ .text = message, .is_error = true },
        .none => {
            // `slash-commands.js:722`
            if (id.len == 0) return text(a, "No active foreground single-subagent run to detach.", false);
            return .{ .text = try std.fmt.allocPrint(a, "No active foreground run found for '{s}'.", .{id}) };
        },
        .job => |job| {
            const run = ctx.run.?;
            if (!run.detach(job.id)) return .{ .text = try std.fmt.allocPrint(a, "Foreground run {s} is not currently detachable.", .{job.id}) };
            // `slash-commands.js:732`: the package names `status` and
            // `bg_wait` for the way back.
            return .{ .text = try std.fmt.allocPrint(a, "Detached foreground run {s} without terminating its child. Use /subagents-fleet to inspect it or /subagents-stop {s} to stop it. It runs until this session closes.", .{ job.id, job.id }) };
        },
    }
}

// ---------------------------------------------------------------------------
// `/subagents-stop` (`slash-commands.js:738-776`)
// ---------------------------------------------------------------------------

fn stopCommand(ctx: Ctx, arg: []const u8) Error!Reply {
    const a = ctx.alloc;
    const w = words(arg);
    if (w.len > 2) return text(a, stop_usage, false);
    if (w.len >= 1) {
        const id = w.items[0];
        const run = ctx.run orelse return text(a, no_action_text, true);
        // `<run-id> <child-id>` names one child of a fan-out; pz has one child
        // per job, so a child id addresses nothing.
        if (w.len == 2) return .{ .text = try std.fmt.allocPrint(a, "No current-session async run found for '{s}'.", .{id}) };
        if (run.findFlow(id)) |flow| {
            const live = flow.getState().live();
            if (live) flow.stop_requested.store(true, .release);
            return .{ .text = try std.fmt.allocPrint(a, "{s}", .{if (live) "Stopping the workflow and its agents." else "That workflow has already ended."}) };
        }
        const job = run.findJob(id) orelse return .{ .text = try std.fmt.allocPrint(a, "No current-session async run found for '{s}'.", .{id}) };
        if (job.getState().terminal()) return .{ .text = try std.fmt.allocPrint(a, "Subagent run '{s}' is not running.", .{id}) };
        run.stop(id) catch |err| return .{
            .text = try std.fmt.allocPrint(a, "Subagent run '{s}' could not be stopped ({s}).", .{ id, @errorName(err) }),
            .is_error = true,
        };
        return .{ .text = try std.fmt.allocPrint(a, "Stopped subagent run '{s}'.", .{id}) };
    }
    // No run id: the package lists the current-session runs to stop
    // (`stopFallbackText`, `slash-commands.js:174-187`) and, without a UI,
    // prints that list instead of opening its selector.
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(a);
    var targets: usize = 0;
    if (ctx.run) |run| {
        const jobs = try run.snapshotJobs(a);
        defer a.free(jobs);
        for (try run.snapshotFlows(a)) |flow| {
            if (!flow.getState().live()) continue;
            if (targets == 0) try out.appendSlice(a, "Subagent stop targets:\n");
            targets += 1;
            try out.print(a, "\n- {s} · {s} · running", .{ flow.id.text(), flow.nameNow().text() });
            try out.print(a, "\n  slash: /subagents-stop {s}", .{flow.id.text()});
        }
        for (jobs) |job| {
            if (job.getState().terminal() or job.flow != null) continue;
            if (targets == 0) try out.appendSlice(a, "Subagent stop targets:\n");
            targets += 1;
            try out.print(a, "\n- {s} · {s} · running", .{ job.id, job.agent_id });
            try out.print(a, "\n  running · {s}", .{ctx.cwd});
            try out.print(a, "\n  slash: /subagents-stop {s}", .{job.id});
        }
    }
    if (targets == 0) return text(a, "No active current-session async runs or scheduled subagent runs to stop.", false);
    return .{ .text = try out.toOwnedSlice(a) };
}

// ---------------------------------------------------------------------------
// `/subagents-steer` (`slash-commands.js:777-848`)
// ---------------------------------------------------------------------------

fn steerCommand(ctx: Ctx, arg: []const u8) Error!Reply {
    const a = ctx.alloc;
    const w = words(arg);
    if (w.len == 0 or std.mem.startsWith(u8, w.items[0], "--")) return text(a, steer_usage, false);
    const id = w.items[0];
    var message_start: usize = 1;
    if (w.len >= 3 and std.mem.eql(u8, w.items[1], "--child") and !std.mem.startsWith(u8, w.items[2], "--")) {
        // `--child <child-id>` names one child of a fan-out; pz has one child
        // per job, so the selector is accepted and the run answers.
        message_start = 3;
    }
    var message: std.ArrayListUnmanaged(u8) = .empty;
    defer message.deinit(a);
    for (w.items[message_start..w.len], 0..) |word, index| {
        if (index != 0) try message.append(a, ' ');
        try message.appendSlice(a, word);
    }
    if (message.items.len == 0) return text(a, steer_usage, false);
    const run = ctx.run orelse return text(a, no_action_text, true);
    const job = run.findJob(id) orelse return .{ .text = try std.fmt.allocPrint(a, "No current-session async run found for '{s}'.", .{id}) };
    if (job.getState() != .running) return .{ .text = try std.fmt.allocPrint(a, "Subagent run '{s}' is not running.", .{id}) };
    run.steer(id, message.items) catch |err| {
        if (err == error.FrameTooLarge) return text(a, steer_too_large, true);
        if (err == error.SteerQueueFull) return text(a, steer_queue_full, true);
        if (err == error.Finishing) return text(a, steer_finishing, true);
        return .{
            .text = try std.fmt.allocPrint(a, "Subagent run '{s}' could not be steered ({s}).", .{ id, @errorName(err) }),
            .is_error = true,
        };
    };
    return .{ .text = try std.fmt.allocPrint(a, "Steered subagent run '{s}'.", .{id}) };
}

// ---------------------------------------------------------------------------
// `/prompt-workflow` (`src/slash/prompt-workflows.js:235-274`)
// ---------------------------------------------------------------------------

/// `RESERVED_COMMAND_NAMES` (`prompt-workflows.js:6-15`).
const reserved_workflow_names = [_][]const u8{
    "chain-prompts", "prompt-workflow", "run",              "chain",
    "parallel",      "run-chain",       "subagents-doctor", "subagents-models",
};

pub const Workflow = struct {
    name: []const u8,
    description: []const u8,
    body: []const u8,
    file_path: []const u8,
    agent: []const u8,
    model: ?[]const u8 = null,
    chain: ?[]const u8 = null,
    /// The context the frontmatter asks for (`prompt-workflows.js:100-105`):
    /// `inheritContext: true` or `fork: true` is a fork, `fresh: true` a fresh
    /// child.
    context: ?WorkflowContext = null,
};

/// The package's `context` for a prompt workflow (`prompt-workflows.js:102-105`).
pub const WorkflowContext = enum { fork, fresh };

fn workflowLessThan(_: void, left: Workflow, right: Workflow) bool {
    return std.mem.order(u8, left.name, right.name) == .lt;
}

fn isReservedWorkflowName(name: []const u8) bool {
    for (reserved_workflow_names) |reserved| {
        if (std.mem.eql(u8, reserved, name)) return true;
    }
    return false;
}

fn loadWorkflow(a: Allocator, path: []const u8) Error!?Workflow {
    const bytes = readFileAlloc(a, path, 4 * 1024 * 1024) orelse return null;
    const base = std.fs.path.basename(path);
    const name_end = if (std.mem.endsWith(u8, base, ".md")) base.len - 3 else base.len;
    const name = try a.dupe(u8, base[0..name_end]);
    if (name.len == 0 or isReservedWorkflowName(name)) return null;
    const parsed = parseFrontmatter(bytes);
    const subagent = if (parsed.get("subagent")) |value| trimmed(value) else "";
    var out = Workflow{
        .name = name,
        .description = if (parsed.get("description")) |value| try a.dupe(u8, trimmed(value)) else try firstLine(a, parsed.rest),
        .body = try a.dupe(u8, parsed.rest),
        .file_path = try a.dupe(u8, path),
        .agent = if (subagent.len == 0 or std.mem.eql(u8, subagent, "true")) "delegate" else try a.dupe(u8, subagent),
    };
    if (parsed.get("model")) |value| out.model = try a.dupe(u8, trimmed(value));
    if (parsed.get("chain")) |value| out.chain = try a.dupe(u8, trimmed(value));
    // `...(booleanField(frontmatter, "inheritContext") === true ||
    // booleanField(frontmatter, "fork") === true ? { context: "fork" } : {})`
    // and the `fresh` line beside it (`prompt-workflows.js:102-105`). A `fork`
    // wins over a `fresh`, the way the command's own flag does.
    const fork_field = if (parsed.get("fork")) |value| boolField(value) orelse false else false;
    const inherit_field = if (parsed.get("inheritContext")) |value| boolField(value) orelse false else false;
    const fresh_field = if (parsed.get("fresh")) |value| boolField(value) orelse false else false;
    if (fork_field or inherit_field) out.context = .fork else if (fresh_field) out.context = .fresh;
    return out;
}

/// `discoverPromptWorkflows` (`prompt-workflows.js:117-126`): the `.md` files
/// of the prompt directories, one per name, sorted.
pub fn discoverWorkflows(ctx: Ctx) Error![]Workflow {
    const a = ctx.alloc;
    var dirs: std.ArrayListUnmanaged([]const u8) = .empty;
    defer dirs.deinit(a);
    // `getPromptDirectories(cwd)`: the package's own prompts, then the user's
    // and the project's. pz reads the profile's and the project's, the two it
    // has.
    if (ctx.agent_dir) |dir| try dirs.append(a, try pathJoin(a, &.{ dir, "prompts" }));
    try dirs.append(a, try pathJoin(a, &.{ ctx.cwd, ".pi", "prompts" }));
    try dirs.append(a, try pathJoin(a, &.{ ctx.cwd, ".agents", "prompts" }));
    var out: std.ArrayListUnmanaged(Workflow) = .empty;
    errdefer out.deinit(a);
    for (dirs.items) |dir| {
        const entries = (try listDir(a, dir)) orelse continue;
        for (entries) |entry| {
            if (!entry.is_file or !std.mem.endsWith(u8, entry.name, ".md")) continue;
            const workflow = (try loadWorkflow(a, try pathJoin(a, &.{ dir, entry.name }))) orelse continue;
            var replaced = false;
            for (out.items) |*existing| {
                if (!std.mem.eql(u8, existing.name, workflow.name)) continue;
                existing.* = workflow;
                replaced = true;
            }
            if (!replaced) try out.append(a, workflow);
        }
    }
    std.mem.sort(Workflow, out.items, {}, workflowLessThan);
    return try out.toOwnedSlice(a);
}

/// `formatWorkflowList` (`prompt-workflows.js:220-226`).
fn formatWorkflowList(a: Allocator, workflows: []const Workflow) Error![]u8 {
    if (workflows.len == 0) return a.dupe(u8, "No prompt workflows found in package, user, or project prompts.");
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(a);
    try out.appendSlice(a, "Prompt workflows:");
    for (workflows) |workflow| try out.print(a, "\n- {s}: {s} ({s})", .{ workflow.name, workflow.description, workflow.file_path });
    return try out.toOwnedSlice(a);
}

fn findWorkflow(workflows: []const Workflow, name: []const u8) ?Workflow {
    for (workflows) |workflow| {
        if (std.mem.eql(u8, workflow.name, name)) return workflow;
    }
    return null;
}

/// `shellWords` (`prompt-workflows.js:128-164`): the words of an argument
/// line, with single and double quotes and a backslash escape.
fn shellWords(a: Allocator, raw: []const u8) Error![]const []const u8 {
    var out: std.ArrayListUnmanaged([]const u8) = .empty;
    errdefer out.deinit(a);
    var current: std.ArrayListUnmanaged(u8) = .empty;
    defer current.deinit(a);
    var started = false;
    var quote: u8 = 0;
    var escaped = false;
    for (raw) |c| {
        if (escaped) {
            try current.append(a, c);
            escaped = false;
            started = true;
            continue;
        }
        if (c == '\\') {
            escaped = true;
            continue;
        }
        if (quote != 0) {
            if (c == quote) quote = 0 else try current.append(a, c);
            continue;
        }
        if (c == '\'' or c == '"') {
            quote = c;
            started = true;
            continue;
        }
        if (isSpace(c)) {
            if (started) {
                try out.append(a, try current.toOwnedSlice(a));
                current = .empty;
                started = false;
            }
            continue;
        }
        try current.append(a, c);
        started = true;
    }
    if (started) try out.append(a, try current.toOwnedSlice(a));
    return try out.toOwnedSlice(a);
}

/// `substituteArgs` (`prompt-workflows.js:166-174`).
fn substituteArgs(a: Allocator, template: []const u8, args: []const []const u8) Error![]u8 {
    var joined: std.ArrayListUnmanaged(u8) = .empty;
    defer joined.deinit(a);
    for (args, 0..) |value, index| {
        if (index != 0) try joined.append(a, ' ');
        try joined.appendSlice(a, value);
    }
    const all = try std.mem.replaceOwned(u8, a, template, "$ARGUMENTS", joined.items);
    defer a.free(all);
    return std.mem.replaceOwned(u8, a, all, "$@", joined.items);
}

/// `/workflows`: what is saved and what ran in this session. With a name it
/// runs the saved script and shows its answer; the words behind the name are
/// the script's `args`: JSON when they read as JSON, else one text.
fn workflowsCommand(ctx: Ctx, arg: []const u8) Error!Reply {
    const a = ctx.alloc;
    const run = ctx.run orelse return text(a, "This run has no agents, so it has no workflows.", true);
    const dirs = run.agent_dirs orelse return text(a, "This run has no profile folder, so it has no saved workflows.", true);
    const line = trimmed(arg);
    if (line.len == 0) return workflowsList(a, run, dirs);
    const end = std.mem.indexOfAny(u8, line, " \t\r\n") orelse line.len;
    const name = line[0..end];
    const words_after = trimmed(line[end..]);
    if (ctx.busy) return text(a, "Finish the active turn and queued messages before running a workflow.", true);
    const args: std.json.Value = if (words_after.len == 0) .null else std.json.parseFromSliceLeaky(std.json.Value, a, words_after, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => .{ .string = words_after },
    };
    var call: std.json.ObjectMap = .empty;
    try call.put(a, "name", .{ .string = name });
    if (args != .null) try call.put(a, "args", args);
    const started = flows.launch(a, run, .{ .object = call }, .{ .detached = ctx.foreground != null }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .text = try std.fmt.allocPrint(a, "The workflow did not start ({s}).", .{@errorName(err)}), .is_error = true },
    };
    const flow = switch (started) {
        .refused => |why| return text(a, why, true),
        .flow => |flow| flow,
    };
    if (ctx.foreground) |slot| {
        slot.flow = flow;
        return text(a, "", false);
    }
    return text(a, flow.result, flow.getState() != .done);
}

fn workflowsList(a: Allocator, run: *subagents.Run, dirs: subagents.AgentDirs) Error!Reply {
    const saved = flows.listSaved(a, dirs) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .text = try std.fmt.allocPrint(a, "The saved workflows cannot be read ({s}).", .{@errorName(err)}), .is_error = true },
    };
    const ran = try run.snapshotFlows(a);
    var out: std.ArrayListUnmanaged(u8) = .empty;
    if (saved.len == 0 and ran.len == 0)
        return text(a, "No workflow is saved yet. Ask for one in plain words, for example \"make a workflow that reviews my changes, and save it\".", false);
    if (saved.len != 0) {
        try out.appendSlice(a, "Saved workflows (run one with /workflows <name> [args]):");
        for (saved) |one| {
            try out.print(a, "\n- {s}", .{one.name});
            if (one.description.len != 0) try out.print(a, ": {s}", .{try agent_defs.firstLine(a, one.description)});
        }
    }
    if (ran.len != 0) {
        if (out.items.len != 0) try out.appendSlice(a, "\n\n");
        try out.appendSlice(a, "In this session:");
        const now = iog.unixMilli();
        for (ran) |flow| {
            const seen = try flows.record(a, flow, now);
            const took = try subagents.formatDuration(a, @intCast(seen.ms));
            try out.print(a, "\n- {s} {s} \u{b7} {s} \u{b7} {d} agent{s} \u{b7} {s}", .{ seen.id, seen.name, switch (seen.state) {
                .running => "working",
                .done => "done",
                .failed => "failed",
                .stopped => "stopped",
            }, seen.agents.len, if (seen.agents.len == 1) "" else "s", took });
            if (seen.state.live()) try out.print(a, " \u{b7} stop: /subagents-stop {s}", .{seen.id});
        }
    }
    return .{ .text = out.items };
}

fn promptWorkflow(ctx: Ctx, arg: []const u8) Error!Reply {
    const a = ctx.alloc;
    const shell = try shellWords(a, arg);
    const workflows = try discoverWorkflows(ctx);
    if (shell.len == 0) return .{ .text = try formatWorkflowList(a, workflows) };
    const name = shell[0];
    if (std.mem.eql(u8, name, "list")) return .{ .text = try formatWorkflowList(a, workflows) };
    const workflow = findWorkflow(workflows, name) orelse return .{ .text = try std.fmt.allocPrint(a, "Unknown prompt workflow: {s}", .{name}), .is_error = true };
    var bg = false;
    var fork = false;
    var fresh = false;
    var agent_override: ?[]const u8 = null;
    var args: std.ArrayListUnmanaged([]const u8) = .empty;
    defer args.deinit(a);
    var i: usize = 1;
    while (i < shell.len) : (i += 1) {
        const word = shell[i];
        // `parseRuntimeOptions` (`prompt-workflows.js:176-207`): `--fork` and
        // `--fresh` choose the context of every step, `--bg`/`--async` the
        // background, and `--subagent <name>`, `--subagent=<name>` or
        // `--subagent:<name>` the agent every step plays.
        if (std.mem.eql(u8, word, "--fork")) {
            fork = true;
            continue;
        }
        if (std.mem.eql(u8, word, "--fresh")) {
            fresh = true;
            continue;
        }
        if (std.mem.eql(u8, word, "--bg") or std.mem.eql(u8, word, "--async")) {
            bg = true;
            continue;
        }
        if (std.mem.eql(u8, word, "--subagent")) {
            // `agentOverride = words[++i]`: the word after the flag, when there
            // is one.
            if (i + 1 < shell.len) {
                i += 1;
                agent_override = shell[i];
            }
            continue;
        }
        if (std.mem.startsWith(u8, word, "--subagent=")) {
            agent_override = word["--subagent=".len..];
            continue;
        }
        if (std.mem.startsWith(u8, word, "--subagent:")) {
            agent_override = word["--subagent:".len..];
            continue;
        }
        try args.append(a, word);
    }
    const run = ctx.run orelse return text(a, no_action_text, true);
    var steps: std.ArrayListUnmanaged(Workflow) = .empty;
    defer steps.deinit(a);
    if (workflow.chain) |chain| {
        var it = std.mem.splitSequence(u8, chain, " -> ");
        while (it.next()) |part| {
            const step_name = trimmed(part);
            if (step_name.len == 0) continue;
            const step = findWorkflow(workflows, step_name) orelse return .{
                .text = try std.fmt.allocPrint(a, "Unknown prompt workflow in chain '{s}': {s}", .{ workflow.name, step_name }),
                .is_error = true,
            };
            try steps.append(a, step);
        }
    } else {
        try steps.append(a, workflow);
    }
    if (steps.items.len == 0) return .{ .text = try std.fmt.allocPrint(a, "Unknown prompt workflow: {s}", .{name}), .is_error = true };
    const plan = Plan{ .steps = steps.items, .words = args.items, .agent = agent_override, .fork = fork, .fresh = fresh };
    // A chain is one child per step, so only a one-step workflow has a job the
    // run can carry in the background.
    const background = bg and steps.items.len == 1;
    if (ctx.foreground) |slot| if (!background) {
        if (ctx.busy) return text(a, "Finish the active turn and queued messages before starting a workflow.", true);
        if (slot.job != null) return text(a, "A foreground child is already running.", true);
        const chain = try Chain.create(run.alloc, ctx, plan);
        errdefer chain.destroy();
        const launched = try chain.launchStep("");
        const reply = Reply{ .text = try a.dupe(u8, launched.reply.text), .is_error = launched.reply.is_error };
        if (reply.is_error) chain.destroy() else slot.chain = chain;
        return reply;
    };
    var previous: []const u8 = "";
    var previous_owned: ?[]u8 = null;
    defer if (previous_owned) |owned| a.free(owned);
    for (0..steps.items.len) |index| {
        var child_args = try plan.call(a, ctx, index, previous);
        child_args.background = background;
        const launched = try launchDetached(ctx, run, child_args);
        const over = launched.reply.is_error or background or index + 1 == steps.items.len;
        if (over) {
            if (launched.output) |output| a.free(output);
            return launched.reply;
        }
        // `previous = step${index}.output` (`prompt-workflows.js:214`): the
        // next step's `{previous}` is this child's own output, not the line
        // the command shows for it.
        if (previous_owned) |owned| a.free(owned);
        previous_owned = launched.output;
        previous = if (launched.output) |output| output else "";
    }
    unreachable;
}

// ---------------------------------------------------------------------------
// `/subagents-models` (`slash-commands.js:849-865`, `handleModels` in
// `src/agents/agent-management.js:1076-1170`)
// ---------------------------------------------------------------------------

fn modelsReport(ctx: Ctx, arg: []const u8) Error!Reply {
    const a = ctx.alloc;
    const requested = trimmed(arg);
    if (requested.len != 0 and words(requested).len != 1) return text(a, models_usage, true);
    const found = try discover(ctx);
    // `handleModels` builds an array of lines and joins them with "\n"
    // (`agent-management.js:1113-1170`), which is what these lines are.
    var lines: std.ArrayListUnmanaged([]const u8) = .empty;
    defer lines.deinit(a);
    if (requested.len != 0) {
        const matches = try matchingAgents(a, found.agents, requested);
        if (matches.len == 0) {
            // `agent-management.js:1108`
            var out: std.ArrayListUnmanaged(u8) = .empty;
            errdefer out.deinit(a);
            try out.print(a, "Agent '{s}' not found. Available: ", .{requested});
            if (found.agents.len == 0) {
                try out.appendSlice(a, "none");
            } else {
                for (found.agents, 0..) |agent, index| {
                    if (index != 0) try out.appendSlice(a, ", ");
                    try out.appendSlice(a, agent.name);
                }
            }
            try out.appendSlice(a, ".");
            return .{ .text = try out.toOwnedSlice(a), .is_error = true };
        }
        const agent = matches[0];
        // `agent-management.js:1125-1149`
        try lines.appendSlice(a, &.{ "Subagent model", "", try std.fmt.allocPrint(a, "Agent: {s}", .{requested}) });
        try lines.appendSlice(a, &.{ "Effective model:", try std.fmt.allocPrint(a, "  {s}", .{effectiveModel(agent, ctx)}) });
        try lines.append(a, try std.fmt.allocPrint(a, "Source: {s}", .{modelSource(agent, ctx)}));
        try lines.append(a, try std.fmt.allocPrint(a, "Thinking: {s}", .{effectiveThinking(agent)}));
        if (agent.hasModel() and !std.mem.eql(u8, agent.model.?, effectiveModel(agent, ctx))) {
            try lines.appendSlice(a, &.{ "Requested model setting:", try std.fmt.allocPrint(a, "  {s}", .{agent.model.?}) });
        }
        try lines.appendSlice(a, &.{ "Current session model:", try std.fmt.allocPrint(a, "  {s}", .{ctx.current_model orelse "(unavailable)"}) });
        return .{ .text = try joinLines(a, lines.items) };
    }
    try lines.appendSlice(a, &.{ "Subagent models", "", "Current session model:", try std.fmt.allocPrint(a, "  {s}", .{ctx.current_model orelse "(unavailable)"}), "" });
    for (found.agents) |agent| {
        try lines.appendSlice(a, &.{
            agent.name,
            "  model:",
            try std.fmt.allocPrint(a, "    {s}", .{effectiveModel(agent, ctx)}),
            try std.fmt.allocPrint(a, "  source: {s}", .{modelSource(agent, ctx)}),
            try std.fmt.allocPrint(a, "  thinking: {s}", .{effectiveThinking(agent)}),
            "",
        });
    }
    if (ctx.models.len > 0) {
        try lines.appendSlice(a, &.{
            "Available models in this session's registry (copy an exact provider/id when passing model):",
            "",
        });
        const shown = @min(ctx.models.len, 80);
        for (ctx.models[0..shown]) |model| try lines.append(a, try std.fmt.allocPrint(a, "  {s}", .{model}));
        if (ctx.models.len > shown) try lines.append(a, try std.fmt.allocPrint(a, "  ... and {d} more", .{ctx.models.len - shown}));
        try lines.appendSlice(a, &.{
            "",
            "Use an exact provider/id from this list when you pass model; bare ids resolve only when unique in the registry.",
        });
    }
    return .{ .text = try joinLines(a, lines.items) };
}

/// `lines.join("\n")`.
fn joinLines(a: Allocator, lines: []const []const u8) Error![]u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(a);
    for (lines, 0..) |line, index| {
        if (index != 0) try out.append(a, '\n');
        try out.appendSlice(a, line);
    }
    return try out.toOwnedSlice(a);
}

fn effectiveModel(agent: Agent, ctx: Ctx) []const u8 {
    if (agent.hasModel()) return agent.model.?;
    return ctx.current_model orelse "(unresolved)";
}

/// `formatModelSource` (`agent-management.js:1061-1074`).
fn modelSource(agent: Agent, ctx: Ctx) []const u8 {
    if (agent.hasModel()) {
        return switch (agent.source) {
            .project => "project agent config",
            .user => "user agent config",
            .package => "package agent config",
            .builtin => "builtin agent config",
        };
    }
    if (ctx.current_model != null) return "inherits current session model";
    return "inherit requested, but no current session model is available";
}

fn effectiveThinking(agent: Agent) []const u8 {
    if (agent.thinking_off) return "off";
    return agent.thinking orelse "default";
}

// ---------------------------------------------------------------------------
// The profiles (`src/profiles/profiles.js`)
// ---------------------------------------------------------------------------

/// `getSubagentProfilesRootDir` (`profiles.js:318-320`):
/// `<agent dir>/profiles/pi-subagents`, joined one component at a time so the
/// printed profile path keeps the platform's separator throughout.
pub fn profilesRoot(a: Allocator, ctx: Ctx) Error!?[]u8 {
    const dir = ctx.agent_dir orelse return null;
    return try pathJoin(a, &.{ dir, "profiles", "pi-subagents" });
}

/// `getProviderModelsPath` (`profiles.js:337-339`).
pub fn providerModelsPath(a: Allocator, ctx: Ctx, provider: []const u8) Error!?[]u8 {
    const root = (try profilesRoot(a, ctx)) orelse return null;
    const name = try std.fmt.allocPrint(a, "{s}.models.json", .{provider});
    return try pathJoin(a, &.{ root, "providers", name });
}

const Token = union(enum) { ok: []const u8, err: []u8 };

/// `normalizePathToken` (`profiles.js:21-29`).
fn normalizePathToken(a: Allocator, value: []const u8, label: []const u8) Error!Token {
    const t = trimmed(value);
    if (t.len == 0) return .{ .err = try std.fmt.allocPrint(a, "{s} is required.", .{label}) };
    var bad = !std.ascii.isAlphanumeric(t[0]);
    for (t, 0..) |c, index| {
        if (index == 0) continue;
        if (std.ascii.isAlphanumeric(c) or c == '.' or c == '_' or c == '-') continue;
        bad = true;
    }
    if (bad or std.mem.eql(u8, t, ".") or std.mem.eql(u8, t, "..") or
        std.mem.indexOfScalar(u8, t, '/') != null or std.mem.indexOfScalar(u8, t, '\\') != null)
    {
        return .{ .err = try std.fmt.allocPrint(a, "{s} must be a safe file name using only letters, numbers, dots, underscores, and hyphens.", .{label}) };
    }
    return .{ .ok = t };
}

/// `normalizeProfileName` (`profiles.js:30-34`): a trailing `.json` is not
/// part of the name.
fn normalizeProfileName(a: Allocator, value: []const u8) Error!Token {
    const t = trimmed(value);
    const stem = if (std.mem.endsWith(u8, t, ".json")) t[0 .. t.len - ".json".len] else t;
    return normalizePathToken(a, stem, "Profile name");
}

/// `listSubagentProfiles` (`profiles.js:340-345`): every `*.json` file of the
/// profiles directory, sorted.
pub fn listProfiles(a: Allocator, ctx: Ctx) Error![]const []const u8 {
    var out: std.ArrayListUnmanaged([]const u8) = .empty;
    errdefer out.deinit(a);
    const root = (try profilesRoot(a, ctx)) orelse return try out.toOwnedSlice(a);
    const entries = (try listDir(a, root)) orelse return try out.toOwnedSlice(a);
    for (entries) |entry| {
        if (!entry.is_file or !std.mem.endsWith(u8, entry.name, ".json")) continue;
        try out.append(a, try a.dupe(u8, entry.name[0 .. entry.name.len - ".json".len]));
    }
    std.mem.sort([]const u8, out.items, {}, stringLessThan);
    return try out.toOwnedSlice(a);
}

fn stringLessThan(_: void, left: []const u8, right: []const u8) bool {
    return std.mem.order(u8, left, right) == .lt;
}

/// One `agentOverrides` entry of a profile.
pub const Override = struct {
    agent: []const u8,
    model: ?[]const u8 = null,
    thinking: ?[]const u8 = null,
    machine: ?[]const u8 = null,
};

pub const ProfileFile = struct {
    path: []const u8,
    /// The parsed file, so a load copies every key the package copies
    /// (`profiles.js:354-379`).
    raw: std.json.Value,
    overrides: []Override,
    /// The profile's worker model, the one the package offers to switch the
    /// session to (`slash-commands.js:889-891`).
    worker_model: ?[]const u8 = null,
    disable_builtins: ?bool = null,
};

const ReadProfile = union(enum) { ok: ProfileFile, err: []u8 };

/// `readSubagentProfile` + `validateSubagentProfile` (`profiles.js:347-352`,
/// `:38-67`).
pub fn readProfile(a: Allocator, ctx: Ctx, name: []const u8) Error!ReadProfile {
    const normalized = switch (try normalizeProfileName(a, name)) {
        .ok => |value| value,
        .err => |message| return .{ .err = message },
    };
    const root = (try profilesRoot(a, ctx)) orelse return .{ .err = try std.fmt.allocPrint(a, "Profile not found: {s}", .{normalized}) };
    const file_name = try std.fmt.allocPrint(a, "{s}.json", .{normalized});
    const path = try pathJoin(a, &.{ root, file_name });
    const bytes = readFileAlloc(a, path, 8 * 1024 * 1024) orelse
        return .{ .err = try std.fmt.allocPrint(a, "Profile not found: {s}", .{normalized}) };
    const parsed = std.json.parseFromSlice(std.json.Value, a, bytes, .{ .allocate = .alloc_always }) catch
        return .{ .err = try std.fmt.allocPrint(a, "File '{s}' must contain a JSON object.", .{path}) };
    if (parsed.value != .object) return .{ .err = try std.fmt.allocPrint(a, "File '{s}' must contain a JSON object.", .{path}) };
    const subagents_value = parsed.value.object.get("subagents") orelse
        return .{ .err = try std.fmt.allocPrint(a, "Profile '{s}' must contain a 'subagents' object.", .{path}) };
    if (subagents_value != .object) return .{ .err = try std.fmt.allocPrint(a, "Profile '{s}' must contain a 'subagents' object.", .{path}) };
    const overrides_value = subagents_value.object.get("agentOverrides") orelse
        return .{ .err = try std.fmt.allocPrint(a, "Profile '{s}' must contain 'subagents.agentOverrides' as an object.", .{path}) };
    if (overrides_value != .object) return .{ .err = try std.fmt.allocPrint(a, "Profile '{s}' must contain 'subagents.agentOverrides' as an object.", .{path}) };
    var overrides: std.ArrayListUnmanaged(Override) = .empty;
    errdefer overrides.deinit(a);
    var it = overrides_value.object.iterator();
    while (it.next()) |entry| {
        const value = entry.value_ptr.*;
        if (value != .object) return .{ .err = try std.fmt.allocPrint(a, "Profile '{s}' has invalid override '{s}'; expected an object.", .{ path, entry.key_ptr.* }) };
        var override = Override{ .agent = try a.dupe(u8, entry.key_ptr.*) };
        if (value.object.get("model")) |model| {
            if (model != .string) return .{ .err = try std.fmt.allocPrint(a, "Profile '{s}' has invalid model for '{s}'; expected a string.", .{ path, entry.key_ptr.* }) };
            override.model = try a.dupe(u8, model.string);
        }
        if (value.object.get("thinking")) |thinking| {
            if (thinking == .bool) {
                if (!thinking.bool) override.thinking = "off";
            } else if (thinking == .string) {
                override.thinking = try a.dupe(u8, thinking.string);
            } else {
                return .{ .err = try std.fmt.allocPrint(a, "Profile '{s}' has invalid thinking for '{s}'; expected a string or false.", .{ path, entry.key_ptr.* }) };
            }
        }
        if (value.object.get("fallbackModels") != null) {
            return .{ .err = try std.fmt.allocPrint(a, "Profile '{s}' uses removed field fallbackModels for '{s}'; configure one model instead.", .{ path, entry.key_ptr.* }) };
        }
        if (value.object.get("machine")) |machine| {
            if (machine == .string) override.machine = try a.dupe(u8, machine.string);
        }
        try overrides.append(a, override);
    }
    var disable_builtins: ?bool = null;
    if (subagents_value.object.get("disableBuiltins")) |value| {
        if (value != .bool) return .{ .err = try std.fmt.allocPrint(a, "Profile '{s}' has invalid subagents.disableBuiltins; expected a boolean.", .{path}) };
        disable_builtins = value.bool;
    }
    var worker_model: ?[]const u8 = null;
    for (overrides.items) |override| {
        if (!std.mem.eql(u8, override.agent, "worker")) continue;
        if (override.model) |model| {
            if (trimmed(model).len != 0) worker_model = try a.dupe(u8, trimmed(model));
        }
    }
    return .{ .ok = .{
        .path = path,
        .raw = parsed.value,
        .overrides = try overrides.toOwnedSlice(a),
        .worker_model = worker_model,
        .disable_builtins = disable_builtins,
    } };
}

/// `/subagents-profiles` (`slash-commands.js:866-876`).
fn profilesReport(ctx: Ctx) Error!Reply {
    const a = ctx.alloc;
    const profiles = try listProfiles(a, ctx);
    if (profiles.len == 0) return text(a, "Subagent profiles\n\nNo subagent profiles found in ~/.pi/agent/profiles/pi-subagents/", false);
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(a);
    try out.appendSlice(a, "Subagent profiles\n\n");
    for (profiles, 0..) |profile, index| {
        if (index != 0) try out.append(a, '\n');
        try out.appendSlice(a, profile);
    }
    return .{ .text = try out.toOwnedSlice(a) };
}

/// `/subagents-load-profile` (`slash-commands.js:877-929`,
/// `applySubagentProfile` in `profiles.js:354-379`).
fn loadProfile(ctx: Ctx, arg: []const u8) Error!Reply {
    const a = ctx.alloc;
    const parsed = singleRequired(arg, "Usage: /subagents-load-profile <name>");
    const name = switch (parsed) {
        .usage => |usage| return text(a, usage, true),
        .ok => |value| value,
    };
    const profile = switch (try readProfile(a, ctx, name)) {
        .err => |message| return .{ .text = message, .is_error = true },
        .ok => |value| value,
    };
    const agent_dir = ctx.agent_dir orelse return text(a, "Profile not found: " ++ "", true);
    const settings_path = try pathJoin(a, &.{ agent_dir, "settings.json" });
    var settings: std.json.Value = .{ .object = .empty };
    if (readFileAlloc(a, settings_path, 8 * 1024 * 1024)) |bytes| {
        const parsed_settings = std.json.parseFromSlice(std.json.Value, a, bytes, .{ .allocate = .alloc_always }) catch
            return .{ .text = try std.fmt.allocPrint(a, "File '{s}' must contain a JSON object.", .{settings_path}), .is_error = true };
        if (parsed_settings.value != .object) return .{ .text = try std.fmt.allocPrint(a, "File '{s}' must contain a JSON object.", .{settings_path}), .is_error = true };
        settings = parsed_settings.value;
    }
    var object: std.json.ObjectMap = settings.object;
    // The profile owns the complete agent mapping, but unrelated subagent
    // settings survive a profile switch (`profiles.js:357-378`).
    var subagents_object: std.json.ObjectMap = .empty;
    if (object.get("subagents")) |existing| {
        if (existing == .object) subagents_object = existing.object;
    }
    const profile_subagents = profile.raw.object.get("subagents").?.object;
    var merged: std.json.ObjectMap = .empty;
    var entries = subagents_object.iterator();
    while (entries.next()) |entry| try merged.put(a, entry.key_ptr.*, entry.value_ptr.*);
    entries = profile_subagents.iterator();
    while (entries.next()) |entry| try merged.put(a, entry.key_ptr.*, entry.value_ptr.*);
    var new_overrides: std.json.ObjectMap = .empty;
    for (profile.overrides) |override| {
        var value = std.json.Value{ .object = .empty };
        if (override.model) |model| try value.object.put(a, "model", .{ .string = model });
        if (override.thinking) |thinking| try value.object.put(a, "thinking", .{ .string = thinking });
        if (override.machine) |machine| try value.object.put(a, "machine", .{ .string = machine });
        try new_overrides.put(a, override.agent, value);
    }
    // A machine pin the settings already carried survives when the profile
    // does not name one (`profiles.js:369-374`).
    if (subagents_object.get("agentOverrides")) |existing| {
        if (existing == .object) {
            var pins = existing.object.iterator();
            while (pins.next()) |entry| {
                if (entry.value_ptr.* != .object) continue;
                const machine = entry.value_ptr.object.get("machine") orelse continue;
                if (machine != .string) continue;
                const target = new_overrides.getPtr(entry.key_ptr.*) orelse continue;
                if (target.object.get("machine") == null) try target.object.put(a, "machine", machine);
            }
        }
    }
    try merged.put(a, "agentOverrides", .{ .object = new_overrides });
    try object.put(a, "subagents", .{ .object = merged });
    const out_bytes = try cost.jsonStringify(a, .{ .object = object }, 2);
    defer a.free(out_bytes);
    writeFile(settings_path, out_bytes) catch |err|
        return .{ .text = try std.fmt.allocPrint(a, "Could not write {s}: {s}", .{ settings_path, @errorName(err) }), .is_error = true };
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(a);
    // `slash-commands.js:896-900`
    try out.print(a, "Loaded subagent profile: {s}\nProfile: {s}\nUpdated: {s}", .{ name, profile.path, settings_path });
    // The package offers to switch the session to the profile's worker model
    // only where the surface has a confirmation dialog
    // (`slash-commands.js:901-921`); pz has none, so it prints the line the
    // package prints when it cannot ask (`:923-925`).
    if (profile.worker_model) |model| try out.print(a, "\nProfile worker model: {s}", .{model});
    return .{ .text = try out.toOwnedSlice(a) };
}

fn writeFile(path: []const u8, bytes: []const u8) !void {
    if (std.fs.path.dirname(path)) |dir| iog.makePath(std.Io.Dir.cwd(), dir) catch {};
    const file = try iog.createFileAbsolute(path, .{ .truncate = true });
    defer iog.close(file);
    try iog.fileWriteAll(file, bytes);
}

// ---------------------------------------------------------------------------
// `/subagents-refresh-provider-models` (`slash-commands.js:930-963`)
// ---------------------------------------------------------------------------

fn refreshProviderModels(ctx: Ctx, arg: []const u8) Error!Reply {
    const a = ctx.alloc;
    const input = trimmed(arg);
    // `/(?:^|\s)--force$/` and `/(?:^|\s)force$/` (`slash-commands.js:932`)
    var without = input;
    if (std.mem.eql(u8, without, "--force") or std.mem.eql(u8, without, "force")) {
        without = "";
    } else if (std.mem.endsWith(u8, without, " --force")) {
        without = trimmed(without[0 .. without.len - " --force".len]);
    } else if (std.mem.endsWith(u8, without, " force")) {
        without = trimmed(without[0 .. without.len - " force".len]);
    }
    const force = !std.mem.eql(u8, without, input);
    const parsed = singleRequired(without, "Usage: /subagents-refresh-provider-models <provider> [--force]");
    const provider = switch (parsed) {
        .usage => |usage| return text(a, usage, true),
        .ok => |value| value,
    };
    const normalized = switch (try normalizePathToken(a, provider, "Provider")) {
        .err => |message| return .{ .text = message, .is_error = true },
        .ok => |value| value,
    };
    const agent_dir = ctx.agent_dir orelse
        return .{ .text = try std.fmt.allocPrint(a, "No models found in the current registry for provider '{s}'.", .{normalized}), .is_error = true };
    const result = try prof.refresh(a, agent_dir, ctx.registry, ctx.env, ctx.probe, normalized, force, true);
    const done = switch (result) {
        .err => |message| return .{ .text = message, .is_error = true },
        .ok => |value| value,
    };
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(a);
    // `slash-commands.js:945-957`
    try out.print(a, "Provider model catalog\nProvider: {s}\nStatus: {s}\nFile: {s}\nModels: {d}\nRefreshed at: {s}", .{
        provider,
        if (done.catalog.reused) "fresh cache reused" else "refreshed",
        done.catalog.path,
        done.catalog.models().len,
        done.catalog.refreshedAt(),
    });
    if (done.heuristic_fallback_count > 0) {
        const n = done.heuristic_fallback_count;
        try out.print(a, "\nWarning: {d} model{s} classified with name heuristics fallback.", .{ n, if (n == 1) " was" else "s were" });
    }
    return .{ .text = try out.toOwnedSlice(a) };
}

// ---------------------------------------------------------------------------
// `/subagents-generate-profiles` (`slash-commands.js:964-1002`)
// ---------------------------------------------------------------------------

fn generateProfiles(ctx: Ctx, arg: []const u8) Error!Reply {
    const a = ctx.alloc;
    const parsed = singleRequired(arg, "Usage: /subagents-generate-profiles <provider>");
    const provider = switch (parsed) {
        .usage => |usage| return text(a, usage, true),
        .ok => |value| value,
    };
    const normalized = switch (try normalizePathToken(a, provider, "Provider")) {
        .err => |message| return .{ .text = message, .is_error = true },
        .ok => |value| value,
    };
    const agent_dir = ctx.agent_dir orelse
        return .{ .text = try std.fmt.allocPrint(a, "No models found in the current registry for provider '{s}'.", .{normalized}), .is_error = true };
    const result = try prof.generate(a, agent_dir, ctx.registry, ctx.env, ctx.probe, normalized);
    const done = switch (result) {
        .err => |message| return .{ .text = message, .is_error = true },
        .ok => |value| value,
    };
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(a);
    // `slash-commands.js:976-988`
    try out.print(a, "Generated subagent profiles\nProvider: {s}\nCatalog: {s}\nQuota: {s}\n  cheap={s}\n  medium={s}\n  strong={s}\nQuality: {s}\n  cheap={s}\n  medium={s}\n  strong={s}", .{
        provider,
        done.catalog_path,
        done.quota_path,
        done.quota.cheap,
        done.quota.medium,
        done.quota.strong,
        done.quality_path,
        done.quality.cheap,
        done.quality.medium,
        done.quality.strong,
    });
    if (done.selected_heuristic_fallback_count > 0) {
        const n = done.selected_heuristic_fallback_count;
        try out.print(a, "\nWarning: generated profiles depend on heuristic-only classification for {d} selected model{s}.", .{ n, if (n == 1) "" else "s" });
    } else if (done.heuristic_fallback_count > 0) {
        const n = done.heuristic_fallback_count;
        try out.print(a, "\nWarning: provider catalog still contains {d} heuristic-classified model{s}.", .{ n, if (n == 1) "" else "s" });
    }
    return .{ .text = try out.toOwnedSlice(a) };
}

// ---------------------------------------------------------------------------
// `/subagents-check-profile` (`slash-commands.js:1003-1046`)
// ---------------------------------------------------------------------------

fn checkProfile(ctx: Ctx, arg: []const u8) Error!Reply {
    const a = ctx.alloc;
    const parsed = singleRequired(arg, "Usage: /subagents-check-profile <name>");
    const name = switch (parsed) {
        .usage => |usage| return text(a, usage, true),
        .ok => |value| value,
    };
    const profile = switch (try readProfile(a, ctx, name)) {
        .err => |message| return .{ .text = message, .is_error = true },
        .ok => |value| value,
    };
    // The overrides that name a model, trimmed (`profiles.js:497-499`).
    var entries: std.ArrayListUnmanaged(prof.Entry) = .empty;
    for (profile.overrides) |override| {
        const model = trimmed(override.model orelse continue);
        if (model.len == 0) continue;
        try entries.append(a, .{ .agent = override.agent, .model = model });
    }
    const rows = try prof.check(a, ctx.env, ctx.probe, ctx.registry, entries.items);
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(a);
    // `slash-commands.js:1021-1027`
    try out.print(a, "Subagent profile check\nProfile: {s}\nFile: {s}\n", .{ name, profile.path });
    for (rows) |row| {
        try out.print(a, "\n{s} → {s} — registry {s}; probe {s}", .{ row.agent, row.model, if (row.in_registry) "ok" else "missing", row.probe.status });
        if (row.probe.message) |message| {
            if (message.len != 0) try out.print(a, " ({s})", .{prof.firstLine(message)});
        }
    }
    return .{ .text = try out.toOwnedSlice(a) };
}

// ---------------------------------------------------------------------------
// `/subagents-watchdog` (`register-main.js:379-385`, `:218-363`)
// ---------------------------------------------------------------------------

fn watchdogCommand(ctx: Ctx, arg: []const u8) Error!Reply {
    const a = ctx.alloc;
    const rt = (try watchdogRuntime(ctx)) orelse return text(a, wd.usage_text, true);
    const env = reviewEnvFor(ctx);
    const reply = try wd.handleCommand(a, rt, env, arg);
    // §6 R-07: the run's child watchdogs are counted per child, the way the
    // package folds each child's `subagent.watchdog.status` events into its
    // progress (`acceptChildWatchdogEvent`, `child-status.js:139-166`).
    const input = trimmed(arg);
    if (input.len == 0 or std.mem.eql(u8, input, "status")) {
        const children = try childWatchdogReport(a, ctx.run);
        if (children.len != 0) {
            return .{ .text = try std.fmt.allocPrint(a, "{s}\n\n{s}", .{ reply.text, children }), .is_error = reply.is_error };
        }
    }
    return .{ .text = reply.text, .is_error = reply.is_error };
}

/// The per-child counts of `/subagents-watchdog status` (§6 R-07): one line per
/// child that has a watchdog, with its own finding list
/// (`CHILD_WATCHDOG_WARNING_LIMIT`, `child-status.js:2`).
fn childWatchdogReport(a: Allocator, run: ?*subagents.Run) Error![]const u8 {
    const registry = run orelse return "";
    // One scratch arena for the findings the snapshot copies out of each
    // child's own runtime.
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const scratch = arena.allocator();
    var rows: std.ArrayListUnmanaged([]const u8) = .empty;
    var children: usize = 0;
    var total: usize = 0;
    for (try registry.snapshotJobs(scratch)) |job| {
        const child = childWatchdogOf(job) orelse continue;
        const status = child.child.status() catch continue;
        const snap = child.child.snapshot(scratch) catch continue;
        children += 1;
        total += snap.findings.len;
        try rows.append(scratch, try std.fmt.allocPrint(scratch, "- {s} ({s}): {s} · {d} finding{s}", .{
            job.id,
            job.agent_id,
            childStatusWord(status),
            snap.findings.len,
            if (snap.findings.len == 1) "" else "s",
        }));
    }
    if (children == 0) return "";
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(a);
    try out.print(a, "Child watchdogs: {d} ({d} finding{s})", .{ children, total, if (total == 1) "" else "s" });
    for (rows.items) |row| try out.print(a, "\n{s}", .{row});
    return out.toOwnedSlice(a);
}

/// The package's phase word for a child (`CHILD_WATCHDOG_PHASES`,
/// `child-status.js:4`): `idle`, `reviewing`, `stale`, `failed`. pz keeps a
/// child's warnings in one list, so a child with findings is `reviewing`.
fn childStatusWord(status: wd.ChildStatus) []const u8 {
    return switch (status) {
        .idle => "idle",
        .reviewing_or_warned => "reviewing",
        .stopped => "stopped",
    };
}

/// The model the session runs on (`provider/id`), as the watchdog reads it.
fn sessionModel(ctx: Ctx) ?wd_settings.SessionModel {
    const current = ctx.current_model orelse return null;
    const slash = std.mem.indexOfScalar(u8, current, '/') orelse return null;
    if (slash == 0 or slash + 1 >= current.len) return null;
    return .{ .provider = current[0..slash], .id = current[slash + 1 ..] };
}

fn reviewEnvFor(ctx: Ctx) wd.ReviewEnv {
    return .{
        .models = .{ .registry = ctx.registry, .current = sessionModel(ctx) },
        .thinking_level = ctx.thinking_level,
        .probe = ctx.probe,
        .env = ctx.env,
        .cancel = ctx.review_signal.cancel,
        .abort_slot = ctx.review_signal.abort_slot,
    };
}

fn watchdogReview(_: ?*anyopaque, rt: *wd.Runtime, req: wd.ReviewRequest) wd.ReviewResult {
    // A review a turn raised has no command around it: it reads the run's own
    // model, registry and probe settings.
    const env = reviewEnvFor(Ctx.fromGlobals(std.heap.page_allocator));
    return wd.childReview(env, rt, req);
}

fn watchdogEmit(text_value: []const u8) void {
    g_watchdog_text_mu.lockUncancelable(iog.get());
    defer g_watchdog_text_mu.unlock(iog.get());
    if (g_watchdog_sink) |sink| sink(text_value);
}

fn watchdogDisplay(w: wd_settings.Warning) void {
    const rendered = wd_settings.warningRenderText(std.heap.page_allocator, w) catch |err| {
        watchdogDeliveryError(err);
        return;
    };
    defer std.heap.page_allocator.free(rendered);
    watchdogEmit(rendered);
}

fn watchdogShowWarning(_: ?*anyopaque, w: wd_settings.Warning, how: wd.Delivery) void {
    watchdogDisplay(w);
    const content = wd_settings.warningContent(std.heap.page_allocator, w) catch |err| {
        watchdogDeliveryError(err);
        return;
    };
    defer std.heap.page_allocator.free(content);
    watchdogDeliver(content, how);
}

fn watchdogShowUserWarning(_: ?*anyopaque, w: wd_settings.Warning) void {
    watchdogDisplay(w);
}

fn watchdogShowClarification(_: ?*anyopaque, message: []const u8) void {
    watchdogEmit(message);
    watchdogDeliver(message, .{ .kind = .clarification, .deliver_as = .steer, .trigger_turn = true });
}

fn watchdogSignature(_: ?*anyopaque, a: Allocator, cwd: []const u8) ?wd.ChangeSignature {
    return wd.gitChangeSignature(a, cwd) catch null;
}

/// The watchdog of this process: created on first use, rebuilt when the agent
/// directory changes. Null for a run without a profile.
pub fn watchdogRuntime(ctx: Ctx) Error!?*wd.Runtime {
    const agent_dir = ctx.agent_dir orelse return null;
    if (g_watchdog) |existing| {
        if (std.mem.eql(u8, existing.agent_dir, agent_dir)) return existing;
        existing.deinit();
        g_watchdog = null;
    }
    g_watchdog = try wd.Runtime.init(std.heap.page_allocator, agent_dir, ctx.cwd, .{
        .review = watchdogReview,
        .display_warning = watchdogShowWarning,
        .display_user_warning = watchdogShowUserWarning,
        .display_clarification = watchdogShowClarification,
        .change_signature = watchdogSignature,
    });
    return g_watchdog;
}

// ---------------------------------------------------------------------------
// The tests
// ---------------------------------------------------------------------------

const rpc = @import("../core/agent.zig");

/// The policy hash the parent and the child agree on.
pub const test_policy_hash = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";

/// A spawner that starts pz's child-agent test harness, so a command that
/// launches a child runs without a provider and without a network.
pub const Harness = struct {
    mode: rpc.ChildMode = .echo,

    pub fn spawn(context: ?*const anyopaque, alloc: std.mem.Allocator, agent_id: []const u8, hash: []const u8, cwd: ?[]const u8) !rpc.ChildProc {
        const raw: *const anyopaque = context.?;
        const self: *@This() = @ptrCast(@alignCast(@constCast(raw)));
        const build_options = @import("build_options");
        return rpc.ChildProc.spawnHarnessIn(alloc, build_options.agent_child_harness_path, self.mode, agent_id, hash, cwd);
    }

    pub fn spawner(self: *@This()) subagents.Spawner {
        return .{ .context = self, .spawn_fn = spawn };
    }
};

/// A temp profile: `<root>/agent` is the profile's agent directory, the way
/// Pi's `~/.pi/agent` is, and `<root>/project` is the run's cwd. The two are
/// joined with `std.fs.path.join`, so a test on Windows holds a native path
/// and the expectations below can be built the same way the product builds
/// them.
pub const Fixture = struct {
    tmp: std.testing.TmpDir,
    arena: std.heap.ArenaAllocator,
    root: []const u8,
    agent_dir: []const u8,
    cwd: []const u8,

    pub fn init() !Fixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        errdefer arena.deinit();
        const a = arena.allocator();
        const root = try iog.realpathAlloc(a, tmp.dir, ".");
        try iog.makePath(tmp.dir, "agent");
        try iog.makePath(tmp.dir, "project");
        return .{
            .tmp = tmp,
            .arena = arena,
            .root = root,
            .agent_dir = try std.fs.path.join(a, &.{ root, "agent" }),
            .cwd = try std.fs.path.join(a, &.{ root, "project" }),
        };
    }

    pub fn deinit(self: *Fixture) void {
        self.arena.deinit();
        self.tmp.cleanup();
    }

    pub fn alloc(self: *Fixture) Allocator {
        return self.arena.allocator();
    }

    pub fn ctx(self: *Fixture) Ctx {
        return .{ .alloc = self.arena.allocator(), .cwd = self.cwd, .agent_dir = self.agent_dir };
    }

    /// Writes a file inside the temp directory. `relative` is a path under the
    /// temp directory's own handle, not one a command prints, so it is spelled
    /// the same on both systems; every path a command reports is joined in the
    /// tests, below.
    pub fn write(self: *Fixture, relative: []const u8, bytes: []const u8) !void {
        if (std.fs.path.dirname(relative)) |dir| try iog.makePath(self.tmp.dir, dir);
        try iog.writeFile(self.tmp.dir, relative, bytes);
    }

    pub fn read(self: *Fixture, relative: []const u8) ![]u8 {
        // Opened the way `write` opens it, relative to the temp directory, so
        // no path is concatenated here either.
        const file = try self.tmp.dir.openFile(iog.get(), relative, .{ .mode = .read_only });
        defer file.close(iog.get());
        return iog.readFileAllocHandle(self.alloc(), file, 1 << 20);
    }

    /// The one agent definition the commands should find.
    pub fn workerAgent(self: *Fixture) !void {
        try self.write("agent/agents/worker.md",
            \\---
            \\name: worker
            \\description: Writes the change
            \\model: acme/m2
            \\tools: read, edit
            \\inheritSkills: true
            \\---
            \\You are the worker.
        );
    }

    /// The proposal child of `/subagents-refine` is this agent.
    pub fn reviewerAgent(self: *Fixture) !void {
        try self.write("agent/agents/reviewer.md",
            \\---
            \\description: Proposes refinements
            \\---
            \\You are the reviewer.
        );
    }

    pub fn scoutAgent(self: *Fixture) !void {
        try self.write("agent/agents/scout.md",
            \\---
            \\description: Reads the tree
            \\---
            \\You are the scout.
        );
    }
};

fn expectReplyError(reply: Reply, want: []const u8) !void {
    try std.testing.expect(reply.is_error);
    try std.testing.expectEqualStrings(want, reply.text);
}

pub fn expectReply(reply: Reply, want: []const u8) !void {
    try std.testing.expectEqualStrings(want, reply.text);
}

test "P20B the package's nineteen commands and pz's /workflows are the ones the dispatcher knows" {
    try std.testing.expectEqual(@as(usize, 20), names.len);
    for (names) |name| {
        const kind = commandNamed(name) orelse return error.TestUnexpectedResult;
        try std.testing.expectEqualStrings(name, commandName(kind));
        try std.testing.expect(description(kind).len != 0);
        try std.testing.expect(!std.mem.startsWith(u8, description(kind), " "));
    }
    // The descriptions are the package's, verbatim (`slash-commands.js:593`,
    // `:739`, `:867`; `register-main.js:381`).
    try std.testing.expectEqualStrings("Administer subagents: inspect metadata and update models, thinking, or prompts", description(.subagents));
    try std.testing.expectEqualStrings("Stop a current-session async subagent run, or one child of it with /subagents-stop <run-id> <child-id>", description(.subagents_stop));
    try std.testing.expectEqualStrings("List saved subagent profiles", description(.subagents_profiles));
    try std.testing.expectEqualStrings("Show or toggle the default-off subagent watchdog", description(.subagents_watchdog));
    // Pi has no argumentHint for an extension command, so the hint is the
    // package's own usage syntax.
    try std.testing.expectEqualStrings("<run-id> [--child <child-id>] <message>", argumentHint(.subagents_steer));
    try std.testing.expectEqualStrings("", argumentHint(.subagents_profiles));
    try std.testing.expect(commandNamed("no-such-command") == null);
}

test "P20B the commands exist only for a run that loads the package" {
    try std.testing.expectEqual(Availability.native, availabilityFor(true, true));
    try std.testing.expectEqual(Availability.absent, availabilityFor(true, false));
    try std.testing.expectEqual(Availability.absent, availabilityFor(false, true));
    const before = availability();
    defer setAvailability(before);
    setAvailability(.absent);
    try std.testing.expect(!published());
    setAvailability(.native);
    try std.testing.expect(published());
}

test "P20B /subagents lists the agents of the profile's agent directory" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.workerAgent();
    try fixture.scoutAgent();
    const reply = try execute(fixture.ctx(), .subagents, "");
    // The package's no-UI branch (`subagents-admin.js:394-397`).
    try expectReply(reply, "Available subagents:\n- scout (user)\n- worker (user)");
    try std.testing.expect(!reply.is_error);
}

test "P20B /subagents answers the package's not-found text" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.workerAgent();
    const reply = try execute(fixture.ctx(), .subagents, "ghost");
    // `subagents-admin.js:393-395`
    try expectReply(reply, "Subagent 'ghost' not found.\n\nAvailable subagents:\n- worker (user)");
    // With no definition at all the package prints the same frame with
    // `- (none)`.
    var empty = try Fixture.init();
    defer empty.deinit();
    const none = try execute(empty.ctx(), .subagents, "");
    try expectReply(none, "Available subagents:\n- (none)");
}

test "P20B /subagents shows the package's metadata record" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.workerAgent();
    const reply = try execute(fixture.ctx(), .subagents, "worker");
    // `metadataFor` (`subagents-admin.js:172-196`), with pz's file path, built
    // out of its components the way the product builds it.
    const path = try std.fs.path.join(fixture.alloc(), &.{ fixture.root, "agent", "agents", "worker.md" });
    const want = try std.fmt.allocPrint(fixture.alloc(),
        \\Agent: worker (user)
        \\Path: {s}
        \\Description: Writes the change
        \\Model: acme/m2
        \\Tools: read, edit
        \\System prompt mode: replace
        \\Inherit project context: false
        \\Inherit global context: false
        \\Inherit skills: true
        \\
        \\System Prompt:
        \\You are the worker.
    , .{path});
    try expectReply(reply, want);
}

test "P20B /run refuses an unknown agent with the package's discovery evidence" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.workerAgent();
    const reply = try execute(fixture.ctx(), .run, "ghost do the thing");
    // `formatUnknownAgentError` (`agents.js:75-95`).
    try std.testing.expect(reply.is_error);
    try std.testing.expect(std.mem.startsWith(u8, reply.text, "Unknown agent: ghost\nEffective cwd: "));
    try std.testing.expect(std.mem.indexOf(u8, reply.text, "\nConsulted agent-definition directories:") != null);
    try std.testing.expect(std.mem.indexOf(u8, reply.text, "\n- user: ") != null);
    try std.testing.expect(std.mem.indexOf(u8, reply.text, "\nDiscovered agents:\n- worker (user)") != null);
    // An empty line is the package's own usage error (`slash-commands.js:605`).
    const usage = try execute(fixture.ctx(), .run, "   ");
    try expectReply(usage, "Usage: /run <agent>[timeoutMs=ms] [task] [--bg] [--fork]");
    try std.testing.expect(usage.is_error);
}

test "P20B /run launches one child and answers with its text" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.workerAgent();
    var harness = Harness{ .mode = .echo };
    var run = subagents.Run.init(fixture.alloc(), harness.spawner(), test_policy_hash);
    defer run.deinit();
    var ctx = fixture.ctx();
    ctx.run = &run;
    const reply = try execute(ctx, .run, "worker write the file");
    // The child's answer, through pz's run model.
    try expectReply(reply, "echo:write the file");
    try std.testing.expect(!reply.is_error);
    try std.testing.expectEqual(@as(usize, 1), run.jobList().len);
    try std.testing.expectEqualStrings("worker", run.jobList()[0].agent_id);
}

test "P20B /run hands the child the definition it found, not a bare name" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.workerAgent();
    var harness = Harness{ .mode = .echo_def };
    var run = subagents.Run.init(fixture.alloc(), harness.spawner(), test_policy_hash);
    defer run.deinit();
    var ctx = fixture.ctx();
    ctx.run = &run;
    const reply = try execute(ctx, .run, "worker write the file");
    // The body without frontmatter, the definition's model, the package's
    // default prompt mode.
    try expectReply(reply, "def|worker|acme/m2||replace|You are the worker.");
}

test "P20B /run --bg answers with the package's async-started text" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.workerAgent();
    var harness = Harness{ .mode = .echo };
    var run = subagents.Run.init(fixture.alloc(), harness.spawner(), test_policy_hash);
    defer run.deinit();
    var ctx = fixture.ctx();
    ctx.run = &run;
    ctx.has_ui = true; // This alone does not select interactive slash execution.
    const reply = try execute(ctx, .run, "worker write the file --bg");
    try std.testing.expect(std.mem.indexOf(u8, reply.text, "The async run is detached.") != null);
    // `asyncStartedText` (part A) is the package's `formatAsyncStartedMessage`.
    try std.testing.expect(std.mem.startsWith(u8, reply.text, "Async: worker [subagent-1]\n"));
    const waited = try run.wait("subagent-1", 20_000);
    try std.testing.expectEqual(subagents.JobState.done, waited.state);
}

test "P20B /subagents-stop stops a running job and answers its own targets when idle" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.workerAgent();
    // A child that never answers keeps the job running.
    var harness = Harness{ .mode = .silent };
    var run = subagents.Run.init(fixture.alloc(), harness.spawner(), test_policy_hash);
    defer run.deinit();
    var ctx = fixture.ctx();
    ctx.run = &run;
    const started = try execute(ctx, .run, "worker wait --bg");
    try std.testing.expect(std.mem.startsWith(u8, started.text, "Async: worker [subagent-1]"));
    // No id: the package's `stopFallbackText` (`slash-commands.js:174-187`).
    const fallback = try execute(ctx, .subagents_stop, "");
    try std.testing.expect(std.mem.startsWith(u8, fallback.text, "Subagent stop targets:\n\n- subagent-1 · worker · running"));
    try std.testing.expect(std.mem.indexOf(u8, fallback.text, "\n  slash: /subagents-stop subagent-1") != null);
    try std.testing.expect(std.mem.indexOf(u8, fallback.text, "action:") == null);
    // Too many arguments is the package's usage line (`slash-commands.js:743`).
    const usage = try execute(ctx, .subagents_stop, "a b c");
    try expectReply(usage, "Usage: /subagents-stop [run-id] [child-id]");
    // An id pz does not hold is the package's own answer for a missing run
    // (`slash-commands.js:813`).
    const missing = try execute(ctx, .subagents_stop, "subagent-9");
    try expectReply(missing, "No current-session async run found for 'subagent-9'.");
    // The stop itself reaches the run.
    const stopped = try execute(ctx, .subagents_stop, "subagent-1");
    try expectReply(stopped, "Stopped subagent run 'subagent-1'.");
    const waited = try run.wait("subagent-1", 20_000);
    try std.testing.expectEqual(subagents.JobState.canceled, waited.state);
    // With nothing running the package's message is the answer.
    const idle = try execute(ctx, .subagents_stop, "");
    try expectReply(idle, "No active current-session async runs or scheduled subagent runs to stop.");
}

test "WORKFLOW /workflows lists and /subagents-stop ends a workflow with its agent" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    var harness = Harness{ .mode = .silent };
    var run = subagents.Run.init(fixture.alloc(), harness.spawner(), test_policy_hash);
    defer run.deinit();
    var ctx = fixture.ctx();
    ctx.run = &run;
    run.agent_dirs = .{ .cwd = ctx.cwd, .agent_dir = ctx.agent_dir };
    try expectReply(try execute(ctx, .workflows, ""), "No workflow is saved yet. Ask for one in plain words, for example \"make a workflow that reviews my changes, and save it\".");
    try expectReply(try execute(ctx, .workflows, "nope"), "workflow: No saved workflow is named \"nope\". None is saved yet: pass `script`, and `save: true` to keep it.");
    const args = try std.json.parseFromSliceLeaky(std.json.Value, fixture.alloc(), "{\"script\":\"export const meta = { name: 'long' }\\nreturn agent('wait', { label: 'look' })\"}", .{});
    const flow = (try flows.launch(fixture.alloc(), &run, args, .{ .background = true })).flow;
    const deadline = iog.unixMilli() + 20_000;
    // The workflow counts its agent a moment after the run has it.
    while (iog.unixMilli() < deadline) : (try iog.sleepNs(5 * std.time.ns_per_ms)) {
        flow.hold();
        defer flow.release();
        if (flow.members.items.len != 0) break;
    }
    const targets = try execute(ctx, .subagents_stop, "");
    try expectReply(targets, "Subagent stop targets:\n\n- workflow-1 · long · running\n  slash: /subagents-stop workflow-1");
    const seen = try execute(ctx, .workflows, "");
    errdefer std.debug.print("got: {s}\n", .{seen.text});
    try std.testing.expect(std.mem.startsWith(u8, seen.text, "In this session:\n- workflow-1 long \u{b7} working \u{b7} 1 agent \u{b7} "));
    try std.testing.expect(std.mem.endsWith(u8, seen.text, " \u{b7} stop: /subagents-stop workflow-1"));
    try expectReply(try execute(ctx, .subagents_stop, "workflow-1"), "Stopping the workflow and its agents.");
    try std.testing.expect(try flows.wait(flow, deadline, null));
    try std.testing.expectEqual(flows.FlowState.stopped, flow.getState());
    try std.testing.expect(run.jobList()[0].getState().terminal());
    try expectReply(try execute(ctx, .subagents_stop, "workflow-1"), "That workflow has already ended.");
}

test "P20B /subagents-steer hands the message to the child" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.workerAgent();
    var harness = Harness{ .mode = .silent };
    var run = subagents.Run.init(fixture.alloc(), harness.spawner(), test_policy_hash);
    defer run.deinit();
    var ctx = fixture.ctx();
    ctx.run = &run;
    _ = try execute(ctx, .run, "worker wait --bg");
    const job = run.findJob("subagent-1") orelse return error.TestUnexpectedResult;
    // The usage lines are the package's (`slash-commands.js:781`).
    const no_message = try execute(ctx, .subagents_steer, "subagent-1");
    try expectReply(no_message, "Usage: /subagents-steer <run-id> [--child <child-id>] <message>");
    const no_id = try execute(ctx, .subagents_steer, "--child x hello");
    try expectReply(no_id, "Usage: /subagents-steer <run-id> [--child <child-id>] <message>");
    // A `--child` selector and free-form text after it.
    const steered = try execute(ctx, .subagents_steer, "subagent-1 --child c1 hello there");
    try expectReply(steered, "Steered subagent run 'subagent-1'.");
    const deadline = iog.unixMilli() + 20_000;
    var seen = false;
    while (iog.unixMilli() < deadline) {
        const output = try job.outputCopy(fixture.alloc());
        if (std.mem.indexOf(u8, output, "steer:hello there") != null) {
            seen = true;
            break;
        }
        iog.sleepNs(5 * std.time.ns_per_ms) catch {};
    }
    try std.testing.expect(seen);
    try run.stop("subagent-1");
}

test "P20B /subagents-models prints the package's mapping report" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.workerAgent();
    try fixture.scoutAgent();
    var ctx = fixture.ctx();
    ctx.current_model = "acme/m1";
    ctx.models = &.{ "acme/m1", "acme/m2" };
    const reply = try execute(ctx, .subagents_models, "");
    // `handleModels` (`agent-management.js:1113-1170`).
    const want = try std.fmt.allocPrint(fixture.alloc(),
        \\Subagent models
        \\
        \\Current session model:
        \\  acme/m1
        \\
        \\scout
        \\  model:
        \\    acme/m1
        \\  source: inherits current session model
        \\  thinking: default
        \\
        \\worker
        \\  model:
        \\    acme/m2
        \\  source: user agent config
        \\  thinking: default
        \\
        \\Available models in this session's registry (copy an exact provider/id when passing model):
        \\
        \\  acme/m1
        \\  acme/m2
        \\
        \\Use an exact provider/id from this list when you pass model; bare ids resolve only when unique in the registry.
    , .{});
    try expectReply(reply, want);
    // One agent (`agent-management.js:1125-1149`).
    const one = try execute(ctx, .subagents_models, "worker");
    try expectReply(one, "Subagent model\n\nAgent: worker\nEffective model:\n  acme/m2\nSource: user agent config\nThinking: default\nCurrent session model:\n  acme/m1");
    // A name no definition declares (`agent-management.js:1108`).
    const none = try execute(ctx, .subagents_models, "ghost");
    try expectReply(none, "Agent 'ghost' not found. Available: scout, worker.");
    try std.testing.expect(none.is_error);
    // Two words is the package's usage error (`slash-commands.js:860`).
    const usage = try execute(ctx, .subagents_models, "a b");
    try expectReply(usage, "Usage: /subagents-models [agent-name]");
}

test "P20B /subagents-profiles lists the profile files and the package's empty text" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const empty = try execute(fixture.ctx(), .subagents_profiles, "");
    // `slash-commands.js:869-872`
    try expectReply(empty, "Subagent profiles\n\nNo subagent profiles found in ~/.pi/agent/profiles/pi-subagents/");
    try fixture.write("agent/profiles/pi-subagents/b.json", "{\"subagents\":{\"agentOverrides\":{}}}");
    try fixture.write("agent/profiles/pi-subagents/a.json", "{\"subagents\":{\"agentOverrides\":{}}}");
    try fixture.write("agent/profiles/pi-subagents/notes.txt", "not a profile");
    const listed = try execute(fixture.ctx(), .subagents_profiles, "");
    try expectReply(listed, "Subagent profiles\n\na\nb");
}

test "P20B /subagents-load-profile writes the settings the package writes" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.write("agent/profiles/pi-subagents/fast.json",
        \\{"subagents":{"agentOverrides":{"worker":{"model":"acme/m3","thinking":"low"},"scout":{"model":"acme/m1"}}}}
    );
    try fixture.write("agent/settings.json", "{\"theme\":\"dark\"}");
    const reply = try execute(fixture.ctx(), .subagents_load_profile, "fast");
    // Both paths are the ones the settings and the profile live at, joined the
    // way `profiles.js:318-320` and `slash-commands.js:896-900` join them.
    const profile_path = try std.fs.path.join(fixture.alloc(), &.{ fixture.root, "agent", "profiles", "pi-subagents", "fast.json" });
    const settings_path = try std.fs.path.join(fixture.alloc(), &.{ fixture.root, "agent", "settings.json" });
    const want = try std.fmt.allocPrint(fixture.alloc(),
        \\Loaded subagent profile: fast
        \\Profile: {s}
        \\Updated: {s}
        \\Profile worker model: acme/m3
    , .{ profile_path, settings_path });
    try expectReply(reply, want);
    // `applySubagentProfile` (`profiles.js:354-379`) keeps every other
    // setting and writes `JSON.stringify(value, null, 2)`.
    const written = try fixture.read("agent/settings.json");
    const expected =
        \\{
        \\  "theme": "dark",
        \\  "subagents": {
        \\    "agentOverrides": {
        \\      "worker": {
        \\        "model": "acme/m3",
        \\        "thinking": "low"
        \\      },
        \\      "scout": {
        \\        "model": "acme/m1"
        \\      }
        \\    }
        \\  }
        \\}
        \\
    ;
    try std.testing.expectEqualStrings(expected, written);
    // A missing profile is the package's own error (`profiles.js:349-350`).
    const missing = try execute(fixture.ctx(), .subagents_load_profile, "ghost");
    try expectReply(missing, "Profile not found: ghost");
    try std.testing.expect(missing.is_error);
    // Zero or two words is the package's usage error (`slash-commands.js:887`).
    const usage = try execute(fixture.ctx(), .subagents_load_profile, "a b");
    try expectReply(usage, "Usage: /subagents-load-profile <name>");
}

test "P20B /subagents-load-profile keeps an unrelated subagent setting and a machine pin" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.write("agent/profiles/pi-subagents/fast.json", "{\"subagents\":{\"agentOverrides\":{\"worker\":{\"model\":\"acme/m3\"}}}}");
    try fixture.write("agent/settings.json",
        \\{"subagents":{"disableBuiltins":true,"agentOverrides":{"worker":{"machine":"m-1"}}}}
    );
    _ = try execute(fixture.ctx(), .subagents_load_profile, "fast");
    const written = try fixture.read("agent/settings.json");
    // `profiles.js:357-378`: `disableBuiltins` survives, and so does the
    // machine pin of an agent the profile also names.
    try std.testing.expect(std.mem.indexOf(u8, written, "\"disableBuiltins\": true") != null);
    try std.testing.expect(std.mem.indexOf(u8, written, "\"machine\": \"m-1\"") != null);
}

test "P20B /subagents-guide shows the package's shipped markdown" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const unknown = try execute(fixture.ctx(), .subagents_guide, "nope");
    // `subagent-guide.js:29-31`
    try expectReply(unknown, "Unknown subagents guide topic 'nope'. Valid topics: overview, workflows, agents, missions, observability, tool-reference, configuration, models, watchdog, extension-api, council. No files were changed.");
    // `overview` is the package's `README.md`, byte for byte (`readSubagentGuide`,
    // `subagent-guide.js:33-35`), and no argument is the same topic
    // (`slash-commands.js:678-683`).
    const overview = try execute(fixture.ctx(), .subagents_guide, "");
    try std.testing.expect(!overview.is_error);
    try std.testing.expect(std.mem.startsWith(u8, overview.text, "<p>\n  <img src=\"https://raw.githubusercontent.com/nicobailon/pi-subagents/main/banner.png\""));
    try std.testing.expectEqual(@as(usize, 8731), overview.text.len);
    // A docs topic is `docs/<topic>.md`.
    const workflows = try execute(fixture.ctx(), .subagents_guide, "workflows");
    try std.testing.expect(std.mem.startsWith(u8, workflows.text, "# Workflows and orchestration\n\nHow to compose subagents:"));
    try std.testing.expectEqual(@as(usize, 42793), workflows.text.len);
    const agents = try execute(fixture.ctx(), .subagents_guide, "agents");
    try std.testing.expect(std.mem.startsWith(u8, agents.text, "# Agents\n\nAn agent is a markdown file:"));
    // `council` is the package's three `COUNCIL_FILES`, each behind the
    // package's own `<!-- <path> -->` marker and joined with a blank line
    // (`subagent-guide.js:18-22`, `:36-38`). The paths there are literal
    // strings, so the markers keep `/` on every platform.
    const council = try execute(fixture.ctx(), .subagents_guide, "council");
    try std.testing.expect(std.mem.startsWith(u8, council.text, "<!-- skills/council-mode/SKILL.md -->\n\n---\nname: council-mode\n"));
    const pass_marker = "<!-- skills/council-mode/references/pass-contracts.md -->\n\n";
    const controls_marker = "<!-- skills/pi-subagents/references/execution-controls.md -->\n\n";
    const pass_at = std.mem.indexOf(u8, council.text, pass_marker) orelse return error.TestUnexpectedResult;
    const controls_at = std.mem.indexOf(u8, council.text, controls_marker) orelse return error.TestUnexpectedResult;
    try std.testing.expect(pass_at < controls_at);
    // The three bodies plus the markers and the two blank-line joins: the
    // whole topic is the package's bytes, with nothing added but the markers.
    const want_len = 4311 + 4565 + 51536 + "<!-- ".len * 3 + " -->\n\n".len * 3 + "skills/council-mode/SKILL.md".len +
        "skills/council-mode/references/pass-contracts.md".len + "skills/pi-subagents/references/execution-controls.md".len + "\n\n".len * 2;
    try std.testing.expectEqual(want_len, council.text.len);
    // Every topic the package lists answers its own markdown, and none of them
    // answers the old read failure.
    for (guide_topics) |topic| {
        const reply = try execute(fixture.ctx(), .subagents_guide, topic);
        try std.testing.expect(!reply.is_error);
        try std.testing.expect(reply.text.len > 100);
        try std.testing.expect(std.mem.indexOf(u8, reply.text, "Failed to read packaged subagents guide") == null);
        try std.testing.expect(std.mem.indexOf(u8, reply.text, "Unknown subagents guide topic") == null);
    }
    const usage = try execute(fixture.ctx(), .subagents_guide, "two words");
    try expectReply(usage, "Usage: /subagents-guide [topic]");
}

test "P20B /subagents-detach and /subagents-inspect-rpc answer the package's texts" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const detach = try execute(fixture.ctx(), .subagents_detach, "");
    // `slash-commands.js:722`
    try expectReply(detach, "No active foreground single-subagent run to detach.");
    const named = try execute(fixture.ctx(), .subagents_detach, "subagent-3");
    try expectReply(named, "No active foreground run found for 'subagent-3'.");
    var ctx = fixture.ctx();
    ctx.has_ui = true;
    const rpc_reply = try execute(ctx, .subagents_inspect_rpc, "");
    // `slash-commands.js:660-663`
    try expectReply(rpc_reply, "Inspection replies are available over RPC. Use /subagents-fleet to see the current session.");
    ctx.has_ui = false;
    const headless = try execute(ctx, .subagents_inspect_rpc, "");
    try expectReply(headless, "");
}

test "P20B /subagents-doctor renders the package's sections" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.workerAgent();
    var harness = Harness{ .mode = .echo };
    var run = subagents.Run.init(fixture.alloc(), harness.spawner(), test_policy_hash);
    defer run.deinit();
    var ctx = fixture.ctx();
    ctx.run = &run;
    const reply = try execute(ctx, .subagents_doctor, "");
    // `buildDoctorReport` (`doctor.js:246-292`): the same sections, in order.
    const want_head = try std.fmt.allocPrint(fixture.alloc(), "Subagents doctor report\n\nRuntime\n- cwd: {s}\n- async support: available", .{fixture.cwd});
    try std.testing.expect(std.mem.startsWith(u8, reply.text, want_head));
    for ([_][]const u8{
        "\n\nDiscovery\n- agents: total 1 (builtin 0, package 0, user 1, project 0)",
        "\n\nSpawn budget\n",
        "\n\nRun fan-out budget\n",
        "\n\nActive async capacity\n- usage: 0/unlimited used",
        "\n\nWorkflow script\n",
        "\n\nPermission system\n",
        "\n\nIntercom bridge\n",
    }) |section| {
        try std.testing.expect(std.mem.indexOf(u8, reply.text, section) != null);
    }
}

test "P20B /subagents-fleet lists the run's jobs and its idle text" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.workerAgent();
    var harness = Harness{ .mode = .echo };
    var run = subagents.Run.init(fixture.alloc(), harness.spawner(), test_policy_hash);
    defer run.deinit();
    var ctx = fixture.ctx();
    ctx.run = &run;
    const idle = try execute(ctx, .subagents_fleet, "");
    try expectReply(idle, "Subagent fleet\n\nNo subagent runs in this session.");
    _ = try execute(ctx, .run, "worker look");
    const done = try execute(ctx, .subagents_fleet, "");
    try std.testing.expect(std.mem.startsWith(u8, done.text, "Subagent fleet\n\nsubagent-1 · worker · complete"));
    try std.testing.expect(std.mem.indexOf(u8, done.text, "stop:") == null);
}

test "P20B /prompt-workflow lists the prompt workflows and refuses an unknown name" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const empty = try execute(fixture.ctx(), .prompt_workflow, "");
    // `formatWorkflowList` (`prompt-workflows.js:220-222`)
    try expectReply(empty, "No prompt workflows found in package, user, or project prompts.");
    try fixture.write("project/.pi/prompts/plan-fix.md",
        \\---
        \\description: Plan a fix
        \\subagent: worker
        \\---
        \\Fix $ARGUMENTS now.
    );
    // A reserved name is never a workflow (`prompt-workflows.js:96-97`).
    try fixture.write("project/.pi/prompts/run.md",
        \\---
        \\description: Shadow the run command
        \\---
        \\Never a workflow.
    );
    const listed = try execute(fixture.ctx(), .prompt_workflow, "list");
    // The workflow's file path is joined out of its directories, as
    // `prompt-workflows.js:117-126` joins them.
    const plan_path = try std.fs.path.join(fixture.alloc(), &.{ fixture.root, "project", ".pi", "prompts", "plan-fix.md" });
    const want = try std.fmt.allocPrint(fixture.alloc(),
        \\Prompt workflows:
        \\- plan-fix: Plan a fix ({s})
    , .{plan_path});
    try expectReply(listed, want);
    const unknown = try execute(fixture.ctx(), .prompt_workflow, "ghost");
    try expectReply(unknown, "Unknown prompt workflow: ghost");
    try std.testing.expect(unknown.is_error);
}

test "P20B /prompt-workflow runs a workflow through the run model" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.write("project/.pi/prompts/plan-fix.md",
        \\---
        \\description: Plan a fix
        \\subagent: worker
        \\---
        \\Fix $ARGUMENTS now.
    );
    var harness = Harness{ .mode = .echo };
    var run = subagents.Run.init(fixture.alloc(), harness.spawner(), test_policy_hash);
    defer run.deinit();
    var ctx = fixture.ctx();
    ctx.run = &run;
    const reply = try execute(ctx, .prompt_workflow, "plan-fix the tests");
    // `substituteArgs` (`prompt-workflows.js:166-174`) and one child.
    try expectReply(reply, "echo:Fix the tests now.");
    try std.testing.expectEqualStrings("worker", run.jobList()[0].agent_id);
}

test "P20B /run writes the named output file and answers with the package's reference" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.workerAgent();
    var harness = Harness{ .mode = .echo };
    var run = subagents.Run.init(fixture.alloc(), harness.spawner(), test_policy_hash);
    defer run.deinit();
    var ctx = fixture.ctx();
    ctx.run = &run;
    // `output=…` (`slash-commands.js:631-632`): the child is told where the
    // artifact goes, and the run saves the answer there
    // (`resolveSingleOutput`, `single-output.js:341-372`) and names it
    // (`formatSavedOutputReference`, `:228-242`).
    const reply = try execute(ctx, .run, "worker[output=out/notes.md] write the notes");
    const path = try std.fs.path.join(fixture.alloc(), &.{ fixture.cwd, "out", "notes.md" });
    try std.testing.expect(!reply.is_error);
    // The task the child got carries the package's output section, with the
    // absolute path the run resolved (`resolveSingleOutputPath`, `:97-111`).
    try std.testing.expect(std.mem.startsWith(u8, reply.text, "echo:write the notes\n\n---\n**Output:**\nWrite your findings to exactly this path: "));
    const instruction = try std.fmt.allocPrint(fixture.alloc(), "Write your findings to exactly this path: {s}\nThis path is authoritative for this run.\nIgnore any other output filename or output path mentioned elsewhere, including output destinations in the base agent prompt, system prompt, or task instructions.", .{path});
    try std.testing.expect(std.mem.indexOf(u8, reply.text, instruction) != null);
    // The reference follows the answer, and the file holds exactly the answer
    // the child gave (`finalizeSingleOutput`, `:397-419`).
    const marker = "\n\nOutput saved to: ";
    const at = std.mem.indexOf(u8, reply.text, marker) orelse return error.TestUnexpectedResult;
    const answer = reply.text[0..at];
    const reference = reply.text[at + marker.len ..];
    try std.testing.expect(std.mem.startsWith(u8, reference, path));
    try std.testing.expect(std.mem.endsWith(u8, reference, "). Read this file if needed."));
    const saved = try fixture.read("project/out/notes.md");
    try std.testing.expectEqualStrings(answer, saved);
    // The size and line count in the reference are the answer's own.
    const bytes_text = try std.fmt.allocPrint(fixture.alloc(), "{d} B, {d} lines", .{ answer.len, std.mem.count(u8, answer, "\n") + 1 });
    try std.testing.expect(std.mem.indexOf(u8, reference, bytes_text) != null);
    // The job carries the file too, which is what a caller reads.
    try std.testing.expectEqualStrings(path, run.jobList()[0].saved_output_path.?);
}

test "P20B /run outputMode file-only shows the reference alone and needs a file" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.workerAgent();
    var harness = Harness{ .mode = .echo };
    var run = subagents.Run.init(fixture.alloc(), harness.spawner(), test_policy_hash);
    defer run.deinit();
    var ctx = fixture.ctx();
    ctx.run = &run;
    const path = try std.fs.path.join(fixture.alloc(), &.{ fixture.cwd, "only.md" });
    const reply = try execute(ctx, .run, "worker[output=only.md,outputMode=file-only] write it");
    try std.testing.expect(!reply.is_error);
    // `result.finalOutput` for `file-only` is the reference alone
    // (`execution.js:1491-1493`).
    try std.testing.expect(std.mem.startsWith(u8, reply.text, "Output saved to: "));
    try std.testing.expect(std.mem.indexOf(u8, reply.text, "echo:") == null);
    try std.testing.expect(std.mem.startsWith(u8, reply.text, try std.fmt.allocPrint(fixture.alloc(), "Output saved to: {s} (", .{path})));
    // `validateFileOnlyOutputMode` (`single-output.js:244-249`) refuses a
    // `file-only` run that names no file, before any child starts.
    var fresh = subagents.Run.init(fixture.alloc(), harness.spawner(), test_policy_hash);
    defer fresh.deinit();
    var bare = fixture.ctx();
    bare.run = &fresh;
    const refused = try execute(bare, .run, "worker[outputMode=file-only] write it");
    try expectReply(refused, "Single run (worker) sets outputMode: \"file-only\" but does not configure an output file. Set output to a path or use outputMode: \"inline\".");
    try std.testing.expect(refused.is_error);
    try std.testing.expectEqual(@as(usize, 0), fresh.jobList().len);
    // An `output` of `false` is the package's "no file", and an `outputMode`
    // the package does not know is ignored (`slash-commands.js:31-37`).
    const off = try execute(bare, .run, "worker[output=false,outputMode=bogus] write it");
    try expectReply(off, "echo:write it");
    try std.testing.expect(!off.is_error);
    // `output=true` is the agent's own output (`normalizeSingleOutputOverride`,
    // `single-output.js:88-95`), and pz's definitions have none.
    const inherited = try execute(bare, .run, "worker[output=true] write it");
    try expectReply(inherited, "echo:write it");
    try std.testing.expect(!inherited.is_error);
}

test "P20B /run hands the named skills to the child in the package's section" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.workerAgent();
    try fixture.write("agent/skills/review/SKILL.md",
        \\---
        \\name: review
        \\description: Review a change & its tests
        \\---
        \\Read the diff and say what is wrong.
    );
    var harness = Harness{ .mode = .echo };
    var run = subagents.Run.init(fixture.alloc(), harness.spawner(), test_policy_hash);
    defer run.deinit();
    var ctx = fixture.ctx();
    ctx.run = &run;
    const reply = try execute(ctx, .run, "worker[skill=review] check the change");
    const location = try std.fs.path.join(fixture.alloc(), &.{ fixture.agent_dir, "skills", "review", "SKILL.md" });
    // `buildSkillInjection` (`skills.js:645-669`): the package's own section,
    // with the name, the XML-escaped description and the file's path.
    try std.testing.expect(std.mem.startsWith(u8, reply.text, "echo:The following configured skills are available to this subagent.\n"));
    try std.testing.expect(std.mem.indexOf(u8, reply.text, "<name>review</name>") != null);
    try std.testing.expect(std.mem.indexOf(u8, reply.text, "<description>Review a change &amp; its tests</description>") != null);
    try std.testing.expect(std.mem.indexOf(u8, reply.text, try std.fmt.allocPrint(fixture.alloc(), "<location>{s}</location>", .{location})) != null);
    // The section heads the task, the way the package's system prompt section
    // comes before the task (`buildEffectiveSystemPrompt`, `effective-system-prompt.js:15-25`).
    try std.testing.expect(std.mem.endsWith(u8, reply.text, "</available_skills>\n\ncheck the change"));
    // `skills=` is the package's alias, and `+` separates the names.
    const alias = try execute(ctx, .run, "worker[skills=review] check again");
    try std.testing.expect(std.mem.indexOf(u8, alias.text, "<name>review</name>") != null);
    // A name the profile has no skill for is the package's preflight refusal
    // (`preflight.js:189-190`), and `pi-subagents` is never injectable
    // (`preflight.js:185-188`).
    var fresh = subagents.Run.init(fixture.alloc(), harness.spawner(), test_policy_hash);
    defer fresh.deinit();
    var bare = fixture.ctx();
    bare.run = &fresh;
    const missing = try execute(bare, .run, "worker[skill=ghost+review] check the change");
    try expectReply(missing, "Missing skills: ghost");
    try std.testing.expect(missing.is_error);
    const orchestration = try execute(bare, .run, "worker[skill=pi-subagents] check the change");
    try expectReply(orchestration, "The pi-subagents orchestration skill is not child-injectable.");
    try std.testing.expectEqual(@as(usize, 0), fresh.jobList().len);
}

test "P20B /run --fork starts the child from the parent's own conversation" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.workerAgent();
    // The session file the run names: pi writes one `message` entry per turn
    // (`pi_format.zig`), and the fork is those messages
    // (`execution.js:1642-1646`).
    try fixture.write("sessions/0199aaaa-1111-7000-8000-000000000001.jsonl",
        \\{"type":"session","id":"0199aaaa-1111-7000-8000-000000000001"}
        \\{"type":"message","message":{"role":"user","content":[{"type":"text","text":"hello there"}]}}
        \\{"type":"message","message":{"role":"assistant","content":[{"type":"text","text":"hi, how can I help?"}]}}
        \\
    );
    var harness = Harness{ .mode = .echo };
    var run = subagents.Run.init(fixture.alloc(), harness.spawner(), test_policy_hash);
    defer run.deinit();
    var ctx = fixture.ctx();
    ctx.run = &run;
    ctx.session_dir = try std.fs.path.join(fixture.alloc(), &.{ fixture.root, "sessions" });
    ctx.session_id = "0199aaaa-1111-7000-8000-000000000001";
    const forked = try execute(ctx, .run, "worker carry on --fork");
    try std.testing.expect(!forked.is_error);
    try std.testing.expect(std.mem.startsWith(u8, forked.text, "echo:## Parent conversation (forked)\n\n"));
    try std.testing.expect(std.mem.indexOf(u8, forked.text, "user: hello there\n\nassistant: hi, how can I help?") != null);
    try std.testing.expect(std.mem.endsWith(u8, forked.text, "\n\ncarry on"));
    // Without `--fork` the child starts fresh: no parent conversation.
    const fresh = try execute(ctx, .run, "worker carry on");
    try expectReply(fresh, "echo:carry on");
    // The flag is the package's, so it is read only as the last word
    // (`extractExecutionFlags`, `slash-commands.js:64-87`).
    const not_last = try execute(ctx, .run, "worker carry on --fork now");
    try expectReply(not_last, "echo:carry on --fork now");
}

test "P20B /prompt-workflow hands {previous} along and forks on --fork or --fresh" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.workerAgent();
    try fixture.write("project/.pi/prompts/first.md",
        \\---
        \\description: The first step
        \\subagent: worker
        \\---
        \\First {previous}done.
    );
    try fixture.write("project/.pi/prompts/second.md",
        \\---
        \\description: The second step
        \\subagent: scout
        \\---
        \\Second, after: {previous}
    );
    try fixture.write("project/.pi/prompts/both.md",
        \\---
        \\description: Both steps
        \\subagent: worker
        \\chain: first -> second
        \\---
        \\unused
    );
    try fixture.write("project/.pi/prompts/forked.md",
        \\---
        \\description: A forking step
        \\subagent: worker
        \\fork: true
        \\---
        \\Forked step.
    );
    try fixture.write("sessions/s1.jsonl",
        \\{"type":"message","message":{"role":"user","content":[{"type":"text","text":"the parent said this"}]}}
        \\
    );
    var harness = Harness{ .mode = .echo };
    var run = subagents.Run.init(fixture.alloc(), harness.spawner(), test_policy_hash);
    defer run.deinit();
    var ctx = fixture.ctx();
    ctx.run = &run;
    ctx.session_dir = try std.fs.path.join(fixture.alloc(), &.{ fixture.root, "sessions" });
    ctx.session_id = "s1";
    // `promptWorkflowScript` (`prompt-workflows.js:196-215`): step one gets an
    // empty `{previous}`, and step two gets step one's own output.
    const chained = try execute(ctx, .prompt_workflow, "both");
    try expectReply(chained, "echo:Second, after: echo:First done.");
    try std.testing.expectEqualStrings("scout", run.jobList()[1].agent_id);
    // `--subagent <name>` is the runtime's agent override
    // (`prompt-workflows.js:186-194`, `:209-212`).
    const overridden = try execute(ctx, .prompt_workflow, "first --subagent scout");
    try expectReply(overridden, "echo:First done.");
    try std.testing.expectEqualStrings("scout", run.jobList()[2].agent_id);
    // The frontmatter's `fork: true` is `context: "fork"`
    // (`prompt-workflows.js:102-103`).
    const forked = try execute(ctx, .prompt_workflow, "forked");
    try std.testing.expect(std.mem.indexOf(u8, forked.text, "## Parent conversation (forked)") != null);
    try std.testing.expect(std.mem.indexOf(u8, forked.text, "user: the parent said this") != null);
    // `--fresh` overrides the workflow's own fork (`prompt-workflows.js:211`).
    const fresh = try execute(ctx, .prompt_workflow, "forked --fresh");
    try expectReply(fresh, "echo:Forked step.");
    // `--fork` overrides a workflow that did not ask for one.
    const forced = try execute(ctx, .prompt_workflow, "first --fork");
    try std.testing.expect(std.mem.indexOf(u8, forced.text, "## Parent conversation (forked)") != null);
}

// ---------------------------------------------------------------------------
// P20-A: the interactive commands
// ---------------------------------------------------------------------------

/// A foreground `subagent` call in a thread of its own, the way the agent loop
/// runs a tool call while the user types a slash command.
const FgCall = struct {
    run: *subagents.Run,
    agent: []const u8,
    result: ?subagents.ForegroundResult = null,
    thread: ?std.Thread = null,

    fn main(self: *FgCall) void {
        self.result = self.run.runForeground(.{ .agent = self.agent, .task = "a long task" }, null) catch null;
    }

    fn start(self: *FgCall) !void {
        self.thread = try std.Thread.spawn(.{}, main, .{self});
    }

    fn join(self: *FgCall) void {
        if (self.thread) |thread| thread.join();
        self.thread = null;
    }

    /// Frees what the finished call left.
    fn release(self: *FgCall) void {
        self.join();
        if (self.result) |outcome| {
            self.run.alloc.free(outcome.text);
            self.run.alloc.free(outcome.output);
            if (outcome.err_msg) |message| self.run.alloc.free(message);
        }
        self.result = null;
    }
};

fn waitForJobs(run: *subagents.Run, count: usize) !void {
    const deadline = iog.unixMilli() + 20_000;
    while (true) {
        const jobs = try run.snapshotJobs(std.testing.allocator);
        defer std.testing.allocator.free(jobs);
        if (jobs.len >= count) return;
        if (iog.unixMilli() >= deadline) return error.TestUnexpectedResult;
        iog.sleepNs(5 * std.time.ns_per_ms) catch {};
    }
}

test "P20-A /subagents-detach detaches the newest foreground run and its child keeps running" {
    // `slash-commands.js:704-736`: no id picks the latest single-subagent
    // foreground control, `control.detach()` hands it over, and the package
    // sends the text below (`:732`).
    var fixture = try Fixture.init();
    defer fixture.deinit();
    var harness = Harness{ .mode = .silent };
    var run = subagents.Run.init(std.testing.allocator, harness.spawner(), test_policy_hash);
    defer run.deinit();
    var ctx = fixture.ctx();
    ctx.run = &run;

    // Nothing runs yet: the package's "nothing to detach" text.
    try expectReply(try execute(ctx, .subagents_detach, ""), "No active foreground single-subagent run to detach.");

    // A background run is not a foreground control.
    _ = try run.spawnBackground(.{ .agent = "scout", .task = "bg" });
    try expectReply(try execute(ctx, .subagents_detach, ""), "No active foreground single-subagent run to detach.");
    try expectReply(try execute(ctx, .subagents_detach, "subagent-1"), "No active foreground run found for 'subagent-1'.");

    var call = FgCall{ .run = &run, .agent = "worker" };
    try call.start();
    defer call.release();
    try waitForJobs(&run, 2);
    const reply = try execute(ctx, .subagents_detach, "");
    try expectReply(reply, "Detached foreground run subagent-2 without terminating its child. Use /subagents-fleet to inspect it or /subagents-stop subagent-2 to stop it. It runs until this session closes.");
    try std.testing.expect(!reply.is_error);
    call.join();
    const outcome = call.result orelse return error.TestUnexpectedResult;
    try std.testing.expect(outcome.detached);

    // The run is a background job now, still working, and a second detach
    // finds no foreground run.
    const job = run.findJob("subagent-2") orelse return error.TestUnexpectedResult;
    try std.testing.expect(job.isBackground());
    try std.testing.expectEqual(subagents.JobState.running, job.getState());
    try expectReply(try execute(ctx, .subagents_detach, "subagent-2"), "No active foreground run found for 'subagent-2'.");
    try run.stop("subagent-1");
    try run.stop("subagent-2");
    _ = try run.wait("subagent-1", 20_000);
    _ = try run.wait("subagent-2", 20_000);
}

test "P20-A /subagents-detach matches an id by prefix and refuses an ambiguous one" {
    // `selectForegroundDetachControl` (`slash-commands.js:192-205`).
    var fixture = try Fixture.init();
    defer fixture.deinit();
    var harness = Harness{ .mode = .silent };
    var run = subagents.Run.init(std.testing.allocator, harness.spawner(), test_policy_hash);
    defer run.deinit();
    var ctx = fixture.ctx();
    ctx.run = &run;

    var first = FgCall{ .run = &run, .agent = "worker" };
    try first.start();
    defer first.release();
    try waitForJobs(&run, 1);
    var second = FgCall{ .run = &run, .agent = "scout" };
    try second.start();
    defer second.release();
    try waitForJobs(&run, 2);

    const ambiguous = try execute(ctx, .subagents_detach, "subagent-");
    try expectReply(ambiguous, "Ambiguous foreground run id prefix 'subagent-' matched: subagent-1, subagent-2. Provide a longer id.");
    try std.testing.expect(ambiguous.is_error);

    // A full id picks its run, not the newest one.
    const named = try execute(ctx, .subagents_detach, "subagent-1");
    try std.testing.expect(std.mem.startsWith(u8, named.text, "Detached foreground run subagent-1 without terminating its child."));
    first.join();
    try std.testing.expect(first.result.?.detached);
    try std.testing.expect(!(run.findJob("subagent-2").?).isBackground());

    // With no id the newest foreground run is the one that is left.
    const left = try execute(ctx, .subagents_detach, "");
    try std.testing.expect(std.mem.startsWith(u8, left.text, "Detached foreground run subagent-2 without terminating its child."));
    second.join();
    try run.stop("subagent-1");
    try run.stop("subagent-2");
    _ = try run.wait("subagent-1", 20_000);
    _ = try run.wait("subagent-2", 20_000);
}

// ---- /subagents-refine ----

/// The project path of the overlay file for an agent, the way the package
/// joins it (`getAgentRefinementPath`).
fn overlayPathFor(a: Allocator, cwd: []const u8, name: []const u8) ![]u8 {
    const file = try std.fmt.allocPrint(a, "{s}.md", .{name});
    return std.fs.path.join(a, &.{ cwd, ".pi", "subagents", "refinements", file });
}

test "P20-A /subagents-refine takes one agent name and names an unknown agent with the package's evidence" {
    // `slash-commands.js:690-697`: one word, else the usage line; the
    // action then resolves the agent (`agent-refinements.js:455-476`).
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.workerAgent();
    try expectReply(try execute(fixture.ctx(), .subagents_refine, ""), "Usage: /subagents-refine <agent>");
    try expectReply(try execute(fixture.ctx(), .subagents_refine, "a b"), "Usage: /subagents-refine <agent>");
    const unknown = try execute(fixture.ctx(), .subagents_refine, "nobody");
    try std.testing.expect(unknown.is_error);
    try std.testing.expect(std.mem.startsWith(u8, unknown.text, "Unknown agent: nobody\nEffective cwd: "));
    try std.testing.expect(std.mem.indexOf(u8, unknown.text, "Discovered agents:\n- worker (user)") != null);
}

test "P20-A /subagents-refine with no recent evidence launches no child and writes nothing" {
    // `agent-refinements.js:527-529`.
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.workerAgent();
    var harness = Harness{ .mode = .refine };
    var run = subagents.Run.init(std.testing.allocator, harness.spawner(), test_policy_hash);
    defer run.deinit();
    var ctx = fixture.ctx();
    ctx.run = &run;
    const reply = try execute(ctx, .subagents_refine, "worker");
    try expectReply(reply, "No bounded recent evidence was found for 'worker'. No proposal child was launched and no overlay was written.");
    try std.testing.expect(!reply.is_error);
    try std.testing.expectEqual(@as(usize, 0), run.jobList().len);
    const path = try overlayPathFor(fixture.alloc(), fixture.cwd, "worker");
    try std.testing.expect(!exists(path));
}

test "P20-A /subagents-refine writes the overlay the package writes, and the next one revises it" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.workerAgent();
    try fixture.reviewerAgent();
    var harness = Harness{ .mode = .echo };
    var run = subagents.Run.init(std.testing.allocator, harness.spawner(), test_policy_hash);
    defer run.deinit();
    var ctx = fixture.ctx();
    ctx.run = &run;
    // The evidence: one finished run of the agent.
    _ = try execute(ctx, .run, "worker summarise the tree");

    // A proposal child that answers a proposal citing the packet's first id.
    harness.mode = .refine;
    const reply = try execute(ctx, .subagents_refine, "worker");
    const path = try overlayPathFor(fixture.alloc(), fixture.cwd, "worker");
    const want = try std.fmt.allocPrint(fixture.alloc(), "Wrote refinement overlay for 'worker' at revision 1.\nPath: {s}\nEvidence items: 1\nEdits: 1", .{path});
    try expectReply(reply, want);
    try std.testing.expect(!reply.is_error);

    // The proposal child was the package's `reviewer`, a run of its own.
    try std.testing.expectEqualStrings("reviewer", run.jobList()[1].agent_id);
    // Its task is the package's, with the evidence packet.
    const task = run.jobList()[1].prompt;
    try std.testing.expect(std.mem.startsWith(u8, task, "You are a fresh read-only proposal child for project-local refinement of one subagent: worker.\nDo not read files."));
    try std.testing.expect(std.mem.indexOf(u8, task, "\n\nCurrent overlay:\n(none)\n\nEvidence packet:\n[\n  {\n    \"id\": \"live:subagent-1:0\",\n    \"source\": \"live-state\",\n    \"runId\": \"subagent-1\",\n    \"agent\": \"worker\",") != null);

    // The file: the package's metadata, the current block and the snapshots.
    const bytes = try fixture.read("project/.pi/subagents/refinements/worker.md");
    try std.testing.expect(std.mem.startsWith(u8, bytes, "<!-- pi-subagents-refinement:v1\n{\n  \"agent\": \"worker\",\n  \"revision\": 1,\n  \"updatedAt\": \""));
    try std.testing.expect(std.mem.indexOf(u8, bytes, "\n-->\n\n# Current refinement for `worker`\n\n```pi-subagents-refinement-current\n- Answer in one short paragraph.\n```\n\n# Snapshots\n\n```pi-subagents-refinement-snapshots-json\n[\n  {\n    \"revision\": 1,") != null);
    try std.testing.expect(std.mem.endsWith(u8, bytes, "\"proposalAgent\": \"reviewer\"\n  }\n]\n```\n"));
    const parsed = switch (try refine_mod.parseFile(fixture.alloc(), bytes, path)) {
        .ok => |p| p,
        .err => return error.TestUnexpectedResult,
    };
    try std.testing.expectEqual(@as(i64, 1), parsed.metadata.revision);
    try std.testing.expectEqualStrings("user", parsed.metadata.base.source);
    try std.testing.expectEqual(@as(usize, 64), parsed.metadata.base.systemPromptSha256.len);
    try std.testing.expectEqualStrings("- Answer in one short paragraph.", parsed.current);
    try std.testing.expectEqual(@as(usize, 1), parsed.snapshots.len);
    try std.testing.expectEqualStrings("refine", parsed.snapshots[0].action);
    try std.testing.expectEqualStrings("", parsed.snapshots[0].before);
    try std.testing.expectEqualStrings("live:subagent-1:0", parsed.snapshots[0].evidenceIds[0]);

    // A second run revises it: revision 2, the old guidance as `before`, and
    // the old overlay is shown to the proposal child.
    const second = try execute(ctx, .subagents_refine, "worker");
    try std.testing.expect(std.mem.startsWith(u8, second.text, "Wrote refinement overlay for 'worker' at revision 2.\n"));
    try std.testing.expect(std.mem.indexOf(u8, run.jobList()[2].prompt, "\n\nCurrent overlay:\n- Answer in one short paragraph.\n\nEvidence packet:") != null);
    const again = switch (try refine_mod.parseFile(fixture.alloc(), try fixture.read("project/.pi/subagents/refinements/worker.md"), path)) {
        .ok => |p| p,
        .err => return error.TestUnexpectedResult,
    };
    try std.testing.expectEqual(@as(i64, 2), again.metadata.revision);
    try std.testing.expectEqual(@as(usize, 2), again.snapshots.len);
    try std.testing.expectEqualStrings("- Answer in one short paragraph.", again.snapshots[1].before);
}

test "P20-A /subagents-refine writes nothing when the proposal child fails or proposes badly" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.workerAgent();
    try fixture.reviewerAgent();
    var harness = Harness{ .mode = .echo };
    var run = subagents.Run.init(std.testing.allocator, harness.spawner(), test_policy_hash);
    defer run.deinit();
    var ctx = fixture.ctx();
    ctx.run = &run;
    _ = try execute(ctx, .run, "worker summarise the tree");
    const path = try overlayPathFor(fixture.alloc(), fixture.cwd, "worker");

    // A child that answers prose is not a proposal (`:534-536`).
    const prose = try execute(ctx, .subagents_refine, "worker");
    try expectReply(prose, "Refinement proposal must be an object. No overlay was written.");
    try std.testing.expect(prose.is_error);
    try std.testing.expect(!exists(path));

    // A child that cannot run is the package's failure line (`:531-533`).
    var denied = Harness{ .mode = .mismatch };
    run.spawner = denied.spawner();
    const failed = try execute(ctx, .subagents_refine, "worker");
    try std.testing.expect(std.mem.startsWith(u8, failed.text, "Refinement proposal child failed. No overlay was written."));
    try std.testing.expect(failed.is_error);
    try std.testing.expect(!exists(path));
}

test "P20-A /subagents-refine reports a damaged overlay file instead of overwriting it" {
    // `readExisting` (`agent-refinements.js:62-67`) throws, and the action
    // answers the message (`:479-484`).
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.workerAgent();
    try fixture.write("project/.pi/subagents/refinements/worker.md", "not a refinement file\n");
    var harness = Harness{ .mode = .refine };
    var run = subagents.Run.init(std.testing.allocator, harness.spawner(), test_policy_hash);
    defer run.deinit();
    var ctx = fixture.ctx();
    ctx.run = &run;
    const reply = try execute(ctx, .subagents_refine, "worker");
    const path = try overlayPathFor(fixture.alloc(), fixture.cwd, "worker");
    const want = try std.fmt.allocPrint(fixture.alloc(), "{s} is missing refinement metadata.", .{path});
    try expectReply(reply, want);
    try std.testing.expect(reply.is_error);
    try std.testing.expectEqualStrings("not a refinement file\n", try fixture.read("project/.pi/subagents/refinements/worker.md"));
}

test "P20-A /subagents-refine reads the project's artifacts as evidence and skips the old ones" {
    // `collectBoundedRefinementEvidence` (`agent-refinements.js:289-329`).
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.workerAgent();
    const now = iog.unixMilli();
    const recent = try refine_mod.isoFromMs(fixture.alloc(), now - 60_000);
    const old = try refine_mod.isoFromMs(fixture.alloc(), now - 30 * 24 * 60 * 60 * 1000);
    const meta = try std.fmt.allocPrint(fixture.alloc(), "{{\"agent\":\"worker\",\"runId\":\"r1\",\"timestamp\":\"{s}\",\"exitCode\":1,\"model\":\"acme/m2\",\"error\":\"boom\",\"controlEvents\":[{{\"reason\":\"needs_attention\",\"message\":\"stuck\"}}]}}", .{recent});
    try fixture.write("project/.pi/subagents/artifacts/run_worker_meta.json", meta);
    try fixture.write("project/.pi/subagents/artifacts/run_worker_output.md", "the child said this\n");
    const stale = try std.fmt.allocPrint(fixture.alloc(), "{{\"agent\":\"worker\",\"timestamp\":\"{s}\"}}", .{old});
    try fixture.write("project/.pi/subagents/artifacts/old_worker_meta.json", stale);
    try fixture.write("project/.pi/subagents/artifacts/other_meta.json", "{\"agent\":\"scout\"}");
    try fixture.write("project/.pi/subagents/artifacts/broken_meta.json", "{not json");

    const items = try refine_mod.collectEvidence(fixture.alloc(), fixture.cwd, "worker", &.{}, now);
    try std.testing.expectEqual(@as(usize, 1), items.len);
    try std.testing.expectEqualStrings("artifact:run_worker", items[0].id);
    try std.testing.expectEqualStrings("artifact-output", items[0].source);
    try std.testing.expectEqualStrings("r1", items[0].runId.?);
    try std.testing.expectEqualStrings("failed", items[0].status.?);
    try std.testing.expectEqualStrings("acme/m2", items[0].model.?);
    try std.testing.expectEqualStrings("boom", items[0].errors.?[0]);
    try std.testing.expectEqualStrings("needs_attention: stuck", items[0].controlSignals.?[0]);
    try std.testing.expectEqualStrings("the child said this\n", items[0].outputTail.?);
    try std.testing.expectEqual(@as(usize, 2), items[0].refs.len);
}

test "P20-A the refinement overlay is appended to the agent's child prompt, and only when it has guidance" {
    // `appendAgentRefinementOverlay` (`agent-refinements.js:332-355`).
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.workerAgent();
    try fixture.reviewerAgent();
    const a = fixture.alloc();
    try std.testing.expect((try refine_mod.overlayText(a, fixture.cwd, "worker")) == null);
    var harness = Harness{ .mode = .echo };
    var run = subagents.Run.init(std.testing.allocator, harness.spawner(), test_policy_hash);
    defer run.deinit();
    var ctx = fixture.ctx();
    ctx.run = &run;
    _ = try execute(ctx, .run, "worker summarise the tree");
    harness.mode = .refine;
    _ = try execute(ctx, .subagents_refine, "worker");
    const overlay = (try refine_mod.overlayText(a, fixture.cwd, "worker")) orelse return error.TestUnexpectedResult;
    const source = try std.json.Stringify.valueAlloc(a, try std.fs.path.join(a, &.{ ".pi", "subagents", "refinements", "worker.md" }), .{});
    const want = try std.fmt.allocPrint(
        a,
        "<pi-subagents-refinement agent=\"worker\" source={s}>\nProject-local refinement guidance generated from recent bounded evidence.\nIt does not override tool, developer, task, output, acceptance, or safety instructions.\n\n- Answer in one short paragraph.\n</pi-subagents-refinement>",
        .{source},
    );
    try std.testing.expectEqualStrings(want, overlay);
    // Another agent has none, and a name that cannot be a file name has none.
    try std.testing.expect((try refine_mod.overlayText(a, fixture.cwd, "scout")) == null);
    try std.testing.expect((try refine_mod.overlayText(a, fixture.cwd, "../escape")) == null);
}

test "PZZ fleet foreground slash work yields to the UI, publishes once and remains stoppable" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.workerAgent();
    var harness = Harness{ .mode = .echo };
    var run = subagents.Run.init(std.testing.allocator, harness.spawner(), test_policy_hash);
    defer run.deinit();
    var ctx = fixture.ctx();
    ctx.run = &run;
    var fg = Foreground{};
    ctx.foreground = &fg;
    const bare = try execute(ctx, .run, "worker[timeoutMs] write the file");
    try std.testing.expect(bare.is_error);
    for ([_][]const u8{ "0", "-1", "1800001", "bad", "", "1,timeoutMs=2000" }) |ms| {
        const input = try std.fmt.allocPrint(ctx.alloc, "worker[timeoutMs={s}] write the file", .{ms});
        const invalid = try execute(ctx, .run, input);
        try std.testing.expect(invalid.is_error);
        try std.testing.expect(fg.job == null);
    }
    try std.testing.expectEqual(@as(u64, 0), run.spawnCount());
    for ([_]bool{ false, true }) |stop| {
        if (stop) harness.mode = .silent;
        const started = try execute(ctx, .run, "worker write the file");
        try std.testing.expect(!started.is_error);
        try std.testing.expectEqual(@as(usize, 0), started.text.len);
        const job = fg.job orelse return error.MissingJob;
        try std.testing.expect(!job.isBackground());
        if (stop) {
            try std.testing.expect(try fg.poll(ctx.alloc) == null);
            fg.stop();
        }
        const deadline = iog.unixMilli() + 20_000;
        while (!job.getState().terminal() and iog.unixMilli() < deadline) try iog.sleepNs(10 * std.time.ns_per_ms);
        const reply = (try fg.poll(ctx.alloc)) orelse return error.MissingReply;
        if (stop) {
            try std.testing.expect(reply.is_error);
            try std.testing.expect(std.mem.indexOf(u8, reply.text, "stopped") != null);
        } else {
            try expectReply(reply, "echo:write the file");
        }
        try std.testing.expect(job.thread == null);
        try std.testing.expect(fg.job == null);
        try std.testing.expect(try fg.poll(ctx.alloc) == null);
    }
}

test "PZZ workflow steps run one after the other while the screen polls, and a stop ends the chain" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.workerAgent();
    try fixture.write("project/.pi/prompts/first.md", "---\ndescription: Look around\nsubagent: worker\n---\nFirst {previous}$@.");
    try fixture.write("project/.pi/prompts/second.md", "---\nsubagent: worker\n---\nSecond, after: {previous}");
    try fixture.write("project/.pi/prompts/both.md", "---\nchain: first -> second\n---\nunused");
    var harness = Harness{ .mode = .echo };
    var run = subagents.Run.init(std.testing.allocator, harness.spawner(), test_policy_hash);
    defer run.deinit();
    var ctx = fixture.ctx();
    ctx.run = &run;
    var fg = Foreground{};
    defer fg.deinit();
    ctx.foreground = &fg;
    const Wait = struct {
        fn reply(slot: *Foreground, a: Allocator) !Reply {
            const deadline = iog.unixMilli() + 20_000;
            while (iog.unixMilli() < deadline) {
                if (try slot.poll(a)) |answer| return answer;
                try iog.sleepNs(10 * std.time.ns_per_ms);
            }
            return error.MissingReply;
        }
    };
    const started = try execute(ctx, .prompt_workflow, "both here");
    try expectReply(started, "");
    try std.testing.expectEqualStrings("1/2 first: Look around", fg.job.?.title.text());
    const busy = try execute(ctx, .prompt_workflow, "both");
    try std.testing.expect(busy.is_error);
    const step = try Wait.reply(&fg, ctx.alloc);
    try std.testing.expect(!step.is_error);
    try std.testing.expect(std.mem.startsWith(u8, step.text, "\u{2713} Step 1 of 2 done: first ("));
    try std.testing.expectEqualStrings("2/2 second: Second, after: {previous}", fg.job.?.title.text());
    try expectReply(try Wait.reply(&fg, ctx.alloc), "echo:Second, after: echo:First here.");
    try std.testing.expect(fg.job == null and fg.chain == null);

    harness.mode = .silent;
    _ = try execute(ctx, .prompt_workflow, "both");
    fg.stop();
    const stopped = try Wait.reply(&fg, ctx.alloc);
    try std.testing.expect(stopped.is_error);
    try std.testing.expect(std.mem.startsWith(u8, stopped.text, "The workflow stopped at step 1 of 2 (first).\n"));
    try std.testing.expect(fg.job == null and fg.chain == null);
    try std.testing.expectEqual(@as(u64, 3), run.spawnCount());
    // An answer that is there before the stop arrives does not start the next step.
    harness.mode = .echo;
    _ = try execute(ctx, .prompt_workflow, "both late");
    const job = fg.job.?;
    const deadline = iog.unixMilli() + 20_000;
    while (!job.getState().terminal() and iog.unixMilli() < deadline) try iog.sleepNs(5 * std.time.ns_per_ms);
    try std.testing.expectEqual(subagents.JobState.done, job.getState());
    fg.stop();
    const late = try Wait.reply(&fg, ctx.alloc);
    try expectReplyError(late, "The workflow stopped at step 1 of 2 (first).\necho:First late.");
    try std.testing.expectEqual(@as(u64, 4), run.spawnCount());
    try std.testing.expect(fg.job == null and fg.chain == null);

    // Beside a turn the list still answers and a background run still starts.
    ctx.busy = true;
    const refused = try execute(ctx, .prompt_workflow, "both");
    try std.testing.expect(refused.is_error and std.mem.startsWith(u8, refused.text, "Finish the active turn"));
    try std.testing.expect(!(try execute(ctx, .prompt_workflow, "list")).is_error);
    try std.testing.expect(!(try execute(ctx, .prompt_workflow, "first now --bg")).is_error);
    try std.testing.expectEqual(@as(u64, 5), run.spawnCount());
}

test "PZZ fleet foreground slot hands a detached worker to the run without consuming its result" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.workerAgent();
    var harness = Harness{ .mode = .silent };
    var run = subagents.Run.init(std.testing.allocator, harness.spawner(), test_policy_hash);
    defer run.deinit();
    var ctx = fixture.ctx();
    ctx.run = &run;
    var fg = Foreground{};
    ctx.foreground = &fg;
    _ = try execute(ctx, .run, "worker wait");
    const job = fg.job orelse return error.MissingJob;
    run.max_active_async = 0;
    try std.testing.expect(!run.detach(job.id));
    run.max_active_async = 1;
    try std.testing.expect(run.detach(job.id));
    try std.testing.expectEqual(@as(u64, 1), run.activeAsync());
    try std.testing.expectError(error.AsyncCapacity, run.spawnBackground(.{ .agent = "worker", .task = "second" }));
    try std.testing.expect(try fg.poll(ctx.alloc) == null);
    try std.testing.expect(fg.job == null);
    try std.testing.expect(job.thread != null);
    try run.stop(job.id);
    try std.testing.expectEqual(subagents.JobState.canceled, (try run.wait(job.id, 20000)).state);
}

test "PZZ fleet child watchdog interrupts an in-flight review on stop and job deadline" {
    const Probe = struct {
        aborter: review_api.Aborter = .{ .vt = &review_api.Aborter.Bind(@This(), abort).vt },
        fired: std.atomic.Value(bool) = .init(false),

        fn abort(self: *@This()) void {
            self.fired.store(true, .release);
        }
    };
    for ([_]bool{ true, false }) |stop| {
        var job = subagents.Job{
            .id = @constCast("subagent-1"),
            .agent_id = @constCast("worker"),
            .prompt = "",
            .request_id = "",
            .started_ms = iog.unixMilli(),
            .timeout_ms = if (stop) 30_000 else 80,
        };
        var state = ChildReview.init(&job, 60_000);
        var probe: Probe = .{};
        state.abort_slot.set(&probe.aborter);
        const thread = try std.Thread.spawn(.{}, ChildReview.monitor, .{&state});
        defer {
            state.finished.store(true, .release);
            thread.join();
            state.abort_slot.set(null);
        }
        if (stop) job.stop_requested.store(true, .release);
        const until = iog.unixMilli() + 5000;
        while (!probe.fired.load(.acquire) and iog.unixMilli() < until) try iog.sleepNs(2 * std.time.ns_per_ms);
        try std.testing.expect(probe.fired.load(.acquire));
        try std.testing.expect(state.cancel_src.isCanceled());
        try std.testing.expect(!state.wait_failed.load(.acquire));
    }
}
