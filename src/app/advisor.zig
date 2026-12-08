//! The owner's `pi-advisor-flow` 0.8.3 package (row P21), native: its five
//! slash commands, their texts, and its settings file.
//!
//! The package registers five commands (`commands/registration.ts:15-28`):
//!
//!   * `advisor` — `commands/model-commands.ts:19-23`: enable the
//!     Executor/Advisor flow and take the configured or explicitly named
//!     Executor model; accepts `contextMaxChars=N`
//!     (`config/args.ts:14-37`);
//!   * `advisor-manual` — `commands/manual-command.ts:17-19`: consult the
//!     Advisor in parallel with an optional focused question;
//!   * `advisor-models` — `commands/model-commands.ts:25-27`: choose and persist
//!     the Executor and Advisor models with reasoning levels;
//!   * `advisor-settings` — `commands/settings-commands.ts:20-22`: the settings
//!     list of `ui/settings-items.ts:253-560`;
//!   * `advisor-off` — `commands/settings-commands.ts:57-58`: stop on-demand
//!     Advisor calls and keep the current model.
//!
//! pz cannot host Pi's `ctx.ui.custom` overlays, so each command does its work
//! natively and prints the package's own text: the descriptions, the activation
//! line, the model-selector titles, the settings labels and values, the saved
//! path and the notices. The interactive parts pz lacks — the searchable model
//! selector, the settings selector and the manual dialog — are listed with
//! their own titles and the values that would be shown.
//!
//! Settings live where the package puts them: `<agent dir>/advisor.json`
//! (`config/storage.ts:145-180`, `:193-238`). The project copy
//! (`<cwd>/.pi/advisor.json`) is listed by `configPaths` and never applied,
//! exactly as the package never applies repository-controlled configuration.
const std = @import("std");
const iog = @import("iog");
const advisor = @import("../core/tools/plugins/advisor.zig");

const Allocator = std.mem.Allocator;

/// The package's name (`package.json`), and the inventory's row P21.
pub const package_name = advisor.package_name;

/// The package's own core: its tools, settings, outcome log and advice ledger
/// (`core/tools/plugins/advisor.zig`). The runtime reads the model ref split
/// and the session from here.
pub const core = advisor;

/// `commands/model-commands.ts:20-21`.
pub const advisor_desc = "Enable the Executor/Advisor flow and switch to the configured or explicitly selected Executor model; accepts contextMaxChars=N";

/// `commands/manual-command.ts:18-19`.
pub const advisor_manual_desc = "Consult the Advisor in parallel; accepts an optional focused question and fans its response out to the Executor";

/// `commands/model-commands.ts:26-27`.
pub const advisor_models_desc = "Select and persist the Executor and Advisor models with reasoning levels";

/// `commands/settings-commands.ts:21`.
pub const advisor_settings_desc = "Configure Advisor settings";

/// `commands/settings-commands.ts:58`.
pub const advisor_off_desc = "Disable on-demand Advisor calls; keep the current model";

/// The five commands the package registers, in its registration order.
pub const command_names = [_][]const u8{ "advisor-manual", "advisor", "advisor-models", "advisor-settings", "advisor-off" };

/// `commands/model-options.ts:35-36`.
pub const activation_explanation = "The Advisor is a second-opinion model that reviews the Executor's context and returns risks, alternatives, and verification steps without changing files or running tools.";

/// `commands/model-options.ts:7`.
pub const default_effort_level = "Default (Model Default)";

/// `config/types.ts:14`: `MAX_CONTEXT_MAX_CHARS = Number.MAX_SAFE_INTEGER`.
pub const max_context_max_chars: u64 = 9007199254740991;

/// `config/args.ts:29`.
pub const context_max_chars_error = "contextMaxChars must be a non-negative integer no greater than 9007199254740991.";

/// `commands/model-picker.ts:36`.
pub const no_selectable_models = "No selectable models are available. Configure a provider with /login or models.json, then retry.";

/// `commands/model-picker.ts:61`, `:69`, `:89`, `:97`.
pub const select_executor_model = "Select Executor Model";
pub const select_executor_effort = "Select Executor Reasoning/Thinking Level";
pub const select_advisor_model = "Select Advisor Model";
pub const select_advisor_effort = "Select Advisor Reasoning/Thinking Level";

/// `commands/activation-preparation.ts:94`.
pub const models_not_configured = "Advisor models are not configured or available. Run /advisor to choose them.";

/// `commands/model-options.ts:143-149`: the explicit-model errors.
pub fn modelError(alloc: Allocator, label: []const u8, ref: []const u8, missing: bool) ![]u8 {
    if (ref.len == 0) return std.fmt.allocPrint(alloc, "{s} model not configured", .{label});
    if (missing) return std.fmt.allocPrint(alloc, "{s} model not found: {s}", .{ label, ref });
    return std.fmt.allocPrint(alloc, "{s} model unavailable: {s}", .{ label, ref });
}

/// `commands/activation.ts:140`: the line a successful activation announces,
/// with the package's own separators (`·`) and `thinking:` labels.
pub fn activationReadyText(alloc: Allocator, executor: []const u8, executor_effort: ?[]const u8, advisor_ref: []const u8, advisor_effort: ?[]const u8) ![]u8 {
    return std.fmt.allocPrint(alloc, "{s}\n\nAdvisor flow ready — Executor: {s} (thinking: {s}) · Advisor: {s} (thinking: {s})", .{
        activation_explanation,
        executor,
        executor_effort orelse "default",
        advisor_ref,
        advisor_effort orelse "default",
    });
}

/// `commands/settings-commands.ts:80`: the line `/advisor-off` announces.
pub fn disabledText(alloc: Allocator, was_always_on: bool) ![]u8 {
    return std.fmt.allocPrint(alloc, "Advisor flow disabled. Current model unchanged.{s}", .{if (was_always_on) " Always on turned off." else ""});
}

/// `commands/model-commands.ts:60-63`.
pub fn savedModelsText(alloc: Allocator, path: []const u8) ![]u8 {
    return std.fmt.allocPrint(alloc, "Saved Executor + Advisor configurations to {s}", .{path});
}

/// `commands/activation-preparation.ts:35-37`.
pub fn loadErrorText(alloc: Allocator, message: []const u8) ![]u8 {
    return std.fmt.allocPrint(alloc, "Advisor command could not load configuration: {s} Fix advisor.json and retry.", .{message});
}

/// `commands/runtime.ts:30`.
pub const budget_exhausted = advisor.budget_exhausted;

/// `ui/model-options.ts:53-86`: the context presets the settings selector
/// offers, by the labels it prints.
pub const context_presets = [_]struct { label: []const u8, value: u64 }{
    .{ .label = "0", .value = 0 },
    .{ .label = "10k", .value = 10_000 },
    .{ .label = "25k", .value = 25_000 },
    .{ .label = "100k", .value = 100_000 },
    .{ .label = "200k", .value = 200_000 },
    .{ .label = "ALL", .value = 9007199254740991 },
};

/// `ui/settings-formatting.ts:50-55`: the preset label, or the number itself.
pub fn contextLabel(context_max_chars: u64) []const u8 {
    for (context_presets) |preset| {
        if (preset.value == context_max_chars) return preset.label;
    }
    return "";
}

/// `ui/settings-formatting.ts:45-48`: `On`/`Off`, with the item's default.
pub fn settingValue(value: ?bool, default: bool) []const u8 {
    return if (value orelse default) "On" else "Off";
}

fn onOff(value: bool) []const u8 {
    return if (value) "On" else "Off";
}

/// One row of the settings selector (`ui/settings-items.ts`): the label and the
/// current value it prints. The selector's per-row description lines are not
/// drawn by pz's text rendering, so none is carried here: every string below is
/// the package's own label or its own value formatting.
pub const SettingsItem = struct {
    label: []const u8,
    value: []const u8,
};

/// The rows `/advisor-settings` lists, in the package's order and with its
/// labels and value formatting (`ui/settings-items.ts:253-560`). Values that
/// the package prints from a number are formatted the same way: `∞` for an
/// unlimited call budget (`:391-394`), the loop threshold as `After N repeats`
/// (`:381`), and a custom rule's `None` (`:351`). Every `value` is owned by the
/// returned slice.
pub fn settingsItems(alloc: Allocator, config: advisor.Config) ![]SettingsItem {
    var items: std.ArrayList(SettingsItem) = .empty;
    errdefer items.deinit(alloc);
    const label = contextLabel(config.context_max_chars);
    const context_value = if (label.len != 0) try alloc.dupe(u8, label) else try std.fmt.allocPrint(alloc, "{d}", .{config.context_max_chars});
    try items.append(alloc, .{ .label = "Context window", .value = context_value });
    try items.append(alloc, .{ .label = "Simple mode", .value = try alloc.dupe(u8, onOff(config.simple_mode)) });
    try items.append(alloc, .{ .label = "Always on", .value = try alloc.dupe(u8, onOff(config.always_on)) });
    if (config.simple_mode) return items.toOwnedSlice(alloc);
    try items.append(alloc, .{ .label = "Advisor reasoning", .value = try alloc.dupe(u8, config.advisor_effort orelse default_effort_level) });
    const whitelist = if (config.model_whitelist.len == 0) try alloc.dupe(u8, "Any model") else blk: {
        var out: std.Io.Writer.Allocating = .init(alloc);
        errdefer out.deinit();
        for (config.model_whitelist, 0..) |model, i| {
            if (i != 0) try out.writer.writeAll(", ");
            try out.writer.writeAll(model);
        }
        break :blk try out.toOwnedSlice();
    };
    try items.append(alloc, .{ .label = "Advisor model whitelist", .value = whitelist });
    try items.append(alloc, .{ .label = "Plan gate", .value = try alloc.dupe(u8, onOff(config.plan_gate)) });
    try items.append(alloc, .{ .label = "Failure gate", .value = try alloc.dupe(u8, onOff(config.failure_gate)) });
    try items.append(alloc, .{ .label = "Completion gate", .value = try alloc.dupe(u8, onOff(config.completion_gate)) });
    try items.append(alloc, .{ .label = "Collapse long responses", .value = try alloc.dupe(u8, onOff(config.collapse_responses)) });
    try items.append(alloc, .{ .label = "Custom invocation", .value = try alloc.dupe(u8, config.custom_invocation orelse "None") });
    const threshold = try std.fmt.allocPrint(alloc, "After {d} repeats", .{config.loop_threshold});
    try items.append(alloc, .{ .label = "Loop threshold", .value = threshold });
    const max_calls = if (config.max_calls_per_session) |value| try std.fmt.allocPrint(alloc, "{d}", .{value}) else try alloc.dupe(u8, "∞");
    try items.append(alloc, .{ .label = "Max Advisor calls/session", .value = max_calls });
    try items.append(alloc, .{ .label = "Session Advisor Summary", .value = try alloc.dupe(u8, onOff(config.session_summary)) });
    try items.append(alloc, .{ .label = "Gate failure mode", .value = try alloc.dupe(u8, config.failure_mode) });
    try items.append(alloc, .{ .label = "Redact common secrets", .value = try alloc.dupe(u8, onOff(config.redact_secrets)) });
    try items.append(alloc, .{ .label = "Repository context", .value = try alloc.dupe(u8, config.git_context.name()) });
    const git_chars = try std.fmt.allocPrint(alloc, "{d}", .{config.git_context_max_chars});
    try items.append(alloc, .{ .label = "Repository context chars", .value = git_chars });
    try items.append(alloc, .{ .label = "Show usage and cost details", .value = try alloc.dupe(u8, onOff(config.show_usage_details)) });
    try items.append(alloc, .{ .label = "Show usage in footer", .value = try alloc.dupe(u8, onOff(config.show_usage_footer)) });
    return items.toOwnedSlice(alloc);
}

pub fn freeSettingsItems(alloc: Allocator, items: []SettingsItem) void {
    // Every value is owned by `settingsItems`; the labels are the package's
    // fixed text.
    for (items) |item| alloc.free(item.value);
    alloc.free(items);
}

/// Renders the settings list the selector would draw.
pub fn renderSettings(alloc: Allocator, config: advisor.Config) ![]u8 {
    const items = try settingsItems(alloc, config);
    defer freeSettingsItems(alloc, items);
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    for (items, 0..) |item, i| {
        if (i != 0) try out.writer.writeByte('\n');
        try out.writer.print("{s}: {s}", .{ item.label, item.value });
    }
    return out.toOwnedSlice();
}

// ---------------------------------------------------------------------------
// Persistence (`commands/settings-persistence.ts`, `config/storage.ts`).
// ---------------------------------------------------------------------------

/// `JSON.stringify(data, null, 2) + "\n"` over an object map: the package's
/// `saveConfig` and `saveGlobalOutcomeLogging` file format
/// (`config/storage.ts:218`, `:244-247`).
pub fn writeConfigObject(alloc: Allocator, agent_dir: []const u8, object: *const std.json.ObjectMap) ![]u8 {
    const path = try advisor.configPath(alloc, agent_dir);
    errdefer alloc.free(path);
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try std.json.Stringify.value(std.json.Value{ .object = object.* }, .{ .whitespace = .indent_2 }, &out.writer);
    try out.writer.writeByte('\n');
    try writeConfigFile(path, out.written());
    return path;
}

fn writeConfigFile(path: []const u8, contents: []const u8) !void {
    if (std.fs.path.dirname(path)) |dir| iog.makeDirAbsolute(dir) catch |err| switch (err) {
        error.PathAlreadyExists => {},
        else => return err,
    };
    const file = try iog.createFileAbsolute(path, .{ .truncate = true });
    defer iog.close(file);
    try iog.fileWriteAll(file, contents);
}

pub const Change = struct { key: []const u8, value: std.json.Value };

/// `saveConfig` (`config/storage.ts:193-238`): the changed keys are merged into
/// the file's current contents; every other key (including the reserved
/// `typesafe_api_key`, `config/storage.ts:41-44`) is preserved.
pub fn saveConfig(alloc: Allocator, agent_dir: []const u8, changes: []const Change) ![]u8 {
    const path = try advisor.configPath(alloc, agent_dir);
    defer alloc.free(path);
    var existing = try advisor.readExistingConfig(alloc, path);
    defer advisor.freeObjectMap(alloc, &existing);
    for (changes) |change| {
        if (existing.getPtr(change.key)) |slot| {
            advisor.freeValue(alloc, slot.*);
            slot.* = try advisor.cloneValue(alloc, change.value);
            continue;
        }
        try existing.put(alloc, try alloc.dupe(u8, change.key), try advisor.cloneValue(alloc, change.value));
    }
    return writeConfigObject(alloc, agent_dir, &existing);
}

// ---------------------------------------------------------------------------
// The commands.
// ---------------------------------------------------------------------------

/// What the runtime supplies to the commands.
pub const Ctx = struct {
    alloc: Allocator,
    /// The Pi agent directory: `<profile>/` — where `advisor.json` and the
    /// outcome log live (`config/storage.ts:147`; `outcomes.ts:46-47`).
    agent_dir: []const u8,
    /// The run's cwd, for the project config path the package lists but never
    /// applies (`config/storage.ts:20-25`, `:172-176`).
    project_dir: ?[]const u8 = null,
    /// The Executor model the run is on now, `provider/model`.
    current_model: ?[]const u8 = null,
    /// The run's Advisor session, for `/advisor-manual`'s consultation.
    session: ?*advisor.Session = null,
};

/// What a command asks the runtime to do after printing `text`. `text`,
/// `executor` and `advisor` are owned by the caller's allocator and freed by
/// whoever applies the reply.
pub const Reply = struct {
    text: []u8,
    /// `/advisor`: the two tools join the active tool list
    /// (`commands/activation.ts:128-134`).
    enable_tools: bool = false,
    /// `/advisor-off`: the two tools leave it (`commands/settings-commands.ts:60-67`).
    disable_tools: bool = false,
    /// `/advisor` and `/advisor-models`: the Executor model this run adopts
    /// (`commands/activation.ts:59-61`, `commands/model-commands.ts:50`).
    executor: ?[]const u8 = null,
    /// The Advisor model the run records in its session state.
    advisor: ?[]const u8 = null,
};

fn textReply(text: []u8) Reply {
    return .{ .text = text };
}

/// `/advisor`'s argument parse (`config/args.ts:14-37`): `executor=`,
/// `advisor=`, `contextMaxChars=`. An invalid context size is the package's
/// error; every other token is ignored.
pub const Args = struct {
    executor: ?[]const u8 = null,
    advisor: ?[]const u8 = null,
    context_max_chars: ?u64 = null,
    error_text: ?[]const u8 = null,
};

pub fn parseArgs(args: []const u8) Args {
    var out: Args = .{};
    var tokens = std.mem.tokenizeAny(u8, args, " \t\r\n");
    while (tokens.next()) |token| {
        const at = std.mem.indexOfScalar(u8, token, '=') orelse continue;
        const key = token[0..at];
        const value = token[at + 1 ..];
        if (std.mem.eql(u8, key, "executor") and value.len != 0) out.executor = value;
        if (std.mem.eql(u8, key, "advisor") and value.len != 0) out.advisor = value;
        if (std.mem.eql(u8, key, "contextMaxChars")) {
            const parsed = std.fmt.parseInt(u64, value, 10) catch {
                out.error_text = context_max_chars_error;
                continue;
            };
            if (parsed > max_context_max_chars) {
                out.error_text = context_max_chars_error;
                continue;
            }
            out.context_max_chars = parsed;
        }
    }
    return out;
}

pub fn isCommand(name: []const u8) bool {
    for (command_names) |command| if (std.mem.eql(u8, command, name)) return true;
    return false;
}

/// Whether the run publishes the package's commands. The runtime sets this from
/// the selected profile, the way Pi loads the extension's commands only while
/// the extension is loaded.
var published = false;

pub fn setEnabled(on: bool) void {
    published = on;
}

pub fn enabled() bool {
    return published;
}

/// The description the picker shows for one of the package's commands.
pub fn description(name: []const u8) []const u8 {
    if (std.mem.eql(u8, name, "advisor")) return advisor_desc;
    if (std.mem.eql(u8, name, "advisor-manual")) return advisor_manual_desc;
    if (std.mem.eql(u8, name, "advisor-models")) return advisor_models_desc;
    if (std.mem.eql(u8, name, "advisor-settings")) return advisor_settings_desc;
    if (std.mem.eql(u8, name, "advisor-off")) return advisor_off_desc;
    return "";
}

pub const HandleError = error{ OutOfMemory, InvalidConfig, WriteFailed };

/// Runs one of the package's commands. The runtime prints `text`, then applies
/// `enable_tools`/`disable_tools`/`executor`/`advisor`.
pub fn handleCommand(ctx: Ctx, name: []const u8, args: []const u8) HandleError!Reply {
    var loaded = advisor.loadConfig(ctx.alloc, ctx.agent_dir) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidConfig => {
            return textReply(try loadErrorText(ctx.alloc, "advisor.json is not valid JSON."));
        },
    };
    defer loaded.deinit();
    const config = loaded.config;
    if (std.mem.eql(u8, name, "advisor")) return activate(ctx, config, args);
    if (std.mem.eql(u8, name, "advisor-off")) return deactivate(ctx, config);
    if (std.mem.eql(u8, name, "advisor-models")) return models(ctx, config);
    if (std.mem.eql(u8, name, "advisor-settings")) return settings(ctx, config);
    if (std.mem.eql(u8, name, "advisor-manual")) return manual(ctx, config, args);
    return textReply(try ctx.alloc.dupe(u8, ""));
}

/// `commands/activation.ts:65-144`.
fn activate(ctx: Ctx, config: advisor.Config, args: []const u8) HandleError!Reply {
    const parsed = parseArgs(args);
    if (parsed.error_text) |message| return textReply(try ctx.alloc.dupe(u8, message));
    const executor = parsed.executor orelse if (config.executor.len != 0) config.executor else ctx.current_model orelse "";
    if (executor.len == 0) return textReply(try modelError(ctx.alloc, "Executor", "", false));
    const advisor_ref = parsed.advisor orelse config.advisor;
    if (advisor_ref.len == 0) return textReply(try modelError(ctx.alloc, "Advisor", "", false));

    // `commands/activation.ts:114-119`: the refs are persisted once both models
    // are known.
    var changes: std.ArrayList(Change) = .empty;
    defer changes.deinit(ctx.alloc);
    try changes.append(ctx.alloc, .{ .key = "executor", .value = .{ .string = executor } });
    try changes.append(ctx.alloc, .{ .key = "advisor", .value = .{ .string = advisor_ref } });
    if (parsed.context_max_chars) |value| {
        try changes.append(ctx.alloc, .{ .key = "contextMaxChars", .value = .{ .integer = @intCast(value) } });
    }
    // `commands/activation.ts:59-61`: an activation also switches the Executor
    // model, and a run that was always-on stops being so only via `/advisor-off`.
    const path = saveConfig(ctx.alloc, ctx.agent_dir, changes.items) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return textReply(try loadErrorText(ctx.alloc, "advisor.json could not be written.")),
    };
    defer ctx.alloc.free(path);
    const text = try activationReadyText(ctx.alloc, executor, config.executor_effort, advisor_ref, config.advisor_effort);
    return .{
        .text = text,
        .enable_tools = true,
        .executor = try ctx.alloc.dupe(u8, executor),
        .advisor = try ctx.alloc.dupe(u8, advisor_ref),
    };
}

/// `commands/settings-commands.ts:57-85`.
fn deactivate(ctx: Ctx, config: advisor.Config) HandleError!Reply {
    if (config.always_on) {
        const changes = [_]Change{.{ .key = "alwaysOn", .value = .{ .bool = false } }};
        const path = saveConfig(ctx.alloc, ctx.agent_dir, &changes) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return textReply(try loadErrorText(ctx.alloc, "advisor.json could not be written.")),
        };
        ctx.alloc.free(path);
    }
    return .{ .text = try disabledText(ctx.alloc, config.always_on), .disable_tools = true };
}

/// `commands/model-commands.ts:25-64`.
fn models(ctx: Ctx, config: advisor.Config) HandleError!Reply {
    const executor = if (config.executor.len != 0) config.executor else ctx.current_model orelse "";
    // Without Pi's searchable selector, the rows it would open are printed with
    // their own titles and the package's effort formatting.
    var out: std.Io.Writer.Allocating = .init(ctx.alloc);
    defer out.deinit();
    try out.writer.print("{s}: {s} ({s}: {s})\n", .{
        select_executor_model,
        if (executor.len != 0) executor else "not configured",
        select_executor_effort,
        config.executor_effort orelse default_effort_level,
    });
    try out.writer.print("{s}: {s} ({s}: {s})", .{
        select_advisor_model,
        if (config.advisor.len != 0) config.advisor else "not configured",
        select_advisor_effort,
        config.advisor_effort orelse default_effort_level,
    });
    if (executor.len == 0 or config.advisor.len == 0) {
        return textReply(try ctx.alloc.dupe(u8, out.written()));
    }
    // `commands/model-commands.ts:50-62`: both refs and both effort levels are
    // persisted, then the saved path is announced.
    const changes = [_]Change{
        .{ .key = "executor", .value = .{ .string = executor } },
        .{ .key = "advisor", .value = .{ .string = config.advisor } },
    };
    const path = saveConfig(ctx.alloc, ctx.agent_dir, &changes) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return textReply(try loadErrorText(ctx.alloc, "advisor.json could not be written.")),
    };
    defer ctx.alloc.free(path);
    const saved = try savedModelsText(ctx.alloc, path);
    defer ctx.alloc.free(saved);
    try out.writer.print("\n{s}", .{saved});
    return .{
        .text = try ctx.alloc.dupe(u8, out.written()),
        .executor = try ctx.alloc.dupe(u8, executor),
        .advisor = try ctx.alloc.dupe(u8, config.advisor),
    };
}

/// `commands/settings-commands.ts:20-55`: pz has no settings selector, so the
/// list it would draw is printed with the package's own labels and values.
fn settings(ctx: Ctx, config: advisor.Config) HandleError!Reply {
    return textReply(try renderSettings(ctx.alloc, config));
}

/// `ui/render-common.ts:105-118`: the two response headers and the collapsed
/// placeholder.
pub const sound_verdict = "◆ ADVISOR · SOUND";
pub const advisor_response_header = "◆ ADVISOR RESPONSE";

fn hasSoundVerdict(advice: []const u8) bool {
    var lines = std.mem.splitScalar(u8, advice, '\n');
    while (lines.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (trimmed.len == 0) continue;
        return std.mem.eql(u8, trimmed, "Verdict: sound");
    }
    return false;
}

/// `commands/manual-command.ts:16-116` without Pi's dialog: the argument is the
/// dialog's seeded message, and the consultation runs through the same session
/// and provider stack the tool uses. The response is printed with the package's
/// own header; Pi would fan it out to the Executor instead.
fn manual(ctx: Ctx, config: advisor.Config, args: []const u8) HandleError!Reply {
    const session = ctx.session orelse {
        if (config.advisor.len == 0) return textReply(try modelError(ctx.alloc, "Advisor", "", false));
        return textReply(try ctx.alloc.dupe(u8, no_selectable_models));
    };
    // `commands/manual-command.ts:24-28`: the model-access gate.
    if (try advisor.modelAccessReason(ctx.alloc, ctx.current_model, config.model_whitelist)) |reason| return textReply(reason);
    // `:29-37`: the shared call budget.
    if (!config.simple_mode and !session.state.canConsult(config.max_calls_per_session, null)) {
        return textReply(try ctx.alloc.dupe(u8, budget_exhausted));
    }
    if (!config.simple_mode) session.state.consumeCall(null);
    const question = blk: {
        const trimmed = std.mem.trim(u8, args, " \t\r\n");
        break :blk if (trimmed.len == 0) null else trimmed;
    };
    var err_text: ?[]u8 = null;
    defer if (err_text) |message| ctx.alloc.free(message);
    const advice = session.consult(config, .{ .conversation = session.conversation, .question = question }, &err_text) catch |err| switch (err) {
        error.AdvisorNoAdvice => return textReply(try ctx.alloc.dupe(u8, advisor.no_advice_error)),
        error.AdvisorModelNotConfigured => return textReply(try modelError(ctx.alloc, "Advisor", "", false)),
        error.AdvisorProviderError => return textReply(try ctx.alloc.dupe(u8, err_text orelse "Advisor consultation failed.")),
        error.AdvisorNotWired => return textReply(try ctx.alloc.dupe(u8, no_selectable_models)),
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.OutOfMemory,
    };
    defer advice.deinit(ctx.alloc);
    try session.state.issueAdvice("manual", advice.markdown, .manual, false, question);
    var out: std.Io.Writer.Allocating = .init(ctx.alloc);
    errdefer out.deinit();
    try out.writer.print("{s}\n\n{s}", .{ if (hasSoundVerdict(advice.markdown)) sound_verdict else advisor_response_header, advice.markdown });
    return textReply(try out.toOwnedSlice());
}
